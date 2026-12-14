# pg_ducklake 検証シナリオ

本書は `poc/pg-ducklake` で実施する検証の**手順書**である。上から順に実行する。  
オブジェクトの定義・inlining / flush / compaction の意味は [data-model.md](data-model.md)。  
体裁は [`poc/pg-lake/docs/scenarios.md`](../../pg-lake/docs/scenarios.md) に合わせる。compose / 評価 SQL は本ディレクトリに配置済み。

pg_lake PoC では Heap バッファ + `pg_cron` flush で極小ファイルを避けた。  
pg_ducklake では **inlining がその役割を内蔵する**ため、別テーブルのバッファと移送関数は置かない。代わりに `data_inlining_row_limit` で inlining とオブジェクトストレージ直書きを切り替えて比較する。

---

## 1. 検証の目的

| ID | 目的 |
| --- | --- |
| G1 | Docker 上の pg_ducklake から GCS 上の DuckLake（Parquet）へ読み書きできること |
| G2 | inlining 有効時の 1 件ずつ INSERT 平均レイテンシを測れること |
| G3 | inlining 無効時（Parquet 直書き）の平均レイテンシを測り、G2 と比較できること |
| G4 | inlining 行が SELECT ですぐ見え、flush 後に GCS 上の Parquet へ出ること |
| G5 | 設定切替の前後で、同一テーブル定義に対する書き込み経路が変わること |
| G6 | Parquet 直書き後の極小ファイルを `merge_adjacent_files` で compaction できること |

非目的（本 PoC では扱わない）:

- Heap バッファテーブル / 移送関数 / `pg_cron`（pg_lake PoC 側の主題）
- Iceberg / S3 Tables / 外部 REST Catalog との同期
- 本番向け性能チューニングやコンパクション運用の最適化

---

## 2. 前提構成

### 2.1 コンポーネント

```mermaid
flowchart TB
  App["アプリ / psql"]

  subgraph Docker["Docker Compose"]
    PG["PostgreSQL + pg_ducklake"]
    Logs["ducklake_logs USING ducklake"]
    Inline["inlined rows カタログ内"]
    PG --- Logs
    Logs --- Inline
  end

  GCS["GCS gs://bucket/pg-ducklake/"]

  App -->|"1件ずつ INSERT"| Logs
  Inline -->|"flush または limit 超過"| GCS
  Logs -->|"inlining 無効時は直接"| GCS
```

### 2.2 技術前提

| 項目 | 内容 |
| --- | --- |
| 実行環境 | Docker Compose（推奨イメージ `pgducklake/pgducklake:18-main`）。単一コンテナ |
| オブジェクトストレージ | GCS。**pg_lake とはプレフィックスを分ける**（例: `gs://<bucket>/pg-ducklake/`） |
| データ実体 | DuckLake の Parquet（inlining 中はカタログ内にあり、flush 後に GCS） |
| 認証 | GCS HMAC（S3 互換）。`ducklake.create_s3_secret` + `endpoint => 'storage.googleapis.com'` |
| 配置先 | `ducklake.default_table_path = 'gs://<bucket>/pg-ducklake/'` |
| テーブル | `CREATE TABLE ... USING ducklake`（バッファ Heap は置かない） |
| inlining | `CALL ducklake.set_option('data_inlining_row_limit', ...)`。デフォルト `10`。`0` で無効 |

pg-lake の 5432 と同時起動しうるため、ホスト公開ポートは **5433**（`docker-compose.yml`）。自動 flush / merge を避けるため compose は `ducklake.maintenance_enabled=off` にする。手動の S3 / S2c で明示実行する。

### 2.3 カタログ方針

DuckLake は **メタデータを PostgreSQL カタログに置き、データファイルをオブジェクトストレージの Parquet に置く**。  
本 PoC の成功条件は「Postgres 経由で最新行が見えること」と「直書き時 / flush 後に GCS 上に Parquet があること」。

ideas ドキュメントの Iceberg 直書きアンチパターン（1 INSERT = 極小 Parquet）に対し、inlining はその回避策である。無効化すると同じ問題が再現する想定で G3 を測る。

### 2.4 必要な準備（実施前チェック）

