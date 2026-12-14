#!/bin/bash
# pg_lake streaming replica PoC — hot standby.
# If PGDATA is not already a replica, wipe the image cluster and pg_basebackup.
# Do not run init-postgres.sql (standby is read-only; extensions arrive via WAL).

set -euo pipefail

trap "echo 'Caught termination signal. Exiting...'; exit 0" SIGINT SIGTERM

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
PGDATA="${PGBASEDIR}/pgsql-${PG_MAJOR}/data"
PGBIN="${PGBASEDIR}/pgsql-${PG_MAJOR}/bin"
PRIMARY_HOST=${PRIMARY_HOST:-primary-postgres}
PRIMARY_PORT=${PRIMARY_PORT:-5432}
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

mkdir -p "${PGDATA}"
sudo chown -R postgres:postgres "${PGDATA}"

is_replica_data() {
  [[ -f "${PGDATA}/standby.signal" ]]
}

# Nested compose volume at data/base/pgsql_tmp cannot be removed; pg_basebackup
# needs an empty -D, so backup to a staging dir and copy around the mount.
clear_pgdata_keep_tmp() {
  find "${PGDATA}" -mindepth 1 -maxdepth 1 ! -name base -exec rm -rf {} +
  if [[ -d "${PGDATA}/base" ]]; then
    find "${PGDATA}/base" -mindepth 1 -maxdepth 1 ! -name pgsql_tmp -exec rm -rf {} +
  fi
  if [[ -d "${PGDATA}/base/pgsql_tmp" ]]; then
    find "${PGDATA}/base/pgsql_tmp" -mindepth 1 -delete || true
  fi
}

wait_for_primary() {
  local i
  echo "waiting for primary ${PRIMARY_HOST}:${PRIMARY_PORT} slot ${REPL_SLOT_NAME}" >&2
  for i in $(seq 1 90); do
    if "${PGBIN}/pg_isready" -h "${PRIMARY_HOST}" -p "${PRIMARY_PORT}" -U postgres >/dev/null 2>&1; then
      if "${PGBIN}/psql" -h "${PRIMARY_HOST}" -p "${PRIMARY_PORT}" -U postgres -tAc \
        "SELECT 1 FROM pg_replication_slots WHERE slot_name='${REPL_SLOT_NAME}' AND slot_type='physical'" \
        | grep -qx 1; then
        return 0
      fi
    fi
    sleep 2
  done
  echo "timed out waiting for primary replication slot ${REPL_SLOT_NAME}" >&2
  return 1
}

if ! is_replica_data; then
  wait_for_primary
  echo "PGDATA is not a replica; taking base backup from ${PRIMARY_HOST}" >&2
  BACKUP_D="$(mktemp -d /tmp/pg-basebackup.XXXXXX)"
  "${PGBIN}/pg_basebackup" \
    -D "${BACKUP_D}" \
    -Fp \
    -Xs \
    -P \
    -R \
    -S "${REPL_SLOT_NAME}" \
    --dbname="host=${PRIMARY_HOST} port=${PRIMARY_PORT} user=${REPL_USER} application_name=${REPL_SLOT_NAME}"
  clear_pgdata_keep_tmp
  cp -a "${BACKUP_D}/." "${PGDATA}/"
  rm -rf "${BACKUP_D}"
  sudo chown -R postgres:postgres "${PGDATA}"
  sudo chmod 700 "${PGDATA}"
  if [[ ! -f "${PGDATA}/standby.signal" ]]; then
    echo "pg_basebackup did not write standby.signal" >&2
    exit 1
  fi
  if [[ -f "${PGDATA}/postgresql.auto.conf" ]] && ! grep -q '^hot_standby_feedback' "${PGDATA}/postgresql.auto.conf"; then
    echo "hot_standby_feedback = on" >> "${PGDATA}/postgresql.auto.conf"
  fi
fi

mkdir -p "${PGDATA}/base/pgsql_tmp"
sudo chown -R postgres:postgres "${PGDATA}/base/pgsql_tmp"
sudo chmod 700 "${PGDATA}/base/pgsql_tmp"

"${PGBIN}/pg_ctl" -D "${PGDATA}" start -l "${PGDATA}/logfile"

sleep infinity
