# pg_lake 検証シナリオ

本書は `poc/pg-lake` で実施する検証の**手順書**である。上から順に実行する。  
オブジェクトの定義・採番・flush / VACUUM の意味は [data-model.md](data-model.md)。  

オブジェクトストレージは議論中の S3 Tables ではなく **Google Cloud Storage (GCS)** を使う。  
カタログは pg_lake の **Postgres 内蔵カタログ** を Single Source of Truth とする（マネージド Iceberg Catalog との二重管理は行わない）。

---

## 1. 検証の目的

| ID | 目的 |
| --- | --- |
| G1 | Docker 上の pg_lake から GCS 上の Iceberg テーブルへ読み書きできること |
| G2 | バッファへの 1 件ずつ INSERT と、Iceberg 直書きとの平均レイテンシ比較 |
| G3 | pg_cron によりバッファから Iceberg へ定期マイクロバッチ移送できること |
| G4 | 移送中もバッファへの INSERT が継続でき、二重転送・取りこぼしが起きないこと |
| G5 | UNION ALL View でバッファと Iceberg を透過参照できること |
| G6 | Iceberg 直書き後の極小 Parquet を `VACUUM (ICEBERG)` で compaction できること |

非目的（本 PoC では扱わない）:

- S3 Tables / BigQuery Managed Iceberg など **外部 REST Catalog** との同期。pg_lake 3.5 で Lakekeeper / Nessie 読み取りと vended credentials は入ったが、本 PoC では扱わない（Postgres 内部カタログ + GCS のまま）
- Spark / Athena / BigQuery など他エンジンからの同一カタログ参照
- streaming replication / HA。本手順では組まない。解説は [streaming-replication.md](streaming-replication.md)。Compose は [pg-lake-repl](../pg-lake-repl/README.md)
- 物理バックアップ、バックアップ時点へのリストア、PITR。本手順では組まない。Compose は [pg-lake-backup](../pg-lake-backup/README.md)
- 本番向け性能チューニングやコンパクション運用の最適化

---

## 2. 前提構成

### 2.1 コンポーネント

```mermaid
flowchart TB
  App["アプリ / psql"]

  subgraph Docker["Docker Compose"]
    PG["PostgreSQL + pg_lake + pg_cron"]
    Duck["pgduck_server / DuckDB"]

    Buffer["buffer_logs Heap"]
    IcebergTbl["iceberg_logs USING iceberg"]
    View["all_logs UNION ALL View"]
    Flush["flush_buffer_to_iceberg + cron.schedule"]

    PG --- Buffer
    PG --- IcebergTbl
    PG --- View
    PG --- Flush
  end

  GCS["GCS bucket gs://bucket/prefix"]

  App -->|"1件ずつ INSERT"| Buffer
  Flush -->|"DELETE RETURNING + INSERT"| IcebergTbl
  View -.->|"透過参照"| Buffer
  View -.->|"透過参照"| IcebergTbl
  PG <-->|"Unix socket クエリ委譲"| Duck
  Duck -->|"Parquet / Iceberg metadata"| GCS
  IcebergTbl -.->|"データ実体"| GCS
```

### 2.2 技術前提

| 項目 | 内容 |
| --- | --- |
| 実行環境 | Docker Compose（pg_lake-postgres + pgduck_server） |
| オブジェクトストレージ | GCS（`gs://`） |
| Iceberg 配置先 | `pg_lake_iceberg.default_location_prefix = 'gs://<bucket>/<prefix>'` |
| 認証 | GCS HMAC（`.env` の `GCS_KEY_ID` / `GCS_SECRET`）。SA JSON / ADC は未検証（おそらく pg_lake 側。参考のみ） |
| スケジューラ | `pg_cron` |
| バッファ | Postgres 通常テーブル（Heap） |
| Iceberg | `CREATE TABLE ... USING iceberg` |

### 2.3 カタログ方針（重要）

ideas ドキュメントの結論どおり、pg_lake は **Postgres 内部カタログ完結型** である。

- 本 PoC は GCS 上に Iceberg データファイル／メタデータを置き、**カタログの正は Postgres** とする
- そのため「Postgres 経由で最新状態を追えること」を成功条件にする
- 他エンジンから同一メタデータを REST Catalog として共有することは対象外

### 2.4 必要な準備（実施前チェック）