1. Docker が使えること
2. GCS バケットと **HMAC キー**（書き込み可）があること。pg_lake の ADC JSON とは別に用意してよい
3. プレフィックスが pg_lake と重ならないこと（`.../pg-ducklake/`）
4. 公式イメージ **`pgducklake/pgducklake:18-main`** を pull できること。GitHub に `v1.0.3` はあるが、Hub の `18-v1.0.3` は無い（2026-11-09 確認、`not found`）。版付きの最新は `18-v1.0.2`。測定は 1.0.3 未満（`18-v1.0.2`）では行わない。`18-main` は動くタグなので実施日と digest を記録する

### 2.5 配置ファイル

起動コマンドは S0。ここは配置済みファイルの一覧である。

| パス | 役割 |
| --- | --- |
| [`docker-compose.yml`](../docker-compose.yml) | Postgres + pg_ducklake（LocalStack なし、ポート 5433、`maintenance_enabled=off`） |
| [`.env.example`](../.env.example) | `GCS_LOCATION_PREFIX=gs://.../pg-ducklake/`、HMAC |
| [`docker/scripts/init-extension.sql`](../docker/scripts/init-extension.sql) | `CREATE EXTENSION IF NOT EXISTS pg_ducklake` |
| [`docker/scripts/init-gcs.sh`](../docker/scripts/init-gcs.sh) | HMAC secret と `default_table_path` の初期化 |
| [`sql/s1_create_ducklake_logs.sql`](../sql/s1_create_ducklake_logs.sql) | `ducklake_logs` DDL（S1 で `\i`） |
| [`sql/insert_ducklake_log.sql`](../sql/insert_ducklake_log.sql) | Postgres で nextval してから 1 行 INSERT（S1 で `\i`。S2 / S5 もこれを使う） |
| [`sql/measure_single_inserts.sql`](../sql/measure_single_inserts.sql) | 100 件 1 件ずつ INSERT の平均レイテンシ（S2 / S2b で `\i`） |
| [`sql/flush_inlined_data.sql`](../sql/flush_inlined_data.sql) | S3 の flush |
| [`sql/merge_adjacent_files.sql`](../sql/merge_adjacent_files.sql) | S2c の compaction |
| [`sql/list_data_files.sql`](../sql/list_data_files.sql) | 現行 snapshot の論理ファイル一覧（S2c / S3） |

### 2.6 ウォッチ（DuckLake 1.1）

`18-main` の `pg_ducklake.control` は **1.1.0**（2026-11-09 確認）。upstream DuckLake 1.1（2026-10-21）の API はシナリオに足さない。既存の `merge_adjacent_files` で検証する。S2 の数字は版で変わるので記録する。見直す項目:

- inlined commit の高速化（S2 の数字）
- `merge_adjacent_files` の `newer_than` / `older_than`（S2c の時間窓。今は使わない）

---

## 3. 実施

上から順に実行する。各シナリオは「手順 → 確認観点 → 合格条件」。オブジェクト定義は [data-model.md](data-model.md)。

| 順 | ID | 名称 | 目的 |
| --- | --- | --- | --- |
| 1 | S0 | 環境起動と接続確認 | G1 |
| 2 | S1 | DuckLake テーブル作成と疎通 | G1, G4 |
| 3 | S2 | inlining 有効・100 件 INSERT + 平均レイテンシ | G2, G4 |
| 4 | S3 | inline 行の flush と GCS 上 Parquet 確認 | G4, G5 |
| 5 | S2b | inlining 無効・100 件 INSERT + 平均レイテンシ | G3, G5 |
| 6 | S2c | Parquet compaction（merge_adjacent_files） | G6 |
| 7 | S4 | SELECT の実行計画 | G1 |
| 8 | S5 | GCS 障害時のロールバック | G1 |

S3 を S2b より前にする。S2b を先にすると直書き Parquet と flush 分が切り分けにくい。S2c は S2b の直後で、S3 の flush と混ぜない。ID は実施記録と揃えるため振り直さない。

### S0. 環境起動と接続確認

**手順**

1. `.env.example` を `.env` にコピーし、`GCS_LOCATION_PREFIX` と HMAC を入れる。イメージは `18-main`（compose 既定）
2. compose で起動する（init が拡張・HMAC・`default_table_path` を入れる）

```bash
cd poc/pg-ducklake
cp .env.example .env
# .env の GCS_LOCATION_PREFIX / GCS_KEY_ID / GCS_SECRET を実値に変更
docker compose up -d
docker compose ps
docker compose exec -T pg-ducklake psql -U postgres -c "SHOW ducklake.default_table_path;"
```

