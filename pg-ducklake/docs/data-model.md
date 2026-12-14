# pg_ducklake データモデル（検証用）

本書は [scenarios.md](scenarios.md) で使うオブジェクトの定義と、inlining・flush・測定・compaction の意味である。  
**ここにある SQL を上から適用しない。** 適用は scenarios.md の各シナリオ（S1 / S2 / S3 / S2b / S2c）で行う。S2 の前に inlining を切ると測定が直書きになり、S2b を S3 より先にすると flush 分と直書き分が切り分けにくい。

接続はコンテナの `psql`:

```bash
docker compose exec pg-ducklake psql -U postgres
```

pg_lake のログ列を踏襲する。バッファテーブルは作らない。`id` は Postgres シーケンス `ducklake_logs_id_seq` と `BIGINT` 列にする（pg_lake のような二表共有シーケンスは不要）。`BIGSERIAL` は使わない。

---

## 1. DuckLake テーブル

適用は S1（[`sql/s1_create_ducklake_logs.sql`](../sql/s1_create_ducklake_logs.sql) を `\i`）。init では作られない。

```sql
CREATE SEQUENCE ducklake_logs_id_seq;

CREATE TABLE ducklake_logs (
    id BIGINT NOT NULL,
    device_id INT NOT NULL,
    payload JSON NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
) USING ducklake;

ALTER SEQUENCE ducklake_logs_id_seq OWNED BY ducklake_logs.id;
```

### 1.0 型（DuckDB へパススルー）

`CREATE TABLE ... USING ducklake` と DuckLake 表への INSERT は DuckDB が計画する（`ducklake_create_table_trigger_cpp` / `PGDuckDB/CreatePlan`）。列型名と DEFAULT 式は **DuckDB カタログへほぼそのまま渡る**。DuckDB が知っている名前（`json`、`integer`、`timestamp with time zone`）は通り、知らない名前は Catalog Error になる。Postgres 型をレイク型へ写す専用の変換層は、今回見えた範囲ではない。何でも無変換というわけではなく、DuckDB が理解できる Postgres 方言だけが通る。

DuckLake 仕様にも Postgres の `JSONB` は無い。DuckDB の論理型は `json`（物理は VARCHAR）である。S1 で `payload JSONB` が落ちたのは DuckLake が JSONB を持たないからというより、型名 `jsonb` が DuckDB に届いたからである。

- `JSONB` → `Type with name jsonb does not exist`。列は **`JSON`**。`jsonb_build_object` は Postgres 側で評価し、代入時に `json` へキャストする
- `BIGSERIAL` → `nextval('..._id_seq'::regclass)` に展開され `regclass does not exist`。列 DEFAULT の `nextval('seq')` もカタログ上は `::regclass` になるので付けない
- DuckLake への `INSERT ... SELECT nextval(...)` も DuckDB が計画し、同じ `regclass` エラーになる。採番は Postgres の代入（[`insert_ducklake_log`](../sql/insert_ducklake_log.sql)）で済ませ、INSERT には `bigint` / `json` の値だけ渡す
- `PRIMARY KEY` は書かない（DuckLake は強制しない。§1.3）

pg_lake の `USING iceberg` はこれと違い、Postgres カタログ上の `JSONB` を拡張が Iceberg 型へ写す（[pg_lake data-model](../../pg-lake/docs/data-model.md) §2.0）。Iceberg 仕様にも `JSONB` は無い。差はフォーマットではなく、拡張が型を変換するか DuckDB へ渡すかである。

必要ならパスを明示する（通常は `ducklake.default_table_path` で足りる）:

```sql
CREATE TABLE ducklake_logs (
    id BIGINT NOT NULL,
    device_id INT NOT NULL,
    payload JSON NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
)
WITH (ducklake.table_path = 'gs://<bucket>/pg-ducklake/')
USING ducklake;
```

### 1.1 列の意味

pg_lake の `buffer_logs` / `iceberg_logs` と同じ列だが、表は一つである。突き合わせ用の二表共有 `id` は無い。

| 列 | 意味 | 一意か |
| --- | --- | --- |
| `id` | 1 行（1 イベント）の論理識別子 | 下表。DuckLake では制約ではない |
| `device_id` | 送信元デバイス。S2 の測定ループでは添字 `i`、点引きは `= 1` | しない。同一デバイスの行は複数あってよい |
| `payload` | 約 50 バイトの JSON（中身の作り方は pg_lake と同じ）。行ごとに中身を変える | しない |
| `created_at` | 行の時刻 | しない |

### 1.2 採番

- INSERT は `insert_ducklake_log(device_id, payload)`。関数内で `nextval` したあと、値だけを DuckLake へ INSERT する。`created_at` は `NOW()`
- flush（`ducklake.flush_inlined_data`）は inline 行を Parquet に出すだけで、`id` を採り直さない。表は一つのまま
- シーケンスは `DELETE` では巻き戻らない。欠番はあり得る

### 1.3 UNIQUE が保証される範囲

