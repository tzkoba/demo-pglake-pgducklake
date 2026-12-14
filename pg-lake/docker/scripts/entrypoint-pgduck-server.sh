#!/bin/bash
# Adapted from Snowflake-Labs/pg_lake docker/scripts/entrypoint-pgduck-server.sh
# - Generates DuckDB GCS secret (ADC credential_chain, or HMAC if env set)
# - No LocalStack dependency

set -euo pipefail

trap "echo 'Caught termination signal. Exiting...'; exit 0" SIGINT SIGTERM

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
INIT_SQL=/tmp/init-pgduck-server.generated.sql

mkdir -p "${PGBASEDIR}/pgduck_socket_dir"
mkdir -p "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"
sudo chown -R postgres:postgres "${PGBASEDIR}/pgduck_socket_dir"
sudo chown -R postgres:postgres "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"
sudo chmod 700 "${PGBASEDIR}/pgduck_socket_dir"
sudo chmod 700 "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"

# Build DuckDB secret SQL for GCS
if [[ -n "${GCS_KEY_ID:-}" && -n "${GCS_SECRET:-}" ]]; then
  cat > "${INIT_SQL}" <<EOF
-- GCS HMAC credentials
CREATE SECRET gcs_secret (
    TYPE gcs,
    KEY_ID '${GCS_KEY_ID}',
    SECRET '${GCS_SECRET}'
);
EOF
else
  # Default: Application Default Credentials / credential chain
  # (GOOGLE_APPLICATION_CREDENTIALS should point to a mounted SA JSON)
  if [[ -f /init-pgduck-server.sql ]]; then
    cp /init-pgduck-server.sql "${INIT_SQL}"
  else
    cat > "${INIT_SQL}" <<'EOF'
CREATE SECRET gcs_secret (
    TYPE gcs,
    PROVIDER credential_chain
);
EOF
  fi
fi

"${PGBASEDIR}/pgsql-${PG_MAJOR}/bin/pgduck_server" \
  --cache_dir ~/cache \
  --unix_socket_directory ~/pgduck_socket_dir \
  --unix_socket_group postgres \
  --port 5332 \
  --init_file_path "${INIT_SQL}" &
pgduck_server_pid=$!

wait "${pgduck_server_pid}"