3. `docker compose exec pg-ducklake psql -U postgres` で Postgres に接続する
4. 拡張が入っていることと版を確認する（測定は 1.0.3 未満禁止）。`18-main` は `1.1.0`

```sql
CREATE EXTENSION IF NOT EXISTS pg_ducklake;
SELECT extname, extversion FROM pg_extension WHERE extname = 'pg_ducklake';
```

```
\dx
```

出力例（`auto_explain` は無い）:

```
                                     List of installed extensions
    Name     | Version | Default version |   Schema   |                  Description
-------------+---------+-----------------+------------+------------------------------------------------
 pg_ducklake | 1.1.0   | 1.1.0           | public     | DuckLake lakehouse extension built on libpgddb
 plpgsql     | 1.0     | 1.0             | pg_catalog | PL/pgSQL procedural language
```

5. パスと secret を確認する（compose 初回 init 済みなら再実行は不要）。v1.0.3 以降は `create_s3_secret` の再実行が同 type+scope を置換する

```sql
SHOW ducklake.default_table_path;
```

出力例:

```
       ducklake.default_table_path
-----------------------------------------
 gs://poc-pglake-pgducklake/pg-ducklake/
```

`gs://.../pg-ducklake/`（または記録した `s3://...`）でなければ `.env` を直してコンテナを作り直す。HMAC の引数名・`TYPE gcs` の要否はイメージ版で差があり得る。失敗したら `.env` の `GCS_SECRET_TYPE=s3` やプレフィックス `s3://...` に合わせ、S0 の記録に残す。

6. デフォルトの inlining を確認する

```sql
-- 版により一覧方法は異なる。少なくとも set_option が呼べること
CALL ducklake.set_option('data_inlining_row_limit', 10);
```

出力例: `CALL` だけでよい。

7. 測定用に `auto_explain` がロードされていないこと（または無効）を確認する。コマンドは `SHOW auto_explain.log_min_duration;`（カンマではない）。公式イメージ `18-main` は `shared_preload_libraries` に `auto_explain` を入れないので、次の ERROR が正常である。GUC が無いのは未ロードの印。有効だと INSERT が二重実行され平均が壊れる（v1.0.3 #275）

```sql
SHOW auto_explain.log_min_duration;
```

出力例（未ロード。これが合格）:

```
ERROR:  unrecognized configuration parameter "auto_explain.log_min_duration"
```

`\dx` に `auto_explain` が無いことでも足りる。もし GUC が見えるなら値が `off` または `-1` であること。正のミリ秒なら測定しない。

**確認観点**

- コンテナが起動している
- `\dx` に `pg_ducklake` があり、`extversion` が 1.0.3 以降である（`18-main` は `1.1.0`）
- `default_table_path` が `gs://.../pg-ducklake/` である（`.../pg-lake/` ではない）
- `auto_explain` は未ロード（上記 ERROR）または無効

**合格条件**

- 接続・拡張・パス・`set_option` が完了する
- `auto_explain` の `unrecognized configuration parameter` は失敗ではない（未ロードで合格）

---

### S1. DuckLake テーブル作成と疎通

100 件測定は S2 / S2b。ここでは作成と数件の INSERT のみ。  
定義は [data-model.md](data-model.md)。  
`id` の意味と、UNIQUE が効かない範囲（`PRIMARY KEY` を書いても DuckLake は強制しない）は [data-model.md](data-model.md) §1。  
DuckLake 仕様（制約は `NOT NULL` のみ。PK / UNIQUE は持たず、強制付きは今後も入りにくい）は同 §1.4。

**手順**

1. inlining を有効にする（デフォルト相当でよい）

```sql
CALL ducklake.set_option('data_inlining_row_limit', 10);
```

2. `ducklake_logs` を作成し、INSERT 用関数を読み込む（psql の `\i`。次の `SELECT` と同じ貼り付けにしない）

```
\i /sql/s1_create_ducklake_logs.sql
\i /sql/insert_ducklake_log.sql
```

UNIQUE は強制されない（[data-model.md](data-model.md) §1.3。仕様は §1.4）。  
DuckDB に無い型を渡すと Catalog Error になる。`payload` は `JSON`（`jsonb` ではない）。`id` は `BIGINT`（`BIGSERIAL` ではない）。以前の失敗で残っていたら次を実行してから `\i` し直す。