DuckLake はレイクハウス向けに **PRIMARY KEY / UNIQUE / FOREIGN KEY を強制しない**（仕様。§1.4）。  
DDL に `PRIMARY KEY` を書いても、受け入れられても拒否されても、Parquet 側の一意性は保証されない。inline 行（カタログ内）についても、表全体の UNIQUE にはならない。

| 範囲 | 一意性 | 仕組み |
| --- | --- | --- |
| `ducklake_logs.id`（制約） | **保証しない** | `PRIMARY KEY` は宣言できても強制されない。同じ `id` を何行でも INSERT できる |
| `ducklake_logs.id`（PoC の書き方） | **この PoC の書き方の範囲で、論理的に一意** | `ducklake_logs_id_seq` の `nextval` だけを使う |
| inline 行と Parquet 行 | **flush では増えない** | 同じ表の置き場所が変わるだけ。`UNION ALL` 二表ではない |
| `device_id` / `payload` / `created_at` | **一意ではない** | 識別子ではない |

PoC の書き込み経路が守っていること:

- 新しい `id` は常に `insert_ducklake_log` 内の `nextval`（DuckLake の INSERT SQL には `nextval` を書かない。列 DEFAULT は無い）
- シーケンスを `setval` / `RESTART IDENTITY` / テーブル DROP で戻さない

このとき `id` は単調増加で、PoC 経路の行同士は重複しない。欠番はあり得る。

重複しうる例（PoC の経路外、または手順逸脱）:

- `id` を直指定して INSERT し、既存行と衝突させる
- 外部の DuckDB が同じ DuckLake カタログへ、同じ `id` を書く
- シーケンスを巻き戻してから INSERT する

S2 / S2b を `DELETE FROM ducklake_logs` してやり直しても、シーケンスは戻らないので新しい `id` は既存より大きい。キー重複エラーにはならない（UNIQUE が強制されないためでもある）。

pg_lake との違い: Heap バッファ側だけ PK が効く、という二表の話は無い。代わりに、**表は一つでも制約としてはどこにも効かない**。論理一意はシーケンス運用だけに頼る。

### 1.4 DuckLake 仕様における一意性

