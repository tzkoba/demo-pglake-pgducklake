# poc/pg-lake

PostgreSQL + `pg_lake` を Docker で動かし、GCS 上の Iceberg テーブルへバッファ経由で書き込む検証用ディレクトリ。

## 概要

- **実行基盤**: Docker（`pg_lake` + `pgduck-server`）
- **オブジェクトストレージ**: Google Cloud Storage（LocalStack なし）
- **書き込み経路**: Postgres Heap バッファ → `pg_cron` 定期 flush → Iceberg

## ディレクトリ構成

```text
poc/pg-lake/
├── docker-compose.yml
├── .env.example
├── docker/scripts/          # コンテナ起動・初期化
│   ├── entrypoint-postgres.sh
│   ├── entrypoint-pgduck-server.sh
│   ├── init-postgres.sql
│   └── init-pgduck-server.sql
├── sql/
│   ├── flush_buffer_to_iceberg.sql
│   └── measure_single_inserts.sql
├── secrets/                 # 参考用 gcp-sa.json（gitignore）。検証済み認証は HMAC
├── pg-lake-repl/            # streaming replica 用の別 Compose（本体とは同時起動可）
├── pg-lake-backup/          # バックアップ / リストア / PITR 用の別 Compose
└── docs/
    ├── scenarios.md              # 手順書（上から実行）
    ├── data-model.md             # オブジェクト定義（解説）
    ├── streaming-replication.md  # replica で Iceberg を読む話（解説）
    └── setup-gcp-sa.md
```

## 起動（最短）

1. upstream でイメージをビルドする（初回。`task` コマンドが必要）

```bash
git clone https://github.com/Snowflake-Labs/pg_lake.git
cd pg_lake/docker
task build:local
```

2. 本ディレクトリで環境を用意する

```bash
cp .env.example .env
# GCS_LOCATION_PREFIX と GCS HMAC（GCS_KEY_ID / GCS_SECRET）を編集
docker compose up -d
```

3. シナリオに沿って SQL を実行する（テーブル・View・cron はシナリオ内、移送関数は `sql/`）

```bash
docker compose exec -T pg_lake-postgres psql -U postgres -f /sql/flush_buffer_to_iceberg.sql
docker compose exec -T pg_lake-postgres psql -U postgres -f /sql/measure_single_inserts.sql
```

## ドキュメント

| 文書 | 内容 |
| --- | --- |
| [docs/scenarios.md](docs/scenarios.md) | 検証シナリオと手順（上から実行） |
| [docs/data-model.md](docs/data-model.md) | テーブル / View / flush / VACUUM の定義（解説。ここでは実行しない） |
| [docs/streaming-replication.md](docs/streaming-replication.md) | streaming replication と standby からの Iceberg 読み（解説） |
| [pg-lake-repl/](pg-lake-repl/README.md) | 本体とは別 Compose で primary / standby を組む検証 |
| [pg-lake-backup/](pg-lake-backup/README.md) | 本体とは別 Compose でバックアップ時点へのリストアと PITR を検証 |
| [docs/setup-gcp-sa.md](docs/setup-gcp-sa.md) | SA JSON の作成手順（未検証・参考） |
| [sql/flush_buffer_to_iceberg.sql](sql/flush_buffer_to_iceberg.sql) | バッファ → Iceberg 移送関数 |
| [sql/measure_single_inserts.sql](sql/measure_single_inserts.sql) | 1 件ずつ INSERT の平均レイテンシ測定 |
