# poc/pg-ducklake

PostgreSQL + `pg_ducklake` を Docker で動かし、GCS 上の DuckLake（Parquet）へ書き込む検証用ディレクトリ。

体裁は [`poc/pg-lake`](../pg-lake/) に合わせる。バッファテーブルと移送関数は置かない（inlining を使う）。

## 概要

- **実行基盤**: Docker（推奨イメージ `pgducklake/pgducklake:18-main`、単一コンテナ。測定は 1.0.3 未満禁止。`18-v1.0.3` は Hub に無い）
- **オブジェクトストレージ**: Google Cloud Storage（プレフィックスは `.../pg-ducklake/`。pg_lake と分離）
- **認証**: GCS HMAC（`.env`）。pg_lake の ADC JSON は使わない
- **書き込み経路**: `USING ducklake` へ直接 INSERT。`data_inlining_row_limit` でカタログ内 inlining と Parquet 直書きを切替
- **自動メンテ**: compose は `ducklake.maintenance_enabled=off`。flush / merge はシナリオで手動実行する

## ディレクトリ構成

```text
poc/pg-ducklake/
├── docker-compose.yml
├── .env.example
├── docker/scripts/
│   ├── init-extension.sql
│   └── init-gcs.sh
├── sql/
│   ├── s1_create_ducklake_logs.sql
│   ├── insert_ducklake_log.sql
│   ├── measure_single_inserts.sql
│   ├── flush_inlined_data.sql
│   ├── merge_adjacent_files.sql
│   └── list_data_files.sql
├── secrets/                 # HMAC は .env。JSON は不要
└── docs/
    ├── scenarios.md         # 手順書（上から実行）
    └── data-model.md        # オブジェクト定義（解説）
```

## 起動（最短）

```bash
cp .env.example .env
# GCS_LOCATION_PREFIX / GCS_KEY_ID / GCS_SECRET を編集
docker compose up -d
docker compose exec pg-ducklake psql -U postgres
```

シナリオに沿って SQL を実行する（テーブル作成・測定・flush・compaction）。

```bash
docker compose exec -T pg-ducklake psql -U postgres -f /sql/s1_create_ducklake_logs.sql
docker compose exec -T pg-ducklake psql -U postgres -f /sql/insert_ducklake_log.sql
docker compose exec -T pg-ducklake psql -U postgres -f /sql/measure_single_inserts.sql
docker compose exec -T pg-ducklake psql -U postgres -c "SELECT * FROM measure_single_inserts();"
```

ホスト公開ポートは **5433**（pg_lake の 5432 と同時起動できる）。  
既定は `18-main`（動くタグ）。実施日と digest を記録する。測定前に `auto_explain` が未ロードまたは無効であること（S0。`SHOW auto_explain.log_min_duration` の unrecognized でよい）。`18-v1.0.2` では測定しない。

`gs://` がイメージで拒否された場合は、`.env` のプレフィックスを `s3://<bucket>/pg-ducklake/` にし、必要なら `GCS_SECRET_TYPE=s3` を足して再初期化する（S0 に記録する）。

## ドキュメント

| 文書 | 内容 |
| --- | --- |
| [docs/scenarios.md](docs/scenarios.md) | 検証シナリオと手順（上から実行） |
| [docs/data-model.md](docs/data-model.md) | テーブル / inlining / flush / compaction の定義（解説。ここでは実行しない） |
| [sql/measure_single_inserts.sql](sql/measure_single_inserts.sql) | 1 件ずつ INSERT の平均レイテンシ測定 |
| [sql/flush_inlined_data.sql](sql/flush_inlined_data.sql) | inline 行の flush（S3） |
| [sql/merge_adjacent_files.sql](sql/merge_adjacent_files.sql) | Parquet compaction（S2c） |
| [sql/list_data_files.sql](sql/list_data_files.sql) | 現行 snapshot の論理ファイル一覧 |