```sql
DROP TABLE IF EXISTS ducklake_logs;
DROP SEQUENCE IF EXISTS ducklake_logs_id_seq;
```

3. 数件 INSERT する（測定ループは使わない）。`nextval` と `jsonb_build_object` を `INSERT INTO ducklake_logs ... SELECT` に直接書かない。DuckDB が計画すると `nextval('seq'::regclass)` で落ちる。S5 も同じ関数を使う

```sql
SELECT insert_ducklake_log(
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )::json
)
FROM generate_series(1, 3) AS g;
```

4. 件数を確認する

```sql
SELECT count(*) FROM ducklake_logs;
```

5. `gcloud storage ls gs://<bucket>/pg-ducklake/` を見る  
   件数が inlining 閾値未満なら **Parquet がまだ無い（または増えていない）** ことがある。それは失敗ではなく G4 の材料にする

**確認観点**

- INSERT / SELECT が成功する
- パスが pg_lake 用プレフィックスと混ざっていない

**合格条件**

- テーブルが作成でき、投入件数が SELECT で見える

---

### S2. inlining 有効・100 件 INSERT + 平均レイテンシ

**目的**

カタログ内 inlining で 1 件ずつ書き、INSERT 平均レイテンシを測る（S2b と比較する）。

**手順**

1. 測定前にテーブルを空にする（シーケンスはリセットしない）。`auto_explain` が未ロードまたは無効であることを再確認する（S0。`SHOW auto_explain.log_min_duration` の unrecognized でよい）

```sql
DELETE FROM ducklake_logs;
CALL ducklake.set_option('data_inlining_row_limit', 1000);
```

2. INSERT 用関数と測定関数を読み込む（psql の `\i`。次の `SELECT` と同じ貼り付けにしない。実装は [data-model.md](data-model.md) §5）

```
\i /sql/insert_ducklake_log.sql
\i /sql/measure_single_inserts.sql
```

3. 100 件 INSERT して平均を測る（1 件ずつ。各 INSERT のあと `pg_sleep(1)`、最後の行は待たない。平均と `total_insert_ms` から sleep は除外する）

```sql
SELECT * FROM measure_single_inserts();
```

psql が戻るまで約 100 秒かかるのは異常ではない。INSERT の合計は `total_insert_ms`（この例では 0.45s）で、残りは行間 99 回の `pg_sleep(1)` である。GCS flush 待ちではない。間隔を 0 にする `measure_single_inserts(100, 0)` は本シナリオの測定条件ではない。

出力例（`18-main`、`data_inlining_row_limit=1000`。環境で数十%は動く）:

```
NOTICE:  target=ducklake, n=100, avg_ms=4.538, min_ms=1.638, max_ms=14.287, total_insert_ms=453.830 (sleep excluded)
  target  |  n  | avg_ms | min_ms | max_ms | total_insert_ms
----------+-----+--------+--------+--------+-----------------
 ducklake | 100 |  4.538 |  1.638 | 14.287 |         453.830
```

4. NOTICE / 結果行の `avg_ms` `min_ms` `max_ms` を記録する（sleep 除外）
5. `SELECT count(*) FROM ducklake_logs;` が 100 であること
6. GCS を再確認する。limit 1000 なら **100 件時点では新規 Parquet が増えない**想定

**確認観点**

- 行はすぐ SELECT できる（flush 待ちではない）
- 極小 Parquet が 100 個作られていない
- `auto_explain` が未ロードまたは無効である（有効だと INSERT が二重になり平均が壊れる）

**合格条件**

- `n=100` の平均レイテンシが記録できる
- 論理件数が 100 である

---

### S3. inline 行の flush と GCS 上 Parquet 確認

S2 の直後に実施する。S2 直後は inlining 有効・100 件がカタログ内。

**手順**

1. flush 前に論理ファイル数を記録する（正は `list_files`。GCS 一覧は `delete_older_than` 前の残ファイルを含みうるので補助。[data-model.md](data-model.md)）

```
\i /sql/list_data_files.sql
```

2. 手動 flush する（compaction ではない。このファイルは前後の `count(*)` と flush を含む）

```
\i /sql/flush_inlined_data.sql
```