1. Docker / Docker Compose が使えること
2. [Task](https://taskfile.dev/)（`task` コマンド）が使えること。upstream の `task build:local` に必要
3. GCS バケットと書き込み可能なサービスアカウントがあること
4. バケットプレフィックス（例: `gs://my-poc-bucket/pg-lake/`）を決めてあること
5. [`.env.example`](../.env.example) を `.env` にし、`GCS_LOCATION_PREFIX` と GCS HMAC（`GCS_KEY_ID` / `GCS_SECRET`）を入れること。SA JSON / ADC は未検証（参考: [setup-gcp-sa.md](setup-gcp-sa.md)）
6. upstream 公式 Docker で `pg_lake:local` / `pgduck-server:local` をビルド済みであること（イメージに `pg_cron` 同梱）。拡張は **3.5.9 以降**を推奨する。`task build:local` なら upstream の commit も記録する

### 2.5 LocalStack を外した GCS 構成（配置済み）

公式の [`docker/docker-compose.yml`](https://github.com/Snowflake-Labs/pg_lake/blob/main/docker/docker-compose.yml) は LocalStack 前提だが、**本 PoC 用のファイルはすでに LocalStack なし／GCS 向けで配置済み**である。起動コマンドは S0。

| PoC ファイル | 役割 |
| --- | --- |
| [`docker-compose.yml`](../docker-compose.yml) | `pg_lake-postgres` + `pgduck-server` のみ（LocalStack なし） |
| [`docker/scripts/entrypoint-postgres.sh`](../docker/scripts/entrypoint-postgres.sh) | `gs://` prefix・`pg_cron` preload |
| [`docker/scripts/entrypoint-pgduck-server.sh`](../docker/scripts/entrypoint-pgduck-server.sh) | GCS SECRET 初期化（ADC または HMAC） |
| [`docker/scripts/init-postgres.sql`](../docker/scripts/init-postgres.sql) | `pg_lake` / `pg_cron` 拡張作成 |
| [`docker/scripts/init-pgduck-server.sql`](../docker/scripts/init-pgduck-server.sql) | DuckDB GCS `credential_chain` SECRET |
| [`.env.example`](../.env.example) | `GCS_LOCATION_PREFIX` 等 |

---

## 3. 実施

上から順に実行する。各シナリオは「手順 → 確認観点 → 合格条件」。オブジェクト定義は [data-model.md](data-model.md)。

| 順 | ID | 名称 | 目的 |
| --- | --- | --- | --- |
| 1 | S0 | 環境起動と接続確認 | G1 |
| 2 | S1 | GCS 上への Iceberg 作成と疎通 | G1 |
| 3 | S2 | バッファ 100 件 INSERT + 平均レイテンシ | G2 |
| 4 | S2b | Iceberg 直書き 100 件 + 平均レイテンシ | G2 |
| 5 | S2c | Iceberg compaction（VACUUM） | G6 |
| 6 | S3 | 手動 flush（関数単体） | G3, G4 |
| 7 | S5 | UNION ALL View の透過参照と一貫性 | G5 |
| 8 | S4 | pg_cron による定期移送 | G3 |
| 9 | S6 | 同時実行（SKIP LOCKED） | G4 |
| 10 | S7 | GCS 障害時のロールバック／リトライ | G3, G4 |

S5 を S4 より前にする。cron を先に入れると S2 の測定中にバッファが流れ、S5 の「未移送 + 移送済み」も作れない。ID は実施記録と揃えるため振り直さない。

### S0. 環境起動と接続確認

upstream 公式 Docker は LocalStack 前提だが、本 PoC の compose は LocalStack なし／GCS 向けである。

**手順**

1. 初回のみ、upstream でイメージをビルドする（§2.4 のとおり `task` が必要）

```bash
git clone https://github.com/Snowflake-Labs/pg_lake.git
cd pg_lake/docker
task build:local   # -> pg_lake:local / pgduck-server:local
```

2. PoC の環境変数と認証を用意し、Compose で起動する

```bash
cd poc/pg-lake
cp .env.example .env
# .env の GCS_LOCATION_PREFIX と GCS HMAC（GCS_KEY_ID / GCS_SECRET）を実値に変更
docker compose up -d
docker compose ps   # localstack が居ないこと
docker compose exec -T pg_lake-postgres psql -U postgres -c "SHOW pg_lake_iceberg.default_location_prefix;"
```

3. GCS 認証情報が pgduck_server / Postgres から参照できることを確認する
4. `docker compose exec pg_lake-postgres psql -U postgres` で Postgres に接続する
5. 拡張を有効化する

```sql
CREATE EXTENSION IF NOT EXISTS pg_lake CASCADE;
CREATE EXTENSION IF NOT EXISTS pg_cron;  -- 未導入ならセットアップ側で対応
```

6. Iceberg の配置先を確認する

起動時に `.env` の `GCS_LOCATION_PREFIX` が `postgresql.conf` へ入る。直前の `docker compose exec -T ... SHOW` で `gs://...` を見ているなら再設定は不要。

```sql
SHOW pg_lake_iceberg.default_location_prefix;
```

`gs://...` でなければ `.env` を直してコンテナを作り直す。応急で上書きする場合だけ次を使う（プレースホルダのまま実行しない。変更後は再接続する）。

```sql
ALTER DATABASE postgres
  SET pg_lake_iceberg.default_location_prefix TO 'gs://<bucket>/<prefix>';
```

7. 拡張バージョンを記録する（推奨は 3.5.9 以降。`task build:local` なら upstream commit も残す）

```sql
SELECT extname, extversion
FROM pg_extension
WHERE extname IN ('pg_lake', 'pg_cron');
```

**確認観点**

- LocalStack コンテナが compose に存在しない
- コンテナが healthy
- `SHOW` で `gs://...` が見える
- `pg_cron` / `pg_lake` 関連拡張が `\dx` に出る
- `pg_lake` の `extversion` が 3.5.9 以降である（未満なら記録し、可能なら上げる）

**合格条件**

- 上記がすべて成功し、エラーなく接続できる

---

### S1. GCS 上への Iceberg 作成と疎通

100 件測定は S2b で行う。ここでは作成と GCS 疎通だけを短く確認する。  
採番シーケンスを共有するため、**先に `buffer_logs` を作成する**。  
`id` の意味と、UNIQUE が効く範囲（Heap の PK のみ。Iceberg では強制できない）は [data-model.md](data-model.md) §2。  
Iceberg 仕様（v2 / v3 は一意性を保証も要求もしない。v4 の PK も既定では強制しない）は同 §2.4。

**手順**

1. `buffer_logs` を作成する（`buffer_logs_id_seq` が作られる。定義は [data-model.md](data-model.md)）

```sql
CREATE TABLE buffer_logs (
    id BIGSERIAL PRIMARY KEY,
    device_id INT NOT NULL,
    payload JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
```

2. `iceberg_logs` を作成する（バッファより後。`id BIGINT NOT NULL`。PK / UNIQUE は付けない。付けても Iceberg では強制できない）

```sql
CREATE TABLE iceberg_logs (
    id BIGINT NOT NULL,
    device_id INT,
    payload JSONB,
    created_at TIMESTAMPTZ
) USING iceberg;
```

3. 数件 INSERT する（測定ループは使わない）。`id` は同じシーケンスから採る

```sql
INSERT INTO iceberg_logs (id, device_id, payload, created_at)
VALUES (
    nextval(pg_get_serial_sequence('buffer_logs', 'id')),
    1,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text), 1, 8)
    ),
    clock_timestamp()
);
```

4. 件数を確認する

```sql
SELECT count(*) FROM iceberg_logs;
```

5. カタログの `metadata_location` が `gs://` 配下であることを確認する

```sql
SELECT table_name, metadata_location
FROM iceberg_tables
WHERE table_name = 'iceberg_logs';
```

`SELECT * FROM iceberg_tables;` でもよい。`metadata_location` が `gs://.../metadata/...json` であること。

6. GCS コンソール／`gcloud storage ls` でオブジェクトが作成されていることを確認する

**確認観点**

- Postgres からの SELECT が成功する
- 実体が GCS に存在する
- 疎通行にも `id` が付いている

**合格条件**

- INSERT した件数が SELECT と一致し、GCS 上に metadata / data が存在する

---

### S2. バッファ 100 件 INSERT + 平均レイテンシ

**目的**

Heap バッファへ 1 件ずつ書き込み、INSERT の平均レイテンシを測る（S2b と比較する）。

**手順**

1. `buffer_logs` が S1 で作成済みであることを確認する
2. 測定関数を読み込む（psql の `\i`。次の `SELECT` と同じ貼り付けにしない。実装は [data-model.md](data-model.md) §6）

```
\i /sql/measure_single_inserts.sql
```

3. バッファへ 100 件 INSERT して平均を測る

```sql
SELECT * FROM measure_single_inserts('buffer');
```

出力例（ローカル Docker 上の Heap。環境で数十%は動く）:

```
NOTICE:  target=buffer, n=100, avg_ms=0.171, min_ms=0.061, max_ms=1.992, total_insert_ms=17.058 (sleep excluded)
 target |  n  | avg_ms | min_ms | max_ms | total_insert_ms
--------+-----+--------+--------+--------+-----------------
 buffer | 100 |  0.171 |  0.061 |  1.992 |          17.058
```

4. NOTICE / 結果行の `avg_ms` `min_ms` `max_ms` を記録する（sleep 除外）
5. `SELECT count(*) FROM buffer_logs;` が 100 であることを確認する
6. この時点では `iceberg_logs` の件数が増えていないことを確認する（flush 前）

**確認観点**

- 100 件がバッファに残る
- Iceberg 側は未移送のまま
- 平均レイテンシが記録できる

**合格条件**

- 投入件数がバッファに残り、Iceberg 件数は変化しない
- `n=100` の平均レイテンシが表示される

---

### S2b. Iceberg 直書き 100 件 + 平均レイテンシ

**目的**

S2 と同じ条件で Iceberg へ直接 INSERT し、平均レイテンシを比較する。

`id` は `buffer_logs_id_seq` から採る（S2 のバッファ INSERT と同じ空間）。Iceberg に PK / UNIQUE はないため、空にせず再実行すると行は増え、キー重複エラーにはならない。シーケンスは巻き戻らないので、再実行後の新しい `id` は既存より大きくなる。

再実行してよい。手順 1 の `DELETE` からやり直す。`buffer_logs` の 100 件は消さない。autovacuum（約 10 分）が先に走って 1 ファイルにまとまっているときは、S2c の前にここからやり直す。

**手順**

1. 測定前に既存の Iceberg 行を空にする（シーケンスはリセットしない。初回は S1 の疎通行、再実行時は前回の 100 件）

```sql
DELETE FROM iceberg_logs;
-- DROP TABLE する場合は RESTART IDENTITY を使わず、[data-model.md](data-model.md) の Iceberg DDL で作り直す
```

2. S2 と同じ測定関数を Iceberg 向けに実行する

```sql
SELECT * FROM measure_single_inserts('iceberg');
```

出力例（同じ 100 件・1 件ずつ。Iceberg 実体は GCS）:

```
NOTICE:  target=iceberg, n=100, avg_ms=355.995, min_ms=155.319, max_ms=894.700, total_insert_ms=35599.477 (sleep excluded)
 target  |  n  | avg_ms  | min_ms  | max_ms  | total_insert_ms
---------+-----+---------+---------+---------+-----------------
 iceberg | 100 | 355.995 | 155.319 | 894.700 |       35599.477
```

上の例では比（iceberg / buffer）は約 2080。支配項はオブジェクトストレージへの Iceberg コミット（データファイルと metadata の複数 PUT）であり、ローカル Heap の 0.17ms は誤差。往復 1 回分の ping ではない。

3. NOTICE / 結果行を記録し、S2 の `avg_ms` と比較する
4. `SELECT count(*) FROM iceberg_logs;` が 100 であること、`id` がバッファ側より大きい値になっていることを確認する
5. **測定の直後に** 現行スナップショットのファイル数を確認する（待たない。約 10 分置くと autovacuum で 1 ファイルになる）

```sql
SELECT count(*) AS files,
       sum(f.record_count) AS rows,
       sum(f.file_size_in_bytes) AS bytes
FROM iceberg_tables t,
     lake_iceberg.files(t.metadata_location) f
WHERE t.table_name = 'iceberg_logs';
```

出力例（測定直後。待たない）:

```
 files | rows | bytes
-------+------+-------
   100 |  100 | 89009
```

想定: `files` がおおよそ 100、`rows` が 100。1 ファイルあたりは数百バイト〜数 KB。`files` が 1 なら autovacuum が先に走っているので、手順 1 からやり直してすぐこの SELECT をする。

**確認観点**

- 測定条件（100 件・1 件ずつ・1 秒 sleep・ランダム JSONB）が S2 と同一
- Iceberg 直書きは 1 INSERT ごとに GCS への書き込みが入り、バッファより遅くなる想定
- 直書き直後は極小 Parquet が件数ぶんある（compaction 前）

**合格条件**

- `n=100` の平均レイテンシが表示される
- S2 の `avg_ms` と並べて記録できる
- 測定直後の `lake_iceberg.files` で `files ≈ 100` / `rows = 100` を記録できる

---

### S2c. Iceberg compaction（VACUUM）

**目的**

S2b の 1 件ずつ直書きで増えた極小 Parquet を、`VACUUM (ICEBERG)` で結合できることを確認する。S3 のバッファ flush とは別検証である。

**手順**

1. S2b 手順 5 で `files ≈ 100` を取った直後の `iceberg_logs`（論理件数 100）を使う。待たない
2. そのファイル数を compaction 前として記録する（[data-model.md](data-model.md)）。すでに 1 ファイルなら S2b を `DELETE` からやり直す
3. 手動 compaction を実行する

```sql
VACUUM (ICEBERG);
```

4. 再度ファイル一覧を取り、ファイル数が減っていること（または 1 ファイルあたりの `record_count` / サイズが増えていること）を確認する

```sql
SELECT count(*) AS files,
       sum(f.record_count) AS rows,
       sum(f.file_size_in_bytes) AS bytes
FROM iceberg_tables t,
     lake_iceberg.files(t.metadata_location) f
WHERE t.table_name = 'iceberg_logs';
```

出力例（S2b 直後の 100 ファイルに対する VACUUM 後）:

```
 files | rows | bytes
-------+------+-------
     1 |  100 |  7135
```

`files` と `bytes` は減り、`rows` は 100 のまま。

5. `SELECT count(*) FROM iceberg_logs;` が 100 のままであること

**確認観点**

- autovacuum（約 10 分）が先に走ると差分が小さいことがある。その場合は記録し、必要なら S2b をやり直してすぐ VACUUM する
- 論理データは消えず、ファイル配置だけが変わる

**合格条件**

- VACUUM がエラーなく完了する
- 論理件数が変わらない
- ファイル数の減少、またはファイルあたり行数の増加を記録できる

---

### S3. 手動 flush（関数単体）

**手順**

1. バッファに既知件数があることを確認する（S2 実施後なら 100 件）

```sql
SELECT count(*) FROM buffer_logs;
SELECT count(*) FROM iceberg_logs;
```

2. flush 前の Iceberg 件数を記録する（S2b / S2c 実施後は 100 件のことがある）
3. 移送関数を読み込む（psql の `\i`。次の `SELECT` と同じ貼り付けにしない。init では載らない。実装は [data-model.md](data-model.md) §4）

```
\i /sql/flush_buffer_to_iceberg.sql
```

4. 手動 flush を実行する。`(10000, 3)` は「最大 10000 件 / 失敗時 3 回まで」。S2 のバッファ 100 件なら 1 回で全部移るので、この値でよい。戻り値が 100 であること。

```sql
SELECT flush_buffer_to_iceberg(10000, 3);
```

5. バッファ件数 = 0、Iceberg 件数 = flush 前件数 + 移送件数 であることを確認する（S2c 直後なら 0 と 200）
6. 移送した行の `id` が Iceberg に残っていること（バッファからは消えていること）を確認する。`id` は再採番せずコピーする。シーケンスは `DELETE` でも巻き戻らない

```sql
SELECT last_value FROM buffer_logs_id_seq;

SELECT min(id), max(id), count(*) FROM iceberg_logs;
```

出力例（S1 疎通で若い `id` を消費したあと。値は環境で変わる）:

```
 last_value
------------
        302

 min | max | count
-----+-----+-------
   3 | 302 |   200
```

`last_value` と `max(id)` が一致し、`count` が 200 なら、flush 分は直書き分より小さい `id` として残っている。`min` が 1 でなくてもよい（S1 の行を `DELETE` してもシーケンスは戻らない）。

```sql
SELECT id, count(*) FROM iceberg_logs GROUP BY id HAVING count(*) > 1;
```

重複行が 0 件であること。

7. flush 中に別セッションからバッファへ INSERT した場合、新規行がバッファに残り、既存行のみ移送されることを確認する

**確認観点**

- 移送件数の正確性（増加分で見る）
- `id` が再採番されずコピーされていること
- 移送中 INSERT との境界（`id` / SKIP LOCKED）が壊れていないこと

**合格条件**

- 既知データが欠落なく Iceberg へ移る（増加分が移送件数と一致）
- flush 開始後に入った行はバッファに残る

---

### S5. UNION ALL View の透過参照と一貫性

S3 直後はバッファ 0・Iceberg 200。View は未作成。cron はまだ登録しない。

**手順**

1. `all_logs` View を作成する（定義は [data-model.md](data-model.md)）

```sql
CREATE OR REPLACE VIEW all_logs AS
SELECT id, device_id, payload, created_at FROM buffer_logs
UNION ALL
SELECT id, device_id, payload, created_at FROM iceberg_logs;
```

2. バッファに未移送データを入れる（Iceberg の移送済み 200 件はそのまま）

```sql
INSERT INTO buffer_logs (device_id, payload)
SELECT
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )
FROM generate_series(1, 20) AS g;
```

3. `all_logs` がバッファ + Iceberg の合計になることを確認する

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
```

想定: `buffer_n=20`、`iceberg_n=200`、`all_n=220`。

4. flush を 1 回実行し、`all_logs` の合計が変わらないこと（重複なし・欠落なし）を確認する

```sql
SELECT count(*) AS all_before FROM all_logs;

SELECT flush_buffer_to_iceberg(10000, 3);

SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
```

想定: 戻り値 20、`all_before=220`、flush 後は `buffer_n=0`、`iceberg_n=220`、`all_n=220`。

5. 別セッションから View を読み、flush の COMMIT 前後で件数が欠けないことを確認する。先に未移送行を戻す

```sql
INSERT INTO buffer_logs (device_id, payload)
SELECT
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )
FROM generate_series(1, 20) AS g;
```

セッション A（この `psql`）:

```sql
BEGIN;
SELECT flush_buffer_to_iceberg(10000, 3);
```

セッション B（別ターミナル。A が `COMMIT` する前）:

```bash
docker compose exec pg_lake-postgres psql -U postgres
```

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
```

未コミットの DELETE / INSERT は他セッションから見えないので、B は `buffer_n=20`、`iceberg_n=220`、`all_n=240` のまま。欠けていないこと。

セッション A:

```sql
COMMIT;
```

両セッション:

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
```

想定: `buffer_n=0`、`iceberg_n=240`、`all_n=240`（COMMIT 前後で `all_n` は 240 のまま）。

6. 実行計画を確認する。`VERBOSE` で DuckDB に送った SQL と `Data Files Scanned` が見える

```sql
EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT * FROM all_logs WHERE device_id = 1;

EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT count(*) FROM all_logs;
```

出力例（ポイントクエリ。バッファ空・Iceberg に `device_id=1` が 3 行）:

```
Append  (actual time=9.577..9.626 rows=3.00)
  -> Seq Scan on public.buffer_logs  (actual time=0.038..0.038 rows=0.00)
        Filter: (buffer_logs.device_id = 1)
  -> Foreign Scan on public.iceberg_logs  (actual time=9.526..9.571 rows=3.00)
        Engine: DuckDB
        Data Files Scanned: 3
        Vectorized SQL:  SELECT "id", "device_id", "payload", "created_at"
          FROM public.iceberg_logs ...
          WHERE ("device_id" = 1)
        -> READ_PARQUET
              Filters: device_id=1
Execution Time: 14.096 ms
Not Vectorized Constructs:
  1: Table  public.buffer_logs
```

出力例（`count(*)`。Iceberg 220 行を Postgres が数える）:

```
Aggregate  (actual time=5.381..5.383 rows=1.00)
  Output: count(*)
  -> Append  (actual time=5.198..5.355 rows=220.00)
       -> Seq Scan on public.buffer_logs  (rows=0.00)
       -> Foreign Scan on public.iceberg_logs  (actual time=5.175..5.312 rows=220.00)
             Engine: DuckDB
             Data Files Scanned: 3
             Vectorized SQL:  SELECT NULL::"text" AS "?column?"
               FROM public.iceberg_logs ...
             -> PROJECTION  ?column?
                  -> PROJECTION  42
                       -> READ_PARQUET  Projections: (空)
Execution Time: 7.452 ms
Not Vectorized Constructs:
  1: Table  public.buffer_logs
```

読み方:

- `UNION ALL` の `Append` は、行が片方にしかなくても両子を実行する。View が配置先を隠すための動作。空のバッファは Seq Scan で 0.04ms 未満なので、今の件数では問題にならない
- `Not Vectorized Constructs: public.buffer_logs` が「Heap が混ざるので全体は DuckDB に出せない」印。トップが `Custom Scan (Query Pushdown)` にならない
- ポイントクエリは Iceberg 側で `WHERE device_id = 1` が Vectorized SQL に入り、`READ_PARQUET` に `Filters` が付く。全列を読む。実行時間のほぼ全部が Foreign Scan（約 9.5ms）
- `count(*)` の集計ノードは **Postgres の `Aggregate`**。DuckDB が `count(*)` まで終わっているなら Foreign Scan は `rows=1` になる。この例は `rows=220` なので、行を返して Postgres が数えている
- DuckDB 側の最適化は集計ではなく列の省略。`Projections: 42` と空の `READ_PARQUET` Projection、`SELECT NULL` は列デコードなし（メタデータ寄りの行カウント）
- `Buffers: shared hit=12` は **Postgres 共有バッファ**（カタログ / FDW）。Parquet 本体でも DuckDB ファイルキャッシュでもない。ポイントも COUNT も hit 数は同じなので、COUNT が速い理由は共有バッファではない
- COUNT がポイントより速い（約 7ms vs 14ms）のは、フィルタも JSONB も読まず、ダミー列だけを返すため。`COUNT(device_id)` にすると `device_id` 列を読むので、`COUNT(*)` より遅くなる想定（`SELECT *` ほどではない）
- `Data Files Scanned: 3` は現行スナップショットで読んだ Parquet 数。S2c で 1 ファイルにしたあと flush しているので、3 は追加書き込み後のファイル数

Iceberg だけで集計まで DuckDB に出す比較:

```sql
EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT count(*) FROM iceberg_logs;
```

出力例（Heap を外した `count(*)`。集計は DuckDB）:

```
Custom Scan (Query Pushdown)  (actual time=8.553..8.558 rows=1.00)
  Output: pushdown_query.count
  Engine: DuckDB
  Data Files Scanned: 3
  Vectorized SQL:  SELECT "count"(*) AS "count"
    FROM public.iceberg_logs ...
  -> UNGROUPED_AGGREGATE
        Aggregates: count_star()
        -> PROJECTION  42
             -> READ_PARQUET  Projections: (空)
Execution Time: 13.674 ms
```

View 経由との差:

- トップが `Custom Scan (Query Pushdown)` で、`Not Vectorized Constructs` が無い。Heap が無いのでクエリ全体を DuckDB に出せる
- 集計が DuckDB で終わっている印は `Vectorized SQL` の `"count"(*)` と `UNGROUPED_AGGREGATE` / `count_star()`、および `actual rows=1`（220 行を Postgres に返していない）
- `READ_PARQUET` の Projection が空なのは View 経由の `count(*)` と同じ（列は読まない）。違うのはその上で DuckDB が件数に畳むこと
- この例の Execution Time は約 14ms で、View 経由 COUNT（約 7ms）より短いとは限らない。220 行では Query Pushdown の固定費の方が支配的で、ダミー 220 行を Postgres に渡すコストは小さい。`pgduck_server` とファイルキャッシュは両経路で共通。`Buffers` の有無は共有バッファの計装差であり、別キャッシュやプロセス再起動の印ではない。行数が十万〜百万になると、View 経由は Iceberg からその行数（`count(*)` ならダミー列）が Postgres に戻り、実質使えない

用途を分ける。行の `UNION ALL` View を集計に使うと Heap が混ざるため、クエリ全体は DuckDB に出せない。`WITH` で行をまとめてもインラインなら同じ、`MATERIALIZED` なら悪化する。集計は側ごとに畳んでから足す。

```sql
EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT sum(n) FROM (
    SELECT count(*) AS n FROM buffer_logs
    UNION ALL
    SELECT count(*) AS n FROM iceberg_logs
) s;
```

出力例（Heap は Postgres が数え、Iceberg は DuckDB が `count(*)` まで畳む）:

```
Aggregate  (actual time=6.028..6.031 rows=1.00)
  Output: sum((count(*)))
  -> Append  (actual time=0.024..6.013 rows=2.00)
       -> Aggregate
            -> Seq Scan on public.buffer_logs  (rows=0.00)
       -> Foreign Scan  (actual time=5.966..5.983 rows=1.00)
            Output: (count(*))
            Relations: Aggregate on (public.iceberg_logs)
            Engine: DuckDB
            Data Files Scanned: 3
            Vectorized SQL:  SELECT "count"(*) AS "count"
              FROM public.iceberg_logs ...
            -> UNGROUPED_AGGREGATE
                  Aggregates: count_star()
                  -> PROJECTION  42
                       -> READ_PARQUET  Projections: (空)
Execution Time: 8.252 ms
Not Vectorized Constructs:
  1: Table  public.buffer_logs
```

- `Append` の `rows=2` は「件数 1 行 + 件数 1 行」。View 経由の 220 行ではない
- Iceberg 枝は `Relations: Aggregate on (public.iceberg_logs)` と `actual rows=1`。DuckDB が `count_star()` したあと 1 行だけ戻す
- トップの `Aggregate` は 2 つの件数を `sum` するだけ。Heap があるので `Not Vectorized Constructs` は残るが、Iceberg の行は来ない
- `all_logs` はフィルタ付きの行参照用。集計は上の SQL（または側ごとのサブクエリを足す形）。`GROUP BY` も側で集計してから足す

**確認観点**

- ユーザーが配置先を意識せず参照できる
- 移送境界で View 結果が二重計上されない
- Heap と Iceberg の両方に条件が届くか、Iceberg 側が全スキャンになっていないか（ポイントクエリで `Filters: device_id=1` があれば足りる）
- View 経由の `count(*)` は集計が Postgres で、DuckDB は列なしスキャンになること
- Iceberg だけの `count(*)` は `Custom Scan (Query Pushdown)` + `UNGROUPED_AGGREGATE` で `rows=1` になること
- 側を分けた `UNION ALL` of `count(*)` では、Iceberg 枝が `Foreign Scan` / `rows=1` / `count_star()` になること

**合格条件**

- flush 前後で `all_logs` の論理件数（投入総数）が一致する
- `EXPLAIN` の結果を記録できる

---

### S4. pg_cron による定期移送

S5 の直後に実施する。S5 直後はバッファ 0。関数は S3 で読み込み済み。

**手順**

1. cron ジョブを 1 分間隔で登録する（再実行時は同名ジョブを消してから）

```sql
SELECT cron.unschedule('flush_logs_job');
```

ジョブが無いときのエラーは無視してよい。

```sql
SELECT cron.schedule(
    'flush_logs_job',
    '* * * * *',
    $$SELECT flush_buffer_to_iceberg(10000, 3);$$
);

SELECT jobid, jobname, schedule, command
FROM cron.job
WHERE jobname = 'flush_logs_job';
```

2. バッファへデータを投入する（人手の flush はしない）

```sql
INSERT INTO buffer_logs (device_id, payload)
SELECT
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )
FROM generate_series(1, 50) AS g;