pg_ducklake が `ducklake_logs` で UNIQUE を強制できないのは、拡張の欠落ではなく [DuckLake 仕様](https://ducklake.select/docs/stable/duckdb/advanced_features/constraints) のモデルである。1 テーブル内でも RDB の UNIQUE / PRIMARY KEY のように「重複 INSERT をコミット時に拒否する」ことはしない。

**現状（この PoC の前提）**

制約としてサポートしているのは [`NOT NULL` だけ](https://ducklake.select/docs/stable/duckdb/advanced_features/constraints) である。`PRIMARY KEY` / `FOREIGN KEY` / `UNIQUE` / `CHECK` は持たない。[未サポート一覧](https://ducklake.select/docs/stable/duckdb/unsupported_features) も、インデックス・PK・FK・UNIQUE・CHECK はフォーマットがサポートしない、と書く。

Iceberg v2 / v3 の `identifier-field-ids` に相当する「ユーザー列で同じエンティティを表す識別子」も、今の DuckLake 仕様には無い。upsert は PK が無いので [`MERGE INTO`](https://ducklake.select/docs/stable/duckdb/usage/upserting) で照合条件をその場に書く。コミットが検証するのはカタログの原子更新であり、既存 data file を横断した UNIQUE 検査は入らない。同じ `id` を別ファイルへ二度書けば、どちらも有効行になる。

`rowid`（行の系統。INSERT 時に付き、flush / compaction でも残る）は内部の行追跡である。ユーザーが宣言する UNIQUE ではない。カタログ DB の `snapshot_id` などの PRIMARY KEY も、レイク表の行制約ではなくメタデータの話である。

**今後の仕様の向き（この PoC では使わない）**

[未サポート一覧](https://ducklake.select/docs/stable/duckdb/unsupported_features) は次のように分ける。

- `CHECK` は将来入りそう
- 強制付きの PRIMARY KEY / UNIQUE / FOREIGN KEY は、データレイクでは高価すぎるので **入りにくい**
- 強制しない PRIMARY KEY は、BigQuery 流で検討しうる

Iceberg v4 が `enforced=false` の `primary-key` を仕様に載せるのに対し、DuckLake は今は制約自体を持たず、強制しない PK も未導入である。どちらも RDB のように重複 INSERT が必ず失敗する、にはならない。

この PoC の `ducklake_logs` は現状のモデルで考える。論理一意は §1.3 のシーケンス運用だけに頼る。

---

## 2. inlining の切替

適用は各シナリオの `CALL ducklake.set_option`。測定関数の中では切り替えない。

```sql
-- 有効（100 件測定がすべて inline に収まるよう limit を十分大きくする）
CALL ducklake.set_option('data_inlining_row_limit', 1000);

-- 無効（1 INSERT ごとに Parquet 直書き）
CALL ducklake.set_option('data_inlining_row_limit', 0);
```

デフォルトは `10`。S1 の疎通はこの値でよい。S2 は `1000`、S2b / S5 は `0`。

スコープはグローバル、またはテーブル指定（実装版の `set_option` 第 3 引数）を S0 で確認する。

---

## 3. flush と compaction の区別

| 操作 | コマンド | 意味 | 適用 |
| --- | --- | --- | --- |
| flush | `ducklake.flush_inlined_data(...)` | カタログ内 inline 行を Parquet として GCS に出す | S3 |
| compaction | `ducklake.merge_adjacent_files(...)` | 既存の小さな Parquet を大きなファイルへ結合する | S2c |

背景ワーカーが自動 compact することもある。compose 既定は `ducklake.maintenance_enabled=off`。`auto_compact` は「一括メンテ対象に含めるか」であり、INSERT のたびに merge する設定ではない。

実装ファイル:

- flush: [`sql/flush_inlined_data.sql`](../sql/flush_inlined_data.sql)
- compaction: [`sql/merge_adjacent_files.sql`](../sql/merge_adjacent_files.sql)

どちらも組み込み関数を呼ぶだけである。前後の `count(*)` は論理件数が変わらないことの確認用。flush は compaction ではない。

```sql
SELECT * FROM ducklake.flush_inlined_data('ducklake_logs'::regclass);

SELECT * FROM ducklake.merge_adjacent_files('ducklake_logs'::regclass);
```

---

## 4. 現行スナップショットのファイル数

正はカタログの `list_files`（[`sql/list_data_files.sql`](../sql/list_data_files.sql)）。`merge_adjacent_files` 後も GCS コンソールに旧 Parquet が残るのは想定どおり（S2c 例: カタログ `file_count=1`、コンソールは S2b の約 100 ファイル）。物理削除は `expire_snapshots` / `cleanup_old_files`（`delete_older_than`）で、merge 自体はしない。GCS `ls` は補助。論理件数（`SELECT count(*) FROM ducklake_logs`）は flush / merge で変わらないこと。GCS の残オブジェクトはレイテンシ初期化には使わない。

```sql
SELECT count(*) AS file_count
FROM ducklake.list_files('ducklake_logs'::regclass);

SELECT
    regexp_replace(r['data_file']::text, '^.*/', '') AS file_name,
    r['data_file_size_bytes']::bigint AS size_bytes
FROM ducklake.list_files('ducklake_logs'::regclass) AS r;
```

`list_files` は `SETOF ducklake.row`。列は `data_file` のような識別子ではなく `r['data_file']`（公式回帰テストと同じ）。`SELECT *` はしない。長い `gs://` と `encryption_key` で psql がページャ（`less`。`:q` で閉じる）に入る。

`list_files` がイメージに無い場合は `ducklake.ducklake_data_file` にフォールバックし、S2c / S3 に記録する。

---

## 5. INSERT レイテンシ測定（PL/pgSQL）

実装ファイル: [`sql/measure_single_inserts.sql`](../sql/measure_single_inserts.sql)

適用は S2 / S2b。`ducklake_logs` が先に存在する必要がある。書き込み経路（inline / 直書き）は関数の外で `set_option` する。

| 引数 | 意味 | 既定 |
| --- | --- | --- |
| 第 1（`p_n`） | INSERT する件数。1 件ずつループする | 100 |
| 第 2（`p_sleep_seconds`） | 各 INSERT の**後**に待つ秒。最後の行では待たない。平均には入れない | 1 |

戻りは 1 行: `target`（常に `'ducklake'`）/ `n` / `avg_ms` / `min_ms` / `max_ms` / `total_insert_ms`。同じ内容を `NOTICE` にも出す。既定 100 件なら sleep は 99 秒。psql の壁時計は `total_insert_ms` + その sleep であり、GCS や flush の待ちではない。

条件は pg_lake の S2 / S2b と同じ（100 件・1 件ずつ・1 秒 sleep・約 50 バイトのランダム JSON。生成は `jsonb_build_object`、列型は `json`）。

### 5.1 ループの中身

1. 引数チェック。`ducklake_logs` が無ければ失敗（S1 未実施）
2. `1..p_n` を回す。各回で約 50 バイトのランダム JSON を作る（`u` = UUID、`r` = `md5` 先頭 8 文字）。行ごとに中身を変えて、Parquet が同一行の繰り返し圧縮にならないようにする
3. `clock_timestamp()` で INSERT の前後だけ測る。`now()` / `statement_timestamp()` はトランザクション開始時刻なので使わない
4. `insert_ducklake_log(i, payload)`。Postgres で `nextval` し、DuckLake INSERT には値だけ渡す。`created_at` は列 DEFAULT `NOW()`
5. `device_id` にはループ添字 `i` を入れる（S4 の `WHERE device_id = 1` 用）
6. 経過 ms を累積し、min / max を更新する
7. 最後以外、かつ `p_sleep_seconds > 0` なら `pg_sleep`。sleep は累積に足さない（NOTICE の `sleep excluded`）
8. 平均は `total_ms / p_n` を小数 3 桁

S2 と S2b は同じ `measure_single_inserts()` を呼ぶ。差は直前の `data_inlining_row_limit` だけである。
