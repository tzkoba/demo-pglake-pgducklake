#!/bin/bash
# pg_lake streaming replica PoC — primary.
# Idempotent postgresql.conf / pg_hba, replication role + slot.
# Do not use as a replacement for poc/pg-lake/docker/scripts/entrypoint-postgres.sh.

set -euo pipefail

trap "echo 'Caught termination signal. Exiting...'; exit 0" SIGINT SIGTERM

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
PGDATA="${PGBASEDIR}/pgsql-${PG_MAJOR}/data"
PGBIN="${PGBASEDIR}/pgsql-${PG_MAJOR}/bin"
GCS_LOCATION_PREFIX=${GCS_LOCATION_PREFIX:?GCS_LOCATION_PREFIX is required (e.g. gs://bucket/pg-lake-repl/)}
REPL_USER=${REPL_USER:-replicator}
REPL_SLOT_NAME=${REPL_SLOT_NAME:-standby1}

if [[ ! "${REPL_USER}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "REPL_USER must be a simple identifier" >&2
  exit 1
fi
if [[ ! "${REPL_SLOT_NAME}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
  echo "REPL_SLOT_NAME must be a simple identifier" >&2
  exit 1
fi

case "${GCS_LOCATION_PREFIX}" in
  */) ;;
  *) GCS_LOCATION_PREFIX="${GCS_LOCATION_PREFIX}/" ;;
esac

mkdir -p "${PGDATA}/base/pgsql_tmp"
sudo chown -R postgres:postgres "${PGDATA}"
sudo chmod 700 "${PGDATA}"
sudo chmod 700 "${PGDATA}/base/pgsql_tmp"

# PoC only — do not use in production.
cat > "${PGDATA}/pg_hba.conf" <<EOF
local all all trust
host all all 127.0.0.1/32 trust
host all all ::1/128 trust
host all all 0.0.0.0/0 trust
host all all ::/0 trust
local replication ${REPL_USER} trust
host replication ${REPL_USER} 127.0.0.1/32 trust
host replication ${REPL_USER} ::1/128 trust
host replication ${REPL_USER} 0.0.0.0/0 trust
host replication ${REPL_USER} ::/0 trust
EOF

CONF="${PGDATA}/postgresql.conf"
if [[ ! -f "${CONF}" ]]; then
  echo "postgresql.conf missing under ${PGDATA}; image PGDATA was not initialized" >&2
  exit 1
fi

strip_managed_block() {
  local conf="$1"
  local out
  out="$(mktemp)"
  local skip=0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    case "${line}" in
      '# pg-lake-repl managed begin') skip=1; continue ;;
      '# pg-lake-repl managed end') skip=0; continue ;;
    esac
    if [[ "${skip}" -eq 0 ]]; then
      printf '%s\n' "${line}"
    fi
  done < "${conf}" > "${out}"
  mv "${out}" "${conf}"
}

strip_managed_block "${CONF}"
cat >> "${CONF}" <<EOF
# pg-lake-repl managed begin
listen_addresses = '*'
port = 5432
shared_preload_libraries = 'pg_extension_base,pg_cron'
cron.database_name = 'postgres'
pg_lake_iceberg.default_location_prefix = '${GCS_LOCATION_PREFIX}'
pg_lake_engine.host = 'host=${PGBASEDIR}/pgduck_socket_dir port=5332'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
hot_standby = on
wal_keep_size = 1GB
# pg-lake-repl managed end
EOF
sudo chown postgres:postgres "${CONF}" "${PGDATA}/pg_hba.conf"

"${PGBIN}/pg_ctl" -D "${PGDATA}" start -l "${PGDATA}/logfile"

psql_retry() {
  local i
  for i in $(seq 1 30); do
    if "${PGBIN}/psql" -U postgres "$@"; then
      return 0
    fi
    sleep 2
  done
  return 1
}

psql_retry -f /init-postgres.sql

INIT_REPL="$(mktemp)"
cat > "${INIT_REPL}" <<EOF
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${REPL_USER}') THEN
    CREATE ROLE ${REPL_USER} WITH REPLICATION LOGIN;
  END IF;
END
\$\$;

SELECT pg_create_physical_replication_slot('${REPL_SLOT_NAME}')
WHERE NOT EXISTS (
  SELECT 1 FROM pg_replication_slots WHERE slot_name = '${REPL_SLOT_NAME}'
);
EOF
psql_retry -v ON_ERROR_STOP=1 -f "${INIT_REPL}"

wal_level="$("${PGBIN}/psql" -U postgres -tAc 'SHOW wal_level' | tr -d '[:space:]')"
if [[ "${wal_level}" != "replica" && "${wal_level}" != "logical" ]]; then
  echo "wal_level=${wal_level}; restarting primary so replica WAL is available" >&2
  "${PGBIN}/pg_ctl" -D "${PGDATA}" restart -l "${PGDATA}/logfile"
fi

sleep infinity