SELECT count(*) FROM buffer_logs;
```

3. 1〜2 分待ち、実行履歴を確認する。残件があれば同じ INSERT をもう一度入れて、次の 1 分も見る

```sql
SELECT jobid, runid, status, return_message, start_time, end_time
FROM cron.job_run_details
WHERE command LIKE '%flush_buffer_to_iceberg%'
ORDER BY start_time DESC
LIMIT 10;
```

出力例（50 件投入後に 1 分間隔で 2 回発火）:

```
 jobid | runid |  status   | return_message |          start_time           |           end_time
-------+-------+-----------+----------------+-------------------------------+-------------------------------
     1 |     2 | succeeded | 1 row          | 2026-11-03 03:04:00.015879+00 | 2026-11-03 03:04:00.024375+00
     1 |     1 | succeeded | 1 row          | 2026-11-03 03:03:00.019828+00 | 2026-11-03 03:03:00.893302+00
```

読み方:

- バッファが空でもジョブは 1 分ごとに呼び続ける。行が無い判定で止まる仕組みはない。空なら `FOR UPDATE SKIP LOCKED` が 0 件、戻り値 `0`、GCS 書き込みなしで成功する
- `return_message` の `1 row` は移送件数ではない。`SELECT flush_buffer_to_iceberg(...)` が整数を 1 行返す、という pg_cron の表示である。移した件数は関数の戻り値か、前後の `count(*)` で見る
- runid 1 は約 0.87s（バッファに行があり Iceberg へ移した）、runid 2 は約 8ms（空振り）
- S6 の前に `SELECT cron.unschedule('flush_logs_job');` で止める。残っていると第 3 の flush になる

4. バッファが減り、Iceberg が増えていることを確認する

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n;
```

