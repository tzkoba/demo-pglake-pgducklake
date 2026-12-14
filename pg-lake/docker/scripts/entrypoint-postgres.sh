#!/bin/bash
# Adapted from Snowflake-Labs/pg_lake docker/scripts/entrypoint-postgres.sh
# - LocalStack/S3 prefix removed
# - GCS location prefix from GCS_LOCATION_PREFIX
# - pg_cron added to shared_preload_libraries

set -euo pipefail

trap "echo 'Caught termination signal. Exiting...'; exit 0" SIGINT SIGTERM

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
GCS_LOCATION_PREFIX=${GCS_LOCATION_PREFIX:?GCS_LOCATION_PREFIX is required (e.g. gs://bucket/pg-lake/)}

# Ensure trailing slash for Iceberg prefix
case "${GCS_LOCATION_PREFIX}" in
  */) ;;
  *) GCS_LOCATION_PREFIX="${GCS_LOCATION_PREFIX}/" ;;
esac

mkdir -p "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"
sudo chown -R postgres:postgres "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"
sudo chmod 700 "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/base/pgsql_tmp"

# pg_hba.conf (PoC only — do not use in production)
cat > "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/pg_hba.conf" <<'EOF'
local all all trust
host all all 127.0.0.1/32 trust
host all all ::1/128 trust
host all all 0.0.0.0/0 trust
EOF

# postgresql.conf (append PoC settings)
CONF="${PGBASEDIR}/pgsql-${PG_MAJOR}/data/postgresql.conf"
{
  echo "listen_addresses = '*'"
  echo "port = 5432"
  # pg_extension_base: required by pg_lake image; pg_cron: buffer flush scheduler
  echo "shared_preload_libraries = 'pg_extension_base,pg_cron'"
  echo "cron.database_name = 'postgres'"
  echo "pg_lake_iceberg.default_location_prefix = '${GCS_LOCATION_PREFIX}'"
  echo "pg_lake_engine.host = 'host=${PGBASEDIR}/pgduck_socket_dir port=5332'"
} | tee -a "${CONF}"

"${PGBASEDIR}/pgsql-${PG_MAJOR}/bin/pg_ctl" \
  -D "${PGBASEDIR}/pgsql-${PG_MAJOR}/data" \
  start \
  -l "${PGBASEDIR}/pgsql-${PG_MAJOR}/data/logfile"

"${PGBASEDIR}/pgsql-${PG_MAJOR}/bin/psql" -U postgres -f /init-postgres.sql

sleep infinity
