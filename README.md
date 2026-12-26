# demo-pglake-pgducklake

[pg-datalake Advent Calendar 2026](https://qiita.com/advent-calendar/2026/pg-datalake) で使う、`pg_lake` と `pg_ducklake` の検証環境です。

## ディレクトリ

- [pg-lake/](pg-lake/README.md) — PostgreSQL + `pg_lake`。GCS 上の Iceberg テーブルへ、バッファ経由で書き込む検証。replica は [pg-lake/pg-lake-repl](pg-lake/pg-lake-repl/)、バックアップ / PITR は [pg-lake/pg-lake-backup](pg-lake/pg-lake-backup/)
- [pg-ducklake/](pg-ducklake/README.md) — PostgreSQL + `pg_ducklake`。GCS 上の DuckLake（Parquet）へ書き込む検証

手順は各ディレクトリの README から辿れます。

## ライセンス

MIT License です。本文は [LICENSE](LICENSE) を参照してください。