**確認観点**

- ジョブが予定どおり発火する
- マイクロバッチとしてまとまって書かれている（毎 INSERT ごとではない）

**合格条件**

- 人手の flush なしで、バッファ → Iceberg の移送が繰り返される

---

### S6. 同時実行（SKIP LOCKED）

S4 の cron が残っていると第 3 の flush になる。先に止める。

```sql
SELECT cron.unschedule('flush_logs_job');
```

**手順**

1. 投入総数を記録し、バッファに 20,000 件を入れる

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n;

INSERT INTO buffer_logs (device_id, payload)
SELECT
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )
FROM generate_series(1, 20000) AS g;

SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n;
```

`buffer_n` が 20000 増えた値を総数の基準にする（Iceberg 既存分 + バッファ）。

2. 別セッションからほぼ同時に flush する（各 5000 件）。セッション B は別ターミナル

```bash
docker compose exec pg_lake-postgres psql -U postgres
```

両セッションでほぼ同時に:

```sql
SELECT flush_buffer_to_iceberg(5000, 3);
```

3. 完了後、バッファ残 + Iceberg = 投入総数であることを確認する

```sql
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM buffer_logs)
        + (SELECT count(*) FROM iceberg_logs) AS total_n;
```

1 回の flush は最大 5000 件なので、2 回で 10000 件移る。バッファに残りが出てよい。`total_n` が手順 1 の合計と一致すること。

4. Iceberg 側に同一 `id` の重複がないことを確認する（バッファとまたいだ UNIQUE 制約があるわけではない。範囲は [data-model.md](data-model.md) §2.3）

```sql
SELECT id, count(*)
FROM iceberg_logs
GROUP BY id
HAVING count(*) > 1;
```

0 行であること。

**確認観点**

- デッドロックや永久待ちにならない
- 二重転送が起きない

**合格条件**

- 総件数が保存され、重複移送がない

---

### S7. GCS 障害時のロールバック／リトライ

**目的**

pgduck-server から GCS へ出られないときに、`flush_buffer_to_iceberg` がリトライのあと EXCEPTION で止まり、バッファが残ること。復旧後に同じ行を移送できること。

既存の `iceberg_logs` の書き込み先は CREATE 時の `metadata_location` に固定される。`ALTER DATABASE ... SET pg_lake_iceberg.default_location_prefix` を無効バケットにしても、既存表への INSERT は本物の `gs://` へ書き、失敗しない。障害は GUC ではなく **Docker ネットワーク** で入れる。終わったら必ず手順 5 で戻す。

