#!/bin/bash
# Register GCS HMAC and persist the DuckLake table prefix.
# Runs from docker-entrypoint-initdb.d after the official CREATE EXTENSION.
set -euo pipefail

: "${GCS_LOCATION_PREFIX:?GCS_LOCATION_PREFIX is required (e.g. gs://bucket/pg-ducklake/)}"
: "${GCS_KEY_ID:?GCS_KEY_ID is required (GCS HMAC access id)}"
: "${GCS_SECRET:?GCS_SECRET is required (GCS HMAC secret)}"

GCS_SECRET_TYPE="${GCS_SECRET_TYPE:-gcs}"

case "${GCS_LOCATION_PREFIX}" in
  */) ;;
  *) GCS_LOCATION_PREFIX="${GCS_LOCATION_PREFIX}/" ;;
esac

case "${GCS_LOCATION_PREFIX}" in
  gs://*|s3://*) ;;
  *)
    echo "GCS_LOCATION_PREFIX must start with gs:// or s3:// (got: ${GCS_LOCATION_PREFIX})" >&2
    exit 1
    ;;
esac

set +e
psql -v ON_ERROR_STOP=1 \
  -v secret_type="${GCS_SECRET_TYPE}" \
  -v key_id="${GCS_KEY_ID}" \
  -v secret="${GCS_SECRET}" \
  <<'SQL'
SELECT ducklake.create_s3_secret(
    :'secret_type',
    :'key_id',
    :'secret',
    region => 'auto',
    endpoint => 'storage.googleapis.com'
);
SQL
create_status=$?
set -e

if [ "${create_status}" -ne 0 ]; then
  if psql -v ON_ERROR_STOP=1 -Atc \
      "SELECT count(*) FROM pg_foreign_server s
       JOIN pg_foreign_data_wrapper w ON s.srvfdw = w.oid
       WHERE w.fdwname IN ('ducklake_secret', 'duckdb')" \
      | grep -qx '0'; then
    echo "create_s3_secret failed and no DuckLake foreign server is present" >&2
    exit "${create_status}"
  fi
  echo "create_s3_secret returned ${create_status}; an existing foreign server was found, continuing"
fi

# Persist the prefix for new sessions. If the image rejects gs:// at CREATE TABLE
# time, switch GCS_LOCATION_PREFIX to s3://... and re-init (record that in S0).
psql -v ON_ERROR_STOP=1 \
  -v prefix="${GCS_LOCATION_PREFIX}" \
  <<'SQL'
SELECT format(
    'ALTER DATABASE %I SET ducklake.default_table_path TO %L',
    current_database(),
    :'prefix'
);
\gexec
SQL

echo "pg_ducklake GCS prefix set to ${GCS_LOCATION_PREFIX}"
