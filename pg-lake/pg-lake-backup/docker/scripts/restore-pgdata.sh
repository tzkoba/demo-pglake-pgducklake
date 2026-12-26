#!/bin/bash
# Replace PGDATA with the base backup in /backup/base.
# Run only while backup-postgres is stopped:
#   docker compose stop backup-postgres
#   docker compose run --rm --no-deps --entrypoint /restore-pgdata.sh backup-postgres
#
# RESTORE_MODE=backup  restore to the backup point (no recovery.signal)
# RESTORE_MODE=pitr    replay WAL archive to RECOVERY_TARGET_TIME on RECOVERY_TARGET_TIMELINE

set -euo pipefail

PGBASEDIR=${PGBASEDIR:-/home/postgres}
PG_MAJOR=${PG_MAJOR:-18}
PGDATA="${PGBASEDIR}/pgsql-${PG_MAJOR}/data"
PGBIN="${PGBASEDIR}/pgsql-${PG_MAJOR}/bin"
BACKUP_D=${BACKUP_DIR:-/backup/base}
WAL_ARCHIVE_DIR=${WAL_ARCHIVE_DIR:-/wal-archive}
RESTORE_MODE=${RESTORE_MODE:-backup}

if [[ "${RESTORE_MODE}" != "backup" && "${RESTORE_MODE}" != "pitr" ]]; then
  echo "RESTORE_MODE must be backup or pitr" >&2
  exit 1
fi

if [[ ! -f "${BACKUP_D}/PG_VERSION" ]]; then
  echo "base backup missing at ${BACKUP_D}" >&2
  exit 1
fi

if "${PGBIN}/pg_ctl" -D "${PGDATA}" status >/dev/null 2>&1; then
  echo "postgres is still running; stop backup-postgres first" >&2
  exit 1
fi

# Nested compose volume at data/base/pgsql_tmp cannot be removed.
clear_pgdata_keep_tmp() {
  find "${PGDATA}" -mindepth 1 -maxdepth 1 ! -name base -exec rm -rf {} +
  if [[ -d "${PGDATA}/base" ]]; then
    find "${PGDATA}/base" -mindepth 1 -maxdepth 1 ! -name pgsql_tmp -exec rm -rf {} +
  fi
  if [[ -d "${PGDATA}/base/pgsql_tmp" ]]; then
    find "${PGDATA}/base/pgsql_tmp" -mindepth 1 -delete || true
  fi
}

strip_recovery_settings() {
  local auto="${PGDATA}/postgresql.auto.conf"
  local out
  [[ -f "${auto}" ]] || return 0
  out="$(mktemp)"
  local skip=0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    case "${line}" in
      '# pg-lake-backup recovery begin') skip=1; continue ;;
      '# pg-lake-backup recovery end') skip=0; continue ;;
    esac
    if [[ "${skip}" -eq 0 ]]; then
      printf '%s\n' "${line}"
    fi
  done < "${auto}" > "${out}"
  mv "${out}" "${auto}"
}

clear_pgdata_keep_tmp
cp -a "${BACKUP_D}/." "${PGDATA}/"
rm -f "${PGDATA}/recovery.signal" "${PGDATA}/standby.signal" "${PGDATA}/postmaster.pid"
strip_recovery_settings

if [[ "${RESTORE_MODE}" == "pitr" ]]; then
  RECOVERY_TARGET_TIME=${RECOVERY_TARGET_TIME:?RECOVERY_TARGET_TIME is required for PITR}
  RECOVERY_TARGET_TIMELINE=${RECOVERY_TARGET_TIMELINE:?RECOVERY_TARGET_TIMELINE is required for PITR}
  if [[ ! "${RECOVERY_TARGET_TIMELINE}" =~ ^[0-9]+$ ]]; then
    echo "RECOVERY_TARGET_TIMELINE must be a decimal timeline id" >&2
    exit 1
  fi
  touch "${PGDATA}/recovery.signal"
  cat >> "${PGDATA}/postgresql.auto.conf" <<EOF
# pg-lake-backup recovery begin
restore_command = 'cp ${WAL_ARCHIVE_DIR}/%f %p'
recovery_target_time = '${RECOVERY_TARGET_TIME}'
recovery_target_timeline = '${RECOVERY_TARGET_TIMELINE}'
recovery_target_action = 'promote'
# pg-lake-backup recovery end
EOF
fi

sudo chown -R postgres:postgres "${PGDATA}"
sudo chmod 700 "${PGDATA}"
mkdir -p "${PGDATA}/base/pgsql_tmp"
sudo chown postgres:postgres "${PGDATA}/base/pgsql_tmp"
sudo chmod 700 "${PGDATA}/base/pgsql_tmp"

echo "restored ${BACKUP_D} into ${PGDATA} (mode=${RESTORE_MODE})"