**手順**

ホスト側（`poc/pg-lake`）。ネットワーク名は `docker network ls` で確認する（この Compose なら `pg-lake_default`）。

1. pgduck-server を Compose ネットワークから外す。Postgres ↔ pgduck-server の Unix ソケットは残る。切れるのは pgduck-server ↔ GCS（DNS / HTTPS）である

```bash
docker network ls
docker network inspect pg-lake_default --format '{{range $id, $c := .Containers}}{{$c.Name}} {{end}}'
```

出力例（切断前。両方いる）:

```
pg_lake pgduck-server
```

```bash
docker network disconnect pg-lake_default pgduck-server
docker network inspect pg-lake_default --format '{{range $id, $c := .Containers}}{{$c.Name}} {{end}}'
```

出力例（切断後。`pgduck-server` が無い）:

```
pg_lake
```

2. バッファに 10 件入れて件数を取る。Heap なので、ネットワーク切断中でも INSERT は成功する

```sql
INSERT INTO buffer_logs (device_id, payload)
SELECT
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )
FROM generate_series(1, 10) AS g;

SELECT count(*) AS buffer_before FROM buffer_logs;
```

出力例:

```
INSERT 0 10
 buffer_before
---------------
            10
```

`SELECT count(*) FROM iceberg_logs` が通っても障害の判定には使わない。件数は内部カタログと pgduck-server のローカルキャッシュから出ることがあり、新しい GCS List / PUT を必要としない。

