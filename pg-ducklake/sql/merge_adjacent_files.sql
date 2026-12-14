-- S2c: 隣接する小さな Parquet を結合する（compaction）。
-- flush_inlined_data ではない。前後で sql/list_data_files.sql を取る。
-- 論理件数は変わらない想定。解説は docs/data-model.md。

SELECT count(*) AS row_count_before
FROM ducklake_logs;

SELECT *
FROM ducklake.merge_adjacent_files('ducklake_logs'::regclass);

SELECT count(*) AS row_count_after
FROM ducklake_logs;