出力例（論理件数は 100 のまま。`rows_flushed` は inline 残分。S1 の 3 件が残っていると 103）:

```
 row_count_before
------------------
              100

 schema_name |  table_name   | rows_flushed
-------------+---------------+--------------
 public      | ducklake_logs |          103

 row_count_after
-----------------
             100
```

3. `SELECT count(*) FROM ducklake_logs;` が 100 のままであること
4. 再度ファイル一覧を取り、Parquet が増えた（または新規ファイルがある）こと。100 ファイルにはならない（inlining 後の flush は少数の Parquet）。`SELECT * FROM ducklake.list_files(...)` はページャに入るので使わない。[`list_data_files.sql`](../sql/list_data_files.sql) を `\i` する

```
\i /sql/list_data_files.sql
```

5. 必要なら `data_inlining_row_limit` を 10 に戻し、以降の INSERT が再び inline されることを確認する（G5）

```sql
CALL ducklake.set_option('data_inlining_row_limit', 10);
```

**確認観点**

- flush は可視件数を変えず、置き場所だけがカタログ → GCS に移る
- compose 既定は `maintenance_enabled=off`。ワーカーをオンにしていると自動 flush され、手動 flush の前後差分が小さいことがある。そのときは記録する

**合格条件**

- flush 前後で SELECT 件数が一致する
- flush 後に GCS 上のファイルが増える（または更新される）

---

### S2b. inlining 無効・100 件 INSERT + 平均レイテンシ

**目的**

同じ 100 件条件で Parquet 直書きし、S2 と比較する。ideas の「高頻度小書き込み」に相当する。

S3 の flush 済み行は消してから測る。`RESTART IDENTITY` はしない。空にせず再実行すると行は増える。シーケンスは巻き戻らない。

**手順**

1. テーブルを空にし、直書きにする

```sql
DELETE FROM ducklake_logs;
CALL ducklake.set_option('data_inlining_row_limit', 0);
```

2. S2 と同じ測定関数を実行する（`auto_explain` は無効のまま）

```sql
SELECT * FROM measure_single_inserts();
```

出力例（`18-main`、`data_inlining_row_limit=0`。環境で数十%は動く）:

```
NOTICE:  target=ducklake, n=100, avg_ms=161.470, min_ms=76.325, max_ms=395.775, total_insert_ms=16146.998 (sleep excluded)
  target  |  n  | avg_ms  | min_ms | max_ms  | total_insert_ms
----------+-----+---------+--------+---------+-----------------
 ducklake | 100 | 161.470 | 76.325 | 395.775 |       16146.998
```

S2 の inlining（`avg_ms=4.538`、`total_insert_ms=453.830`）より INSERT 自体が遅い。sleep は同じ 99 秒で平均に入らない。`total_insert_ms` は約 16s。

3. 現行スナップショットのファイル数を確認する（正。[data-model.md](data-model.md)）

```
\i /sql/list_data_files.sql
```

出力例（1 INSERT = 1 Parquet。S3 の flush 後の少数ファイルとは違う）:

```
 file_count
------------
        100
```

GCS 上に Parquet（またはデータファイル）が増えていること。`gcloud storage ls` は補助。

4. `avg_ms` を S2 と並べて記録する。直書きの方が遅くなる想定。この例では 161.470 / 4.538 ≒ 36 倍

**確認観点**

- 測定条件（100 件・1 件ずつ・1 秒 sleep・ランダム JSON）が S2 と同一
- inlining 無効が実際にファイル書き込みに効いている

**合格条件**

- `n=100` の平均レイテンシが記録できる
- S2 の `avg_ms` と比を残せる
- GCS 側にオブジェクトが増えている

---

### S2c. Parquet compaction（merge_adjacent_files）

**目的**

S2b の直書きで増えた極小 Parquet を、`merge_adjacent_files` で結合できることを確認する。S3 の `flush_inlined_data` とは別検証である。

**手順**

1. S2b 直後の `ducklake_logs`（論理件数 100、inlining 無効で書いたファイルがある状態）を使う
2. compaction 前のファイル数を記録する（手順は S2b の list。すでに取っていればそれを前にする）
3. 手動 compaction する

```
\i /sql/merge_adjacent_files.sql
```

出力例（S2b 直後の 100 ファイル。論理件数は 100 のまま。`files_processed=100` / `files_created=1`）:

