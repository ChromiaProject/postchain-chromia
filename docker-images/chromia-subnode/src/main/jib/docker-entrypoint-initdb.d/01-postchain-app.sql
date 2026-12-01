-- Idempotent least-privilege application role provisioning for chromia-subnode.
-- Runs on both fresh initialization and existing-volume restarts before the subnode JVM starts.
-- Expects psql variables: target_db, app_user, app_password (with safe defaults).

\if :{?target_db}
\else
\set target_db 'postchain'
\endif

\if :{?app_user}
\else
\set app_user 'postchain_app'
\endif

\if :{?app_password}
\else
\set app_password ''
\endif

-- Pass psql variables into session settings without printing secrets to container logs.
\o /dev/null
SELECT set_config('postchain_init.target_db', :'target_db', false);
SELECT set_config('postchain_init.app_user', :'app_user', false);
SELECT set_config('postchain_init.app_password', :'app_password', false);
\o

DO $$
DECLARE
    v_db   text := current_setting('postchain_init.target_db');
    v_user text := current_setting('postchain_init.app_user');
    v_pass text := current_setting('postchain_init.app_password');
    v_oid  oid;
    v_priv text;
    r      record;
BEGIN
    IF v_user IS NULL OR v_user = '' OR v_user = 'postgres' THEN
        RAISE NOTICE 'Skipping application role provisioning for role "%".', COALESCE(v_user, '');
        RETURN;
    END IF;

    SELECT oid INTO v_oid FROM pg_roles WHERE rolname = v_user;

    IF v_oid IS NULL THEN
        IF v_pass <> '' THEN
            EXECUTE format(
                'CREATE ROLE %I LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT',
                v_user, v_pass
            );
        ELSE
            EXECUTE format(
                'CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT',
                v_user
            );
        END IF;
    ELSIF v_oid <> 10 THEN
        IF v_pass <> '' THEN
            EXECUTE format(
                'ALTER ROLE %I WITH LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT',
                v_user, v_pass
            );
        ELSE
            EXECUTE format(
                'ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT',
                v_user
            );
        END IF;
    ELSE
        RAISE WARNING 'Role "%" is the cluster bootstrap superuser (OID 10); cannot remove SUPERUSER.', v_user;
        RETURN;
    END IF;

    -- Explicitly revoke privileged server-side predefined roles if granted.
    FOREACH v_priv IN ARRAY ARRAY['pg_execute_server_program', 'pg_read_server_files', 'pg_write_server_files']
    LOOP
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_priv)
           AND pg_has_role(v_user, v_priv, 'MEMBER') THEN
            EXECUTE format('REVOKE %I FROM %I', v_priv, v_user);
        END IF;
    END LOOP;

    -- Ensure target database ownership and privileges.
    IF EXISTS (SELECT 1 FROM pg_database WHERE datname = v_db) THEN
        IF (SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = v_db) <> v_user THEN
            EXECUTE format('ALTER DATABASE %I OWNER TO %I', v_db, v_user);
        END IF;
        EXECUTE format('GRANT ALL ON DATABASE %I TO %I', v_db, v_user);
    END IF;

    -- 1. Transfer ownership of non-system schemas.
    FOR r IN
        SELECT nspname
        FROM pg_namespace
        WHERE nspname NOT LIKE 'pg_%'
          AND nspname <> 'information_schema'
          AND pg_get_userbyid(nspowner) <> v_user
    LOOP
        EXECUTE format('ALTER SCHEMA %I OWNER TO %I', r.nspname, v_user);
    END LOOP;

    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'public') THEN
        EXECUTE format('GRANT USAGE, CREATE ON SCHEMA public TO %I', v_user);
    END IF;

    -- 2. Transfer ownership of non-system tables, partitioned tables, views,
    --    materialized views, standalone sequences, and foreign tables.
    --    Tables run before sequences; linked sequences (deptype IN ('a','i'))
    --    are transferred automatically with their parent table.
    FOR r IN
        SELECT n.nspname, c.relname, c.relkind
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
          AND pg_get_userbyid(c.relowner) <> v_user
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.objid = c.oid
                AND d.deptype = 'e'
          )
          AND (
              c.relkind <> 'S'
              OR NOT EXISTS (
                  SELECT 1 FROM pg_depend d
                  WHERE d.objid = c.oid
                    AND d.deptype IN ('a', 'i')
              )
          )
        ORDER BY CASE WHEN c.relkind IN ('r', 'p') THEN 0 ELSE 1 END, n.nspname, c.relname
    LOOP
        EXECUTE format(
            'ALTER %s %I.%I OWNER TO %I',
            CASE r.relkind
                WHEN 'S' THEN 'SEQUENCE'
                WHEN 'v' THEN 'VIEW'
                WHEN 'm' THEN 'MATERIALIZED VIEW'
                WHEN 'f' THEN 'FOREIGN TABLE'
                ELSE 'TABLE'
            END,
            r.nspname, r.relname, v_user
        );
    END LOOP;

    -- 3. Transfer ownership of non-system functions and procedures.
    FOR r IN
        SELECT n.nspname, p.proname, p.prokind,
               pg_get_function_identity_arguments(p.oid) AS args
        FROM pg_proc p
        JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND pg_get_userbyid(p.proowner) <> v_user
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.objid = p.oid
                AND d.deptype = 'e'
          )
    LOOP
        EXECUTE format(
            'ALTER %s %I.%I(%s) OWNER TO %I',
            CASE WHEN r.prokind = 'p' THEN 'PROCEDURE' ELSE 'FUNCTION' END,
            r.nspname, r.proname, r.args, v_user
        );
    END LOOP;

    -- 4. Transfer ownership of standalone user-defined types and domains.
    FOR r IN
        SELECT n.nspname, t.typname
        FROM pg_type t
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname NOT LIKE 'pg_%'
          AND n.nspname <> 'information_schema'
          AND t.typtype IN ('c', 'd', 'e', 'r')
          AND (
              t.typtype <> 'c'
              OR EXISTS (
                  SELECT 1 FROM pg_class c
                  WHERE c.oid = t.typrelid
                    AND c.relkind = 'c'
              )
          )
          AND pg_get_userbyid(t.typowner) <> v_user
          AND NOT EXISTS (
              SELECT 1 FROM pg_depend d
              WHERE d.objid = t.oid
                AND d.deptype IN ('e', 'a', 'i')
          )
    LOOP
        EXECUTE format('ALTER TYPE %I.%I OWNER TO %I', r.nspname, r.typname, v_user);
    END LOOP;

    -- Ensure future objects created by the bootstrap role in public are accessible.
    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'public') THEN
        EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO %I', v_user);
        EXECUTE format('ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO %I', v_user);
    END IF;
END
$$;
