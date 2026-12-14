-- 現行 snapshot の論理ファイル一覧（ducklake_logs）。
-- カタログ上のファイル数が正。DELETE 後に GCS に残るオブジェクトは数えない。
-- S3 / S2c の前後比較用。レイテンシ初期化の手順ではない。
-- list_files は SETOF ducklake.row。列は識別子ではなく r['col']。
-- SELECT * は長い gs:// と encryption_key で psql ページャ（:q）に入る。
-- 解説は docs/data-model.md。

\pset pager off

SELECT count(*) AS file_count
FROM ducklake.list_files('ducklake_logs'::regclass);

SELECT
    regexp_replace(r['data_file']::text, '^.*/', '') AS file_name,
    r['data_file_size_bytes']::bigint AS size_bytes
FROM ducklake.list_files('ducklake_logs'::regclass) AS r;

-- list_files がイメージに無い場合（S2c / S3 に記録する）:
-- SELECT path, file_size_bytes, record_count
-- FROM ducklake.ducklake_data_file
-- WHERE end_snapshot IS NULL;