```
 row_count_before
------------------
              100

 schema_name |  table_name   | files_processed | files_created
-------------+---------------+-----------------+---------------
 public      | ducklake_logs |             100 |             1

 row_count_after
-----------------
             100
```

4. 再度ファイル一覧を取り、ファイル数が減っていること（または 1 ファイルが大きくなっていること）を確認する

```
\i /sql/list_data_files.sql
```

出力例（現行スナップショットは 1 ファイル。GCS コンソールに S2b の約 100 ファイルが残っていても想定どおり）:

```
 file_count
------------
          1

                       file_name                       | size_bytes
-------------------------------------------------------+------------
 ducklake-01a1c121-1f9b-7538-b1d3-416d4cb5d323.parquet |       7712
```

5. `SELECT count(*) FROM ducklake_logs;` が 100 のままであること

**確認観点**

- compose 既定は `maintenance_enabled=off`。ワーカーをオンにしていると先に compact され差分が小さいことがある。その場合は記録し、必要なら S2b をやり直してすぐ merge する
- `merge_adjacent_files` は現行スナップショットを差し替えるだけで、置換された Parquet を GCS から即削除しない。物理削除は `expire_snapshots` / `cleanup_old_files`（`delete_older_than`）であり S2c では走らせない。GCS コンソールに 100 ファイルが残るのは想定どおり。正は `list_data_files` の `file_count=1`
- pg_lake S2c の合格判定も `lake_iceberg.files`（現行スナップショット 100→1）であり、GCS コンソールの物理削除ではない。pg_lake の data-model も GCS 一覧は `delete_older_than` 前の残を含みうると書いている
- 論理データは消えず、ファイル配置だけが変わる
- `flush_inlined_data` と混同しない（こちらはすでに Parquet になっているファイル同士の結合）

**合格条件**

- merge がエラーなく完了する
- 論理件数が変わらない
- ファイル数の減少、またはファイルサイズの増加を記録できる

---

### S4. SELECT の実行計画

S2c 直後は Parquet のみ。混在を見るなら `data_inlining_row_limit` を戻して数件入れる。実測サンプルは版で変わるのでここには置かない。

**手順**

1. inlining 行と Parquet 行が混在する状態、またはどちらか一方の状態を作る
2. 実行計画を取る

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM ducklake_logs WHERE device_id = 1;

EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM ducklake_logs;
```

**確認観点**

- DuckLake / DuckDB 側に処理が降りているか、Postgres のみか
- inlining 残と Parquet で計画がどう違うか（取れれば記録）

**合格条件**

- `EXPLAIN` 結果を記録できる

---

### S5. GCS 障害時のロールバック

inlining 有効時は GCS を使わず成功しうる。障害確認は **直書きモード** を主とする。`ALTER DATABASE` は再接続後に効く。プレースホルダのままにしない。終わったら必ず手順 4 で戻す。

**手順**

1. 直書きにし、今の配置先を記録してから届かないプレフィックスへ一時変更する

```sql
CALL ducklake.set_option('data_inlining_row_limit', 0);

SHOW ducklake.default_table_path;

ALTER DATABASE postgres
  SET ducklake.default_table_path TO 'gs://invalid-bucket-s5-do-not-use/pg-ducklake/';
```

```
\c postgres
```

```sql
SHOW ducklake.default_table_path;
```

2. 少数 INSERT する（失敗すること）

```sql
SELECT count(*) AS n_before FROM ducklake_logs;

SELECT insert_ducklake_log(
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )::json
)
FROM generate_series(1, 3) AS g;
```

3. 失敗後も件数が増えていないこと

```sql
SELECT count(*) AS n_after FROM ducklake_logs;
```

`n_after` が `n_before` と同じであること。

4. 配置先を手順 1 で記録した `gs://...`（または `s3://...`）に戻し、再接続してから INSERT する

```sql
ALTER DATABASE postgres
  SET ducklake.default_table_path TO 'gs://poc-pglake-pgducklake/pg-ducklake/';
```

```
\c postgres
```

```sql
SHOW ducklake.default_table_path;

SELECT insert_ducklake_log(
    g,
    jsonb_build_object(
        'u', gen_random_uuid()::text,
        'r', substr(md5(random()::text || g::text), 1, 8)
    )::json
)
FROM generate_series(1, 3) AS g;

SELECT count(*) FROM ducklake_logs;
```

