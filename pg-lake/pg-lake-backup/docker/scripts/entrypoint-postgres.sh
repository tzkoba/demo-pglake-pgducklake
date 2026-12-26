#!/bin/bash
# pg_lake backup / restore PoC — single primary with WAL archiving.
# Idempotent postgresql.conf / pg_hba. archive_mode stays on from first boot.
# Do not use as a replacement for pg-lake/docker/scripts/entrypoint-postgres.sh.

set -euo pipefail

trap "echo 'Caught termination signal. Exiting...'; exit 0" SIGINT SIGTERM

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
PGDATA="${PGBASEDIR}/pgsql-${PG_MAJOR}/data"
PGBIN="${PGBASEDIR}/pgsql-${PG_MAJOR}/bin"
GCS_LOCATION_PREFIX=${GCS_LOCATION_PREFIX:?GCS_LOCATION_PREFIX is required (e.g. gs://bucket/pg-lake-backup/)}
WAL_ARCHIVE_DIR=${WAL_ARCHIVE_DIR:-/wal-archive}

case "${GCS_LOCATION_PREFIX}" in
  */) ;;
  *) GCS_LOCATION_PREFIX="${GCS_LOCATION_PREFIX}/" ;;
esac

mkdir -p "${PGDATA}/base/pgsql_tmp" "${WAL_ARCHIVE_DIR}" /backup
sudo chown -R postgres:postgres "${PGDATA}" "${WAL_ARCHIVE_DIR}"
sudo chmod 700 "${PGDATA}"
sudo chmod 700 "${PGDATA}/base/pgsql_tmp"
sudo chmod 700 "${WAL_ARCHIVE_DIR}"
# Host bind ./backup is often root-owned; pg_basebackup runs as postgres.
sudo chown postgres:postgres /backup
sudo chmod 755 /backup

# PoC only — do not use in production.
# pg_basebackup uses a replication connection as superuser postgres.
cat > "${PGDATA}/pg_hba.conf" <<'EOF'
local all all trust
host all all 127.0.0.1/32 trust
host all all ::1/128 trust
host all all 0.0.0.0/0 trust
host all all ::/0 trust
local replication postgres trust
host replication postgres 127.0.0.1/32 trust
host replication postgres ::1/128 trust
host replication postgres 0.0.0.0/0 trust
host replication postgres ::/0 trust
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
      '# pg-lake-backup managed begin') skip=1; continue ;;
      '# pg-lake-backup managed end') skip=0; continue ;;
    esac
    if [[ "${skip}" -eq 0 ]]; then
      printf '%s\n' "${line}"
    fi
  done < "${conf}" > "${out}"
  mv "${out}" "${conf}"
}

strip_managed_block "${CONF}"
cat >> "${CONF}" <<EOF
# pg-lake-backup managed begin
listen_addresses = '*'
port = 5432
shared_preload_libraries = 'pg_extension_base,pg_cron'
cron.database_name = 'postgres'
pg_lake_iceberg.default_location_prefix = '${GCS_LOCATION_PREFIX}'
pg_lake_engine.host = 'host=${PGBASEDIR}/pgduck_socket_dir port=5332'
wal_level = replica
max_wal_senders = 10
archive_mode = on
archive_command = 'test ! -f ${WAL_ARCHIVE_DIR}/%f && cp %p ${WAL_ARCHIVE_DIR}/%f'
# pg-lake-backup managed end
EOF
sudo chown postgres:postgres "${CONF}" "${PGDATA}/pg_hba.conf"

"${PGBIN}/pg_ctl" -D "${PGDATA}" start -l "${PGDATA}/logfile"

# hot_standby is on by default, so pg_ctl may return while PITR is still replaying.
# CREATE EXTENSION and other writes must wait until recovery ends.
wait_until_primary() {
  local i
  for i in $(seq 1 90); do
    if "${PGBIN}/psql" -U postgres -tAc 'SELECT pg_is_in_recovery()' | grep -qx f; then
      return 0
    fi
    sleep 2
  done
  echo "timed out waiting for recovery to finish" >&2
  return 1
}

wait_until_primary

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

wal_level="$("${PGBIN}/psql" -U postgres -tAc 'SHOW wal_level' | tr -d '[:space:]')"
archive_mode="$("${PGBIN}/psql" -U postgres -tAc 'SHOW archive_mode' | tr -d '[:space:]')"
if [[ "${wal_level}" != "replica" && "${wal_level}" != "logical" ]]; then
  echo "wal_level=${wal_level}; restarting so base backup and archiving can run" >&2
  "${PGBIN}/pg_ctl" -D "${PGDATA}" restart -l "${PGDATA}/logfile"
  wait_until_primary
elif [[ "${archive_mode}" != "on" ]]; then
  echo "archive_mode=${archive_mode}; restarting so WAL archiving is on" >&2
  "${PGBIN}/pg_ctl" -D "${PGDATA}" restart -l "${PGDATA}/logfile"
  wait_until_primary
fi

sleep infinity
