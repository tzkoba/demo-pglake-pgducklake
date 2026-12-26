# pg-lake/pg-lake-backup

`pg-lake` の単体 PoC とは別の Docker Compose で、物理バックアップからのリストアと PITR を検証する。

本体の `pg-lake/docker-compose.yml` と replica 用の `pg-lake-repl` は変更しない。3 スタックは同時に起動してよい。GCS prefix は必ず分ける。

最初から `archive_mode = on` にしてある。同じ構成のまま、次の 2 つを試す。

- バックアップ時点へのリストア（`recovery.signal` を置かない。アーカイブは再生しない）
- PITR（`recovery.signal` と `restore_command` で、記録した時刻までアーカイブを再生する）

どちらも **元インスタンスを止めてから** PGDATA を戻す。書き手は 1 台のままなので、`CALL lake_table.finish_postgres_recovery();` は使わない。

手順は [docs/scenarios.md](docs/scenarios.md)。

## 何を検証するか

- `pg_basebackup` が運ぶのは Heap と Iceberg カタログで、GCS 上の Parquet は運ばないこと
- バックアップ後に入れた行が、バックアップ時点へのリストアで見えなくなること
- PITR で、目標時刻より前の行は残り、あとの行は見えないこと
- Iceberg の件数は Postgres カタログが指すスナップショットで決まること（GCS に後から書いたファイルが残っても、カタログが古ければ読めない）

## 構成図

WAL アーカイブとベースバックアップは PGDATA の外に置く。リストアで PGDATA を捨てても、バックアップ本体とアーカイブは残る。

```mermaid
flowchart TB
  App["アプリ / psql"]

  subgraph compose [pg-lake-backup]
    PG["PostgreSQL + pg_lake<br/>archive_mode = on"]
    Duck["pgduck_server"]
    PGDATA["volume backup-pgdata<br/>Heap + Iceberg カタログ"]
    Archive["volume backup-wal-archive<br/>archive_command のコピー先"]
    Base["bind ./backup<br/>pg_basebackup の出力"]
    PG --- PGDATA
    PG -->|"Unix socket"| Duck
    PG -->|"埋まった WAL をコピー"| Archive
    PG -->|"pg_basebackup -X stream"| Base
  end

  GCS["GCS gs://bucket/pg-lake-backup/"]
  Duck -->|"Parquet / metadata"| GCS
```

| 置き場 | 中身 | リストアで消えるか |
| --- | --- | --- |
| `backup-pgdata` | Heap、Iceberg カタログ、`pg_wal` | 消してベースバックアップで置き換える |
| `backup-wal-archive` | アーカイブした WAL | 残す（PITR が読む） |
| `./backup` | ベースバックアップ | 残す（何度でも戻せる） |
| GCS | Parquet / Iceberg metadata | 戻さない。カタログの `metadata_location` が指す |

`pgsql_tmp` と Unix socket も named volume だが、バックアップ対象ではない。

## 本体 PoC との隔離

| 項目 | 本体 `pg-lake` | replica `pg-lake-repl` | このディレクトリ |
| --- | --- | --- | --- |
| 起動 | `cd pg-lake && docker compose up -d` | `cd pg-lake/pg-lake-repl && docker compose up -d` | `cd pg-lake/pg-lake-backup && docker compose up -d` |
| Compose プロジェクト | `pg-lake` | `pg-lake-repl` | `pg-lake-backup` |
| ホストポート | 5432 | 5434 / 5435 | 5436 |
| GCS prefix | `.../pg-lake/` | `.../pg-lake-repl/` | **必ず別**（例: `.../pg-lake-backup/`） |
| 認証 | HMAC（`GCS_KEY_ID` / `GCS_SECRET`）。`secrets/gcp-sa.json` は参考 | 同じ HMAC。JSON パスも親と同じ | 同じ HMAC。`../secrets/gcp-sa.json` もマウントする |

このファイルを親ディレクトリから `docker compose -f pg-lake-backup/docker-compose.yml` で上げない。親の `.env`（`PG_PORT=5432` など）を拾う。

## 起動

イメージは本体 PoC と同じ `pg_lake:local` / `pgduck-server:local` を使う。未ビルドなら親 README の upstream `task build:local` を先に行う。

```bash
cd pg-lake/pg-lake-backup
cp .env.example .env
# GCS_LOCATION_PREFIX を本体・replica と重ならない gs://.../pg-lake-backup/ にする
# GCS HMAC（GCS_KEY_ID / GCS_SECRET）を編集する
# 親の secrets/gcp-sa.json が通常ファイルであること（HMAC 利用時は空ファイルで可）
docker compose up -d
docker compose ps
```

接続（ホストの 5436 ではなく、コンテナの `psql`）:

```bash
docker compose exec -T backup-postgres psql -U postgres
```

SQL と `pgduck_server` の entrypoint は親ディレクトリをマウントする。flush 関数は親の `sql/flush_buffer_to_iceberg.sql`。

## サービス

| サービス | コンテナ | 役割 |
| --- | --- | --- |
| `backup-postgres` | `pg-lake-backup-postgres` | 書き込み、`pg_basebackup` の元、WAL アーカイブ |
| `backup-pgduck` | `pg-lake-backup-pgduck` | GCS への読み書き |

リストア中も `backup-pgduck` は上げたままにする。Iceberg の `SELECT` に要る。

## リストアの入口

Postgres を止めてから、PGDATA だけをベースバックアップで置き換える。

```bash
docker compose stop backup-postgres
# バックアップ時点へ戻す
docker compose run --rm --no-deps -e RESTORE_MODE=backup \
  --entrypoint /restore-pgdata.sh backup-postgres
# PITR
docker compose run --rm --no-deps \
  -e RESTORE_MODE=pitr \
  -e RECOVERY_TARGET_TIME='...' \
  -e RECOVERY_TARGET_TIMELINE=1 \
  --entrypoint /restore-pgdata.sh backup-postgres
docker compose start backup-postgres
```

`RESTORE_MODE=backup` では `recovery.signal` を置かない。`archive_mode=on` でも、アーカイブは再生されない。

## やらないこと

- 本体 S0–S7、replica R0–R5 の再実行
- 元を動かしたままのクローンと `finish_postgres_recovery()`
- 新しい別インスタンスへのリストア（このスタックは同じ PGDATA volume に戻す）
- `pg_dump` による論理コピー
- 同じ Iceberg location への二系統書き
