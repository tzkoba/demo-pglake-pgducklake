# pg-lake/pg-lake-repl

`pg-lake` の単体 PoC とは別の Docker Compose で、PostgreSQL streaming replication と standby からの Iceberg 読みを検証する。

本体の `pg-lake/docker-compose.yml` は変更しない。両方を同時に起動してよい。

## 何を検証するか

- primary の Heap / Iceberg カタログが WAL で standby に届くこと
- Parquet と Iceberg メタデータは WAL に乗らず、両系が同じ GCS prefix を見ること
- standby は読むだけで、flush や Iceberg への書き込みはできないこと
- 各 Postgres に Unix socket の `pgduck_server` が 1 つずつ要ること
- 旧 primary を止めて standby を昇格したあと、同じ Iceberg `location` へ書き続けられること（R5）

動きの解説は親の [docs/streaming-replication.md](../docs/streaming-replication.md)。手順は [docs/scenarios.md](docs/scenarios.md)。

## 本体 PoC との隔離

| 項目 | 本体 `pg-lake` | このディレクトリ |
| --- | --- | --- |
| 起動 | `cd pg-lake && docker compose up -d` | `cd pg-lake/pg-lake-repl && docker compose up -d` |
| Compose プロジェクト | `pg-lake` | `pg-lake-repl`（compose の `name:`） |
| ホストポート | 5432 | primary 5434 / standby 5435 |
| GCS prefix | `.../pg-lake/` | **必ず別**（例: `.../pg-lake-repl/`） |
| 認証 | HMAC（`GCS_KEY_ID` / `GCS_SECRET`）。`secrets/gcp-sa.json` は参考 | 同じ HMAC。JSON パスも親と同じ |

同じ Iceberg `location` に本体 PoC とこの primary が両方書くとカタログが壊れる。prefix を分けないで起動しない。

このファイルを親ディレクトリから `docker compose -f pg-lake-repl/docker-compose.yml` で上げない。親の `.env`（`PG_PORT=5432` など）を拾う。

## 起動

イメージは本体 PoC と同じ `pg_lake:local` / `pgduck-server:local` を使う。未ビルドなら親 README の upstream `task build:local` を先に行う。

```bash
cd pg-lake/pg-lake-repl
cp .env.example .env
# GCS_LOCATION_PREFIX を本体と重ならない gs://.../pg-lake-repl/ にする
# GCS HMAC（GCS_KEY_ID / GCS_SECRET）を編集する
# 親の secrets/gcp-sa.json が通常ファイルであること（HMAC 利用時は空ファイルで可）
docker compose up -d
docker compose ps
```

接続:

```bash
docker compose exec -T primary-postgres psql -U postgres
docker compose exec -T standby-postgres psql -U postgres
```

SQL と `pgduck_server` の entrypoint は親ディレクトリをマウントする。flush 関数は親の `sql/flush_buffer_to_iceberg.sql`。

## サービス

1 ファイル・4 サービス。`pgduck_server` の socket と `pgsql_tmp` は primary 側と standby 側で分ける。

| サービス | コンテナ | 役割 |
| --- | --- | --- |
| `primary-postgres` | `pg-lake-repl-primary` | 書き込み、WAL 送信、`pg_cron` 定義 |
| `primary-pgduck` | `pg-lake-repl-primary-pgduck` | primary から GCS へ書く |
| `standby-postgres` | `pg-lake-repl-standby` | hot standby。WAL を適用して読む |
| `standby-pgduck` | `pg-lake-repl-standby-pgduck` | standby から同じ GCS を読む |

GCS 認証は WAL に乗らない。standby の `pgduck_server` にも同じ HMAC（`GCS_KEY_ID` / `GCS_SECRET`）が要る。

## やらないこと

- 本体 `pg-lake` の scenarios（S0–S7）の再実行・再測定
- 旧 primary を戻しての二系統書き、`pg_rewind`、Patroni 等の自動 HA
- 同じ Iceberg location への二系統書き（R5 のあと旧 primary を戻しても standby にはならない。止めたままにする）
- 本番向けのレプリケーション運用（TLS、スロット監視、遅延アラート）
