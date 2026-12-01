#!/bin/bash
# Copyright (c) 2017 ChromaWay Inc. See README for license information.

set -e

DEFAULT_PG_VERSION="${POSTGRES_DEFAULT_VERSION:-16}"   # Initializes new versions
INITDB_DIR="${POSTGRES_INITDB_DIR:-/docker-entrypoint-initdb.d}"

echo "Detecting Postgres version"
if [ -f "$PGDATA/PG_VERSION" ]; then
  pgdata_version=$(cat "$PGDATA/PG_VERSION")
  echo "Existing PGDATA version: $pgdata_version"
fi

PG_VERSION="${pgdata_version:-$DEFAULT_PG_VERSION}"
pg_bin_var="PG_BIN_${PG_VERSION}"
if [[ ! -v "$pg_bin_var" ]]; then
  echo "Variable $pg_bin_var not found"
  exit 1
fi
PG_BIN="${!pg_bin_var}"

if [ ! -d "$PG_BIN" ]; then
  echo "Error: $PG_BIN directory does not exist."
  exit 1
fi

echo "Will use PG version $PG_VERSION with binaries in $PG_BIN"
echo

# usage: file_env VAR [DEFAULT]
#    ie: file_env 'XYZ_DB_PASSWORD' 'example'
# (will allow for "$XYZ_DB_PASSWORD_FILE" to fill in the value of
#  "$XYZ_DB_PASSWORD" from a file, especially for Docker's secrets feature)
file_env() {
	local var="$1"
	local fileVar="${var}_FILE"
	local def="${2:-}"
	if [ "${!var:-}" ] && [ "${!fileVar:-}" ]; then
		echo >&2 "error: both $var and $fileVar are set (but are exclusive)"
		exit 1
	fi
	local val="$def"
	if [ "${!var:-}" ]; then
		val="${!var}"
	elif [ "${!fileVar:-}" ]; then
		val="$(< "${!fileVar}")"
	fi
	export "$var"="$val"
	unset "$fileVar"
}

configure_allow_all_hosts() {
  # check password first so we can output the warning before postgres
  # messes it up
  file_env 'POSTGRES_PASSWORD'
  if [ "$POSTGRES_PASSWORD" ]; then
    authMethod=md5
  else
    # The - option suppresses leading tabs but *not* spaces. :)
    cat >&2 <<-'EOWARN'
      ****************************************************
      WARNING: No password has been set for the database.
               This will allow anyone with access to the
               Postgres port to access your database. In
               Docker's default configuration, this is
               effectively any other container on the same
               system.
               Use "-e POSTGRES_PASSWORD=password" to set
               it in "docker run".
      ****************************************************
EOWARN

    authMethod=trust
  fi
  pg_hba_rule="host all all all $authMethod"

  if ! grep -Eq "^$pg_hba_rule" "$PGDATA/pg_hba.conf"; then
    echo "Adding rule to pg_hba.conf: $pg_hba_rule"
    {
      echo
      echo "$pg_hba_rule"
    } >> "$PGDATA/pg_hba.conf"
  fi
}

update_file_if_changed() {
  file="$1"
  content="$2"
  if [ "$content" != "$(cat "$file")" ]; then
    echo
    echo "Updating $file:"
    diff "$file" <(echo "$content") | grep -E "^[<>+-][^+-]" || true
    echo "$content" > "$file"
  fi
}