3. flush する。失敗するまで最大 3 回、バックオフで数秒かかる

```sql
SELECT flush_buffer_to_iceberg(10000, 3);
```

出力例（`SQLSTATE 58030`。ホスト名が解けず `storage.googleapis.com` への List が落ちる。プレフィックスの UUID は実行ごとに変わる）:

```
WARNING:  flush_buffer_to_iceberg failed (attempt 1/3): 58030 - IO Error: Could not resolve hostname error for HTTP GET to 'https://storage.googleapis.com/poc-pglake-pgducklake/?encoding-type=url&list-type=2&prefix=pg-lake%2Fpostgres%2Fpublic%2Ficeberg_logs%2F17582%2Fdata%2F...'
WARNING:  flush_buffer_to_iceberg failed (attempt 2/3): 58030 - IO Error: Could not resolve hostname error for HTTP GET to 'https://storage.googleapis.com/poc-pglake-pgducklake/?encoding-type=url&list-type=2&prefix=pg-lake%2Fpostgres%2Fpublic%2Ficeberg_logs%2F17582%2Fdata%2F...'
WARNING:  flush_buffer_to_iceberg failed (attempt 3/3): 58030 - IO Error: Could not resolve hostname error for HTTP GET to 'https://storage.googleapis.com/poc-pglake-pgducklake/?encoding-type=url&list-type=2&prefix=pg-lake%2Fpostgres%2Fpublic%2Ficeberg_logs%2F17582%2Fdata%2F...'
ERROR:  flush_buffer_to_iceberg exceeded retry limit; rolled back. detail: IO Error: Could not resolve hostname error for HTTP GET to 'https://storage.googleapis.com/poc-pglake-pgducklake/?encoding-type=url&list-type=2&prefix=pg-lake%2Fpostgres%2Fpublic%2Ficeberg_logs%2F17582%2Fdata%2F...'
CONTEXT:  PL/pgSQL function flush_buffer_to_iceberg(integer,integer) line 46 at RAISE
```

