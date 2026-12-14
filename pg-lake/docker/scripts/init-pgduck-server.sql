-- Default GCS auth for pgduck_server: ADC / credential chain
-- Override at runtime by setting GCS_KEY_ID + GCS_SECRET (see entrypoint-pgduck-server.sh)
CREATE SECRET gcs_secret (
    TYPE gcs,
    PROVIDER credential_chain
);
