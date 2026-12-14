-- S3: カタログ内の inline 行を GCS 上の Parquet へ出す。
-- compaction ではない（結合は sql/merge_adjacent_files.sql / S2c）。
-- 論理件数は変わらない想定。ファイル数の正は sql/list_data_files.sql。
-- 解説は docs/data-model.md。

SELECT count(*) AS row_count_before
FROM ducklake_logs;

SELECT *
FROM ducklake.flush_inlined_data('ducklake_logs'::regclass);

SELECT count(*) AS row_count_after
FROM ducklake_logs;