結果表の `0` は出ない。失敗は整数の戻り値ではなく ERROR である。

4. バッファが減っていないこと

```sql
SELECT count(*) AS buffer_after FROM buffer_logs;
```

出力例（手順 2 と同じ 10。ロールバック済み）:

```
 buffer_after
--------------
           10
```

5. ネットワークを戻してから flush する

```bash
docker network connect pg-lake_default pgduck-server
docker network inspect pg-lake_default --format '{{range $id, $c := .Containers}}{{$c.Name}} {{end}}'
```

出力例（再接続後）:

```
pg_lake pgduck-server
```

```sql
SELECT flush_buffer_to_iceberg(10000, 3);

SELECT count(*) FROM buffer_logs;
SELECT count(*) FROM iceberg_logs;
```

出力例:

```
 flush_buffer_to_iceberg
-------------------------
                      10

 count
-------
     0
```

戻り値が手順 2 の 10、バッファが 0 であること。Iceberg 側は障害前の件数 + 10。

**確認観点**

- 失敗時にデータロストしない
- リトライ上限到達時は EXCEPTION で止まり、バッファが残る
- 戻り値 `0`（空バッファの成功）と ERROR を混同しない

HMAC 経由でオブジェクトストアに出ている場合、3.5.5 以降は S3 `ExpiredToken` を認証エラーとして扱う。観測できたらメモに書いてよい（本シナリオの合格条件ではない）。