件数が手順 2 の `n_before` + 3 であること。

**確認観点**

- 直書き失敗時に行が増えない
- 復旧後に書き込める

**合格条件**

- 障害中は件数維持、復旧後に書き込める

---

## 4. 記録テンプレート

各シナリオ実施時に次を残す。

| 項目 | 記入例 |
| --- | --- |
| 実施日 | 2026-09-11 |
| シナリオ ID | S2 / S2b |
| pg_ducklake / イメージ版 | `pgducklake/pgducklake:18-main`（日付と digest。`extversion` も） |
| DuckLake spec | カタログは 1.0 のまま検証。拡張は `extversion`（`18-main` は 1.1.0。§2.6） |
| GCS パス | `gs://.../pg-ducklake/` |
| data_inlining_row_limit | 1000 / 0 |
| 結果 | PASS / FAIL |
| avg_ms (inlining) | 4.538（min 1.638 / max 14.287。sleep 除外。psql は約 100s） |
| avg_ms (direct) | 161.470（min 76.325 / max 395.775。sleep 除外。`total_insert_ms=16146.998`） |
| 比 (direct / inlining) | 約 36（161.470 / 4.538。`file_count=100`） |
| GCS オブジェクト数の前後 | S2c merge 後もコンソールに旧 Parquet が残る（カタログは 1。物理削除は S2c 外） |
| ファイル数 (S2c 前 / 後) | 100 / 1（`files_processed=100`、`files_created=1`。`size_bytes=7712`。論理件数 100） |
| 観測メモ | min/max、EXPLAIN 要約、merge 結果、エラー全文 |

---

## 5. 成功の定義（PoC 全体）

次をすべて満たしたら本 PoC の主シナリオは成功とする。

1. Docker 上の pg_ducklake から `USING ducklake` テーブルを作成・参照できる
2. データパスが `gs://.../pg-ducklake/` であり pg_lake と混線しない
3. inlining 有効で 100 件 INSERT の平均レイテンシを記録できる
4. inlining 無効で同条件の平均レイテンシを記録し、GCS に Parquet が出る
5. `flush_inlined_data` 後も件数は変わらず、GCS 側にファイルが出る
6. S2b 後の `merge_adjacent_files` で論理件数を変えずにファイル数を減らせる（またはファイルが大きくなる）

---

## 6. 成果物の配置状況

| 成果物 | 状態 |
| --- | --- |
| シナリオ（本書） | 配置済み。上から順に実施 |
| データモデル [data-model.md](data-model.md) | 配置済み（解説。ここでは実行しない） |
| `docker-compose.yml` / scripts | 配置済み（§2.5 / S0） |
| 測定関数 [`sql/measure_single_inserts.sql`](../sql/measure_single_inserts.sql) | 配置済み（S2 / S2b で `\i`） |
| INSERT [`sql/insert_ducklake_log.sql`](../sql/insert_ducklake_log.sql) | 配置済み（S1 で `\i`。S2 / S5 が使う） |
| flush [`sql/flush_inlined_data.sql`](../sql/flush_inlined_data.sql) | 配置済み（S3 で `\i`） |
| compaction [`sql/merge_adjacent_files.sql`](../sql/merge_adjacent_files.sql) | 配置済み（S2c で `\i`） |
| ファイル一覧 [`sql/list_data_files.sql`](../sql/list_data_files.sql) | 配置済み（S3 / S2c で `\i`） |
| テーブル DDL [`sql/s1_create_ducklake_logs.sql`](../sql/s1_create_ducklake_logs.sql) | 配置済み（S1 で `\i`） |
| 実施結果レポート | 未作成 |

---

## 参考

- [relytcloud/pg_ducklake](https://github.com/relytcloud/pg_ducklake)
- [Data Inlining in pg_ducklake](https://pgducklake.select/blog/data-inlining-in-pgducklake/)
- [What's New in DuckLake 1.1](https://ducklake.select/2026/10/21/ducklake-11/)（ウォッチ。シナリオには 1.1 API を足さない）
- [Docker Hub: pgducklake/pgducklake tags](https://hub.docker.com/r/pgducklake/pgducklake/tags)（`18-v1.0.3` は未公開。検証は `18-main`）
- [pg_lake 検証シナリオ](../../pg-lake/docs/scenarios.md)