configure_resource_limits() {
  # Parse cgroup info to find memory limit
  if [ -f /sys/fs/cgroup/cgroup.controllers ] && [ -f /sys/fs/cgroup/memory.max ]; then
    TOTALMEM=$(cat /sys/fs/cgroup/memory.max)
  elif [ -f /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
    TOTALMEM=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes)
  fi

  # Unlimited memory is denoted as "max" for cgroup v2
  if [ -z "$TOTALMEM" ] || [ "$TOTALMEM" = "max" ] || [ ${#TOTALMEM} -gt 15 ]; then
    echo "Container is not restricted on memory, leaving postgres memory settings as default"
  else
    # Not exact but to avoid overflow in calculations below
    TOTALMEM_MB=${TOTALMEM%??????}

    PSQL_MEMORY_SHARE_MB=$((TOTALMEM_MB * PSQL_MEMORY_SHARE / 100))

    echo "Setting the following limits (in MB):"
    # Formula: 25%
    SHARED_BUFFERS_LIMIT=$((PSQL_MEMORY_SHARE_MB / 4))
    echo "shared_buffers = $SHARED_BUFFERS_LIMIT"

    DB_CONNECTIONS=$((POSTCHAIN_DB_READ_CONCURRENCY + POSTCHAIN_DB_BLOCK_BUILDER_WRITE_CONCURRENCY + POSTCHAIN_DB_SHARED_WRITE_CONCURRENCY))
    MAX_DB_CONNECTIONS=$((DB_CONNECTIONS > 100 ? DB_CONNECTIONS : 100))
    echo "max_connections = $MAX_DB_CONNECTIONS"

    # Formula: 25% / max_connections, where max_connections is POSTCHAIN_DB_READ_CONCURRENCY + POSTCHAIN_DB_BLOCK_BUILDER_WRITE_CONCURRENCY + POSTCHAIN_DB_SHARED_WRITE_CONCURRENCY
    WORK_MEM_LIMIT=$((PSQL_MEMORY_SHARE_MB / 4 / DB_CONNECTIONS))
    WORK_MEM_LIMIT=$((WORK_MEM_LIMIT > 0 ? WORK_MEM_LIMIT : 1)) # Min 1MB
    echo "work_mem = $WORK_MEM_LIMIT"

    # Formula: 50%
    EFFECTIVE_CACHE_SIZE_LIMIT=$((PSQL_MEMORY_SHARE_MB / 2))
    echo "effective_cache_size = $EFFECTIVE_CACHE_SIZE_LIMIT"

    MAX_LOCKS_PER_TRANSACTION=${POSTGRES_MAX_LOCKS_PER_TRANSACTION:-1024}
    echo "max_locks_per_transaction = $MAX_LOCKS_PER_TRANSACTION"

    # Parse properties from directory chain container configuration
    if [ -n "$DIRECTORY_CONTAINER_CONFIGURATION" ]; then
      # Read the slow_db_statement_log_ms property from the configuration
      LOG_MIN_DURATION_STATEMENT=$(echo "$DIRECTORY_CONTAINER_CONFIGURATION" | jq -r '.slow_db_statement_log_ms // -1')
    else
      LOG_MIN_DURATION_STATEMENT=-1
    fi
    echo "log_min_duration_statement = $LOG_MIN_DURATION_STATEMENT"

    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^shared_buffers =/ s/= .*/= ${SHARED_BUFFERS_LIMIT}MB/" "$PGDATA/postgresql.conf")"
    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^#?max_connections =/ s/.*/max_connections = ${MAX_DB_CONNECTIONS}/" "$PGDATA/postgresql.conf")"
    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^#?work_mem =/ s/.*/work_mem = ${WORK_MEM_LIMIT}MB/" "$PGDATA/postgresql.conf")"
    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^#?effective_cache_size =/ s/.*/effective_cache_size = ${EFFECTIVE_CACHE_SIZE_LIMIT}MB/" "$PGDATA/postgresql.conf")"
    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^#?max_locks_per_transaction =/ s/.*/max_locks_per_transaction = ${MAX_LOCKS_PER_TRANSACTION}/" "$PGDATA/postgresql.conf")"
    update_file_if_changed "$PGDATA/postgresql.conf" "$(sed -E "/^#?log_min_duration_statement =/ s/.*/log_min_duration_statement = ${LOG_MIN_DURATION_STATEMENT}/" "$PGDATA/postgresql.conf")"
  fi
}

start_postgres() {
  local ctl_args=(-D "$PGDATA" -w start)
  if [ -n "${POSTGRES_PG_CTL_OPTS:-}" ]; then
    ctl_args=(-D "$PGDATA" -o "$POSTGRES_PG_CTL_OPTS" -w start)
  fi
  PGUSER="${PGUSER:-postgres}" "$PG_BIN/pg_ctl" "${ctl_args[@]}"
}

resolve_runtime_roles() {
  file_env 'POSTGRES_USER' 'postgres'
  file_env 'POSTGRES_DB' 'postchain'
  file_env 'POSTGRES_APP_USER' 'postchain_app'
  file_env 'POSTGRES_APP_PASSWORD' "$POSTGRES_PASSWORD"

  # Prefer runtime credentials passed from the master node when present.
  if [ -n "${POSTCHAIN_DB_USERNAME:-}" ] && [ "$POSTCHAIN_DB_USERNAME" != 'postgres' ]; then
    export POSTGRES_APP_USER="$POSTCHAIN_DB_USERNAME"
  fi
  if [ -n "${POSTCHAIN_DB_PASSWORD:-}" ]; then
    export POSTGRES_APP_PASSWORD="$POSTCHAIN_DB_PASSWORD"
  fi
}

detect_bootstrap_user() {
  local candidate
  local detected
  for candidate in postgres "$POSTGRES_USER" postchain; do
    [ -n "$candidate" ] || continue
    if detected="$("$PG_BIN/psql" -AtX --username "$candidate" --dbname "$POSTGRES_DB" -c "SELECT rolname FROM pg_roles WHERE oid = 10" 2>/dev/null)" && [ -n "$detected" ]; then
      echo "$detected"
      return 0
    fi
  done
  echo >&2 "Error: unable to connect as bootstrap superuser on database '$POSTGRES_DB'."
  return 1
}

run_initdb_scripts() {
  local admin_user="$1"
  local psql=(
    "$PG_BIN/psql" -v ON_ERROR_STOP=1
    --username "$admin_user"
    --dbname "$POSTGRES_DB"
    -v "target_db=$POSTGRES_DB"
    -v "app_user=$POSTGRES_APP_USER"
    -v "app_password=$POSTGRES_APP_PASSWORD"
  )

  echo
  for f in "$INITDB_DIR"/*; do
    [ -e "$f" ] || continue
    case "$f" in
      *.sh)     echo "$0: running $f"; . "$f" ;;
      *.sql)    echo "$0: running $f"; "${psql[@]}" -f "$f"; echo ;;
      *.sql.gz) echo "$0: running $f"; gunzip -c "$f" | "${psql[@]}"; echo ;;
      *)        echo "$0: ignoring $f" ;;
    esac
    echo
  done
}

if [ "${1:0:1}" = '-' ]; then
	set -- postgres "$@"
fi

if [ "$1" = 'postgres' ]; then

	mkdir -p "$PGDATA"
	chown -R "$(id -u)" "$PGDATA" 2>/dev/null || :
	chmod 700 "$PGDATA" 2>/dev/null || :

	# Look to see if we marked the db as initialized
  ALREADY_INITED="$PGDATA/.db-initialized"
  if [ ! -e "$ALREADY_INITED" ]; then

    echo "Initializing a new database"

		file_env 'POSTGRES_INITDB_ARGS'
		# Clean up data directory if there is anything in it
		rm -rf "${PGDATA:?}"/*
		if [ "$POSTGRES_INITDB_XLOGDIR" ]; then
			export POSTGRES_INITDB_ARGS="$POSTGRES_INITDB_ARGS --xlogdir $POSTGRES_INITDB_XLOGDIR"
		fi
		eval "$PG_BIN/initdb --username=postgres $POSTGRES_INITDB_ARGS"

    configure_allow_all_hosts
		configure_resource_limits

		# starting the database server
		start_postgres

		resolve_runtime_roles

    psql=("$PG_BIN/psql" -v ON_ERROR_STOP=1)

		if [ "$POSTGRES_DB" != 'postgres' ]; then
			"${psql[@]}" --username postgres -v "target_db=$POSTGRES_DB" <<-EOSQL
				SELECT format('CREATE DATABASE %I', :'target_db')
				WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'target_db')\gexec
			EOSQL
			echo
		fi

		if [ -n "$POSTGRES_PASSWORD" ]; then
			"${psql[@]}" --username postgres -v "pg_pw=$POSTGRES_PASSWORD" <<-EOSQL
				ALTER USER postgres WITH SUPERUSER PASSWORD :'pg_pw';
			EOSQL
			echo
		fi

		if [ "$POSTGRES_USER" != 'postgres' ] && [ "$POSTGRES_USER" != "$POSTGRES_APP_USER" ]; then
			"${psql[@]}" --username postgres \
				-v "pg_user=$POSTGRES_USER" \
				-v "pg_pw=$POSTGRES_PASSWORD" <<-EOSQL
				\o /dev/null
				SELECT set_config('postchain_init.pg_user', :'pg_user', false);
				SELECT set_config('postchain_init.pg_pw', :'pg_pw', false);
				\o
				DO \$\$
				DECLARE
				    u text := current_setting('postchain_init.pg_user');
				    p text := current_setting('postchain_init.pg_pw');
				BEGIN
				    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = u) THEN
				        IF p <> '' THEN
				            EXECUTE format('CREATE ROLE %I LOGIN PASSWORD %L NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT', u, p);
				        ELSE
				            EXECUTE format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT', u);
				        END IF;
				    END IF;
				END
				\$\$;
			EOSQL
			echo
		fi

		run_initdb_scripts postgres

		touch "$ALREADY_INITED"

		echo
		echo 'PostgreSQL init process complete; ready for start up.'
		echo
  else
    # Ensure desired configuration is up to date
    configure_allow_all_hosts
    configure_resource_limits

    # starting the database server
    start_postgres

    resolve_runtime_roles

    BOOTSTRAP_USER="$(detect_bootstrap_user)"
    run_initdb_scripts "$BOOTSTRAP_USER"

    echo
    echo 'PostgreSQL REinit process complete; ready for start up.'
    echo
  fi
fi

if [ -f /circleconfig/postgres/customizations ] && [ -s /circleconfig/postgres/customizations ]
then
	. /circleconfig/postgres/customizations
fi