**合格条件**

- 障害中はバッファ保持、復旧後に全件移送できる

---

## 4. 記録テンプレート

各シナリオ実施時に次を残す。

| 項目 | 記入例 |
| --- | --- |
| 実施日 | 2026-11-01 |
| シナリオ ID | S2 / S2b |
| pg_lake / イメージ版 | `extversion`（推奨 3.5.9 以降）とイメージ。`task build:local` なら commit |
| GCS パス | `gs://poc-pglake-pgducklake/pg-lake/` |
| 結果 | PASS / FAIL |
| avg_ms (buffer) | 0.171（min 0.061 / max 1.992） |
| avg_ms (iceberg) | 355.995（min 155.319 / max 894.700） |
| 比 (iceberg / buffer) | 約 2080 |
| ファイル数 (S2c 前 / 後) | 100 / 1（bytes 89009 → 7135、rows は 100） |
| 観測メモ | 件数、min/max、EXPLAIN 要約、VACUUM 結果、エラー全文 |
| ログ／スクリーンショット | パス |

---

## 5. 成功の定義（PoC 全体）

次をすべて満たしたら本 PoC の主シナリオは成功とする。

1. Docker 上の pg_lake から GCS の Iceberg テーブルを作成・参照できる
2. アプリ相当の書き込みは `buffer_logs` のみを向き先にできる
3. 同一条件の 100 件 INSERT でバッファと Iceberg 直書きの平均レイテンシを比較できる
4. `pg_cron` + `flush_buffer_to_iceberg` で定期移送できる
5. 移送前後で論理データ件数に欠落・重複がない
6. `all_logs` View で配置先を意識せず参照でき、実行計画を記録できる
7. S2b 後の `VACUUM (ICEBERG)` で論理件数を変えずにファイル数を減らせる（またはファイルあたり行数が増える）

---

## 6. 成果物の配置状況

| 成果物 | 状態 |
| --- | --- |
| シナリオ（本書） | 配置済み。上から順に実施 |
| データモデル [data-model.md](data-model.md) | 配置済み（解説。ここでは実行しない） |
| `docker-compose.yml` / scripts（LocalStack なし・GCS） | 配置済み（§2.5 / S0） |
| 移送関数 [`sql/flush_buffer_to_iceberg.sql`](../sql/flush_buffer_to_iceberg.sql) | 配置済み（S3 で `\i`） |
| 測定関数 [`sql/measure_single_inserts.sql`](../sql/measure_single_inserts.sql) | 配置済み（S2 / S2b で `\i`） |
| テーブル / View / cron | 各シナリオのコードブロック（S1 / S5 / S4） |
| 実施結果レポート | 未作成 |

---

## 参考

- [Snowflake-Labs/pg_lake](https://github.com/Snowflake-Labs/pg_lake)
- [pg_lake Docker README](https://github.com/Snowflake-Labs/pg_lake/blob/main/docker/README.md)
- [streaming replication と standby からの Iceberg 読み](streaming-replication.md)
- [pg-lake-repl Compose](../pg-lake-repl/README.md)
- [pg-lake-backup Compose](../pg-lake-backup/README.md)
