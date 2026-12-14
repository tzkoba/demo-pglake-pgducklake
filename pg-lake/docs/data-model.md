# pg_lake データモデル（検証用）

本書は [scenarios.md](scenarios.md) で使うオブジェクトの定義と、採番・flush・測定・VACUUM の意味である。  
**ここにある SQL を上から適用しない。** 適用は scenarios.md の各シナリオ（S1 / S2 / S2b / S2c / S3 / S5 / S4）で行う。先に cron を入れると S2 の測定が壊れる。  
streaming replication で standby から Iceberg を読む話は [streaming-replication.md](streaming-replication.md)。Compose は [pg-lake-repl](../pg-lake-repl/README.md)（本体 scenarios では組まない）。

接続はコンテナの `psql`:

```bash
docker compose exec pg_lake-postgres psql -U postgres
```

---

## 1. バッファテーブル

```sql
CREATE TABLE buffer_logs (
    id BIGSERIAL PRIMARY KEY,
    device_id INT NOT NULL,
    payload JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
```

適用は S1。`buffer_logs_id_seq` がここで作られる。

---

## 2. Iceberg テーブル

`id` はバッファの `BIGSERIAL`（`buffer_logs_id_seq`）と同じ採番空間のコピー。Iceberg 側に PK / UNIQUE は付けない（強制できない）。

バッファより後に作成する（シーケンスが先に存在している必要がある）。適用は S1。

```sql
CREATE TABLE iceberg_logs (
    id BIGINT NOT NULL,
    device_id INT,
    payload JSONB,
    created_at TIMESTAMPTZ
) USING iceberg;
```

### 2.0 型（拡張が Iceberg へ写す）

`USING iceberg` の DDL は Postgres のテーブル AM として処理する。列型は Postgres カタログ上の型であり、**拡張が Iceberg スキーマの型へ写す**。Iceberg 仕様に `JSONB` は無い（半構造化はだいたい `string`。v3 の `variant` はこの PoC では使わない）。それでも `payload JSONB` が通るのは、Iceberg が JSONB を持つからではなく、pg_lake が Postgres の `JSONB` をストレージ側の型へ変換するからである。DuckDB に `jsonb` という型名は渡らない。

`buffer_logs` は Heap なので `JSONB` / `BIGSERIAL` / `PRIMARY KEY` は Postgres だけで完結する。`iceberg_logs.id` は `BIGINT`（`BIGSERIAL` ではない）。採番はバッファ側のシーケンスである。

pg_ducklake の `USING ducklake` はこれと違い、型名と DEFAULT 式を DuckDB へほぼそのまま渡す（[pg_ducklake data-model](../../pg-ducklake/docs/data-model.md) §1.0）。DuckDB が知らない `jsonb` や `regclass` は Catalog Error になる。

### 2.1 列の意味

| 列 | 意味 | 一意か |
| --- | --- | --- |
| `id` | 1 行（1 イベント）の論理識別子。Heap と Iceberg で突き合わせるキー | 下表。Iceberg では制約ではない |
| `device_id` | 送信元デバイス。S2 の測定ループでは添字 `i`、S5 の点引きは `= 1` | しない。同一デバイスの行は複数あってよい |
| `payload` | 約 50 バイトの JSONB。行ごとに中身を変える | しない |
| `created_at` | 行の時刻 | しない |

### 2.2 採番

- バッファ INSERT: `id` は `BIGSERIAL` のデフォルト（`nextval`）
- Iceberg 直書き: `nextval(pg_get_serial_sequence('buffer_logs', 'id'))`
- flush: バッファの `id` をそのままコピーする（採番し直さない）
- シーケンスは `DELETE` では巻き戻らない。欠番はあり得る

### 2.3 UNIQUE が保証される範囲

Iceberg はコミット時に表全体の一意性を検証しない（仕様。§2.4）。`iceberg_logs.id` に PK / UNIQUE を付けても pg_lake は強制できない。  
`all_logs` は `UNION ALL` なので、両側に同じ `id` があると View 上も二重に見える。

| 範囲 | 一意性 | 仕組み |
| --- | --- | --- |
| `buffer_logs.id` のみ | **制約として保証** | Heap の `PRIMARY KEY` |
| `iceberg_logs.id` のみ | **保証しない** | `BIGINT NOT NULL` だけ。同じ `id` を何行でも INSERT できる |
| バッファ ∪ Iceberg の `id` | **この PoC の書き方の範囲で、論理的に一意** | 共有シーケンス + flush が `id` をコピー + 同じトランザクションでバッファから消す |
| `device_id` / `payload` / `created_at` | **一意ではない** | 識別子ではない |

PoC の書き込み経路が守っていること:

- 新しい `id` は常に `buffer_logs_id_seq` の `nextval`（バッファのデフォルト、または直書きの明示 `nextval`）
- flush は `DELETE ... RETURNING` と Iceberg `INSERT` を同一文にし、`id` を採り直さない。成功すればその `id` はバッファか Iceberg の一方にだけある
- 同時 flush は `FOR UPDATE SKIP LOCKED` で同じバッファ行を二系統が取らない（S6）
- シーケンスを `setval` / `RESTART IDENTITY` / テーブル DROP で戻さない

このとき `id` は単調増加で、PoC 経路の行同士は重複しない。欠番はあり得る（S1 の行を消したあと、など）。

重複しうる例（PoC の経路外、または手順逸脱）:

- `iceberg_logs` へ `id` を直指定して INSERT し、バッファや既存 Iceberg 行と衝突させる
- Spark など他エンジンが同じ Iceberg テーブルへ、同じ `id` を書く
- シーケンスを巻き戻してから INSERT する
- flush を使わず、バッファに残したまま同じ `id` を Iceberg へ書く

S2b を `DELETE FROM iceberg_logs` してやり直しても、シーケンスは戻らないので新しい `id` は既存より大きい。キー重複エラーにはならない（Iceberg に UNIQUE が無いためでもある）。

S3 / S6 の `GROUP BY id HAVING count(*) > 1` は、**Iceberg 側に同じ `id` が二行ないこと** の確認である。バッファと Iceberg をまたいだ一意制約があるわけではない。

### 2.4 Iceberg 仕様における一意性

pg_lake が `iceberg_logs` で UNIQUE を強制できないのは、拡張の欠落ではなく [Iceberg 仕様](https://iceberg.apache.org/spec/) のモデルである。1 テーブル内でも RDB の UNIQUE / PRIMARY KEY のように「重複 INSERT をコミット時に拒否する」ことはしない。

**v2 / v3（この PoC の前提）**

スキーマは任意で `identifier-field-ids` を持てる。意味は「この列が等しければ同じエンティティ」である。続けて仕様は、この識別子による行の一意性を **Iceberg は保証も要求もしない** とし、強制は処理エンジンまたはデータを書く側の責任だ、と書く。

識別子は UPDATE / DELETE / upsert（equality delete）の照合用である。INSERT で重複を落とす制約ではない。コミットが検証するのはマニフェストとスナップショットの原子更新であり、既存 data file を横断した UNIQUE 検査は入らない。同じ `id` を別ファイルへ二度書けば、どちらも有効行になる。

仕様が表として強制するのは型と required / optional（NULL 可否）などである。行の一意性は含まれない。

**v4 で仕様に入る変更（この PoC では使わない）**

v4 は `check` / `unique` / `primary-key` 制約と、writer が守るべきかを示す `enforced` をメタデータに持つ。v2 / v3 の `identifier-field-ids` は、v4 へ上げると **強制しない (`enforced=false`) `primary-key`** に書き換わる。`enforced=false` のとき、writer は制約への適合を保証しなくてよい。

したがって v4 で PRIMARY KEY を宣言できても、RDB のように重複 INSERT が必ず失敗する、にはならない。強制する場合でも、表全体の一意検査は writer の責務であり、フォーマットが B-tree のような UNIQUE 索引を持つわけではない。

この PoC の `iceberg_logs` は v2 / v3 のモデルで考える。論理一意は §2.3 のシーケンス運用だけに頼る。

---

## 3. 透過参照 View

適用は S5。行の参照用。集計は側ごとに畳んでから足す（理由は S5 の EXPLAIN）。  
`UNION ALL` は重複を畳まない。同じ `id` が両側にあると View にも二行出る（§2.3）。

```sql
CREATE OR REPLACE VIEW all_logs AS
SELECT id, device_id, payload, created_at FROM buffer_logs
UNION ALL
SELECT id, device_id, payload, created_at FROM iceberg_logs;
```

---

## 4. 移送関数（PL/pgSQL）

実装ファイル: [`sql/flush_buffer_to_iceberg.sql`](../sql/flush_buffer_to_iceberg.sql)

適用は S3（`\i` と `SELECT` は別々）。init では作られない。1 回の呼び出しは **1 バッチだけ**（バッファが空になるまで自分では回さない）。残りは cron（S4）か人手の再実行で消化する。

ideas ドキュメントの推奨どおり、次を満たす。

- `FOR UPDATE SKIP LOCKED` で同時実行時の二重転送を防ぐ
- `DELETE ... RETURNING` + `INSERT INTO iceberg_logs` でアトミックに移動する（`id` もコピーする）
- `LIMIT`（バッチサイズ）で 1 回あたりの件数を制限する
- GCS 書き込み失敗時は EXCEPTION でロールバックし、指数バックオフでリトライする

| 引数 | 意味 | 既定 |
| --- | --- | --- |
| 第 1（`p_batch_size`） | 1 回の呼び出しでバッファから移す最大件数（`LIMIT`） | 10000 |
| 第 2（`p_max_retries`） | GCS 書き込み失敗時の最大試行回数。失敗ごとに指数バックオフ | 3 |

戻り値は実際に移送した件数。バッファがバッチサイズより少なければ、残件すべてを 1 回で移す。S2 の 100 件なら `flush_buffer_to_iceberg(10000, 3)` で 1 回で全部移る。空なら `0`（GCS へのデータ書き込みなし）。

### 4.1 1 回の成功パス

関数本体は 1 本の CTE で「選ぶ → 消す → 書く」を同じステートメントにしている。途中状態（バッファから消えて Iceberg に無い）はコミット前には残らない。

1. `p_batch_size` / `p_max_retries` が正の整数でなければ `RAISE EXCEPTION`（0 件成功にはしない）
2. `target_rows`: `buffer_logs` を `id ASC` で並べ、先頭 `LIMIT` 件を `FOR UPDATE SKIP LOCKED`。古い行から FIFO。他セッションがロック中の行は待たず飛ばす
3. `deleted_rows`: ロックできた `id` だけ `DELETE ... RETURNING`。列は `id, device_id, payload, created_at` をそのまま返す
4. `INSERT INTO iceberg_logs`: 返った列をコピーする。`nextval` しない（採番し直さない）
5. `GET DIAGNOSTICS ROW_COUNT` が戻り値。成功フラグを立ててループを抜ける

`BEGIN ... EXCEPTION` は内部的にセーブポイントを作る。4 の Iceberg / GCS 書き込みが失敗すると、その回の 2〜4 は取り消され、行はバッファに戻る。

### 4.2 失敗とリトライ

`WHEN OTHERS` で GCS / DuckDB 側の失敗を拾う。試行回数を 1 増やし、`WARNING` に `SQLSTATE` と `SQLERRM` を出す。

- まだ上限未満: `pg_sleep(2^(試行-1))` のあと、同じバッチを取り直す。既定 3 回なら待ちは 1 秒 → 2 秒
- 上限到達: `RAISE EXCEPTION`。呼び出し側トランザクションも失敗する。バッファは減っていない。戻り値 `0` は出ない（空バッファの成功と混同しない）

検証は S7。既存表のパスは `iceberg_tables.metadata_location` に固定されるので、`default_location_prefix` を無効バケットにしても flush は失敗しない。pgduck-server を Compose ネットワークから外して GCS の名前解決を落とす。

ロックは書き込みが終わるまで保持する。アプリの新規 INSERT は末尾（新しい `id`）なので、ロック中でもバッファ書き込みは止まらない。flush 開始後に入った行は `target_rows` に含まれず、バッファに残る（S3 手順 7）。

### 4.3 同時実行（S6）

`SKIP LOCKED` なので、2 セッションが同時に呼んでも同じ行を待たない。片方は未ロックの次の `id` を取り、足りなければ 0 件で終わる。`FOR UPDATE` だけの待ち合い／デッドロックを避けるための実装。検証は S6 で `flush_buffer_to_iceberg(5000, 3)` を 2 本同時に走らせる。

---

## 5. pg_cron

検証では待ち時間を短くするため、**1 分間隔** で登録する（本番想定の 5〜15 分より短い）。適用は S4。S2 / S2b / S5 の前に入れない。

```sql
SELECT cron.schedule(
    'flush_logs_job',
    '* * * * *',
    $$SELECT flush_buffer_to_iceberg(10000, 3);$$
);
```

バッファが空でも 1 分ごとに呼び続ける。空なら戻り値 `0`、GCS 書き込みなしで成功する。

---

## 6. INSERT レイテンシ測定（PL/pgSQL）

実装ファイル: [`sql/measure_single_inserts.sql`](../sql/measure_single_inserts.sql)

適用は S2 / S2b。`buffer_logs` が先に存在する必要がある（共有シーケンスを `pg_get_serial_sequence` で解決するため）。

| 引数 | 意味 | 既定 |
| --- | --- | --- |
| 第 1（`p_target`） | `'buffer'` または `'iceberg'`（前後空白は無視、大文字小文字は同一） | 必須 |
| 第 2（`p_n`） | INSERT する件数。1 件ずつループする | 100 |
| 第 3（`p_sleep_seconds`） | 各 INSERT の**後**に待つ秒。最後の行では待たない。平均には入れない | 1 |

戻りは 1 行: `target` / `n` / `avg_ms` / `min_ms` / `max_ms` / `total_insert_ms`。同じ内容を `NOTICE` にも出す。

### 6.1 ループの中身

1. 引数チェック。`buffer_logs.id` のシーケンスが無ければ失敗（S1 未実施）
2. `1..p_n` を回す。各回で約 50 バイトのランダム JSONB を作る（`u` = UUID、`r` = `md5` 先頭 8 文字）。行ごとに中身を変えて、Parquet が同一行の繰り返し圧縮にならないようにする
3. `clock_timestamp()` で INSERT の前後だけ測る。`now()` / `statement_timestamp()` はトランザクション開始時刻なので使わない
4. 書き先:
   - `buffer`: `INSERT (device_id, payload)`。`id` と `created_at` はデフォルト（`BIGSERIAL` / `NOW()`）
   - `iceberg`: `INSERT (id, device_id, payload, created_at)`。`id` は `nextval`（同じシーケンス）、`created_at` は `clock_timestamp()`
5. `device_id` にはループ添字 `i` を入れる（S5 の `WHERE device_id = 1` 用）
6. 経過 ms を累積し、min / max を更新する
7. 最後以外、かつ `p_sleep_seconds > 0` なら `pg_sleep`。sleep は累積に足さない
8. 平均は `total_ms / p_n` を小数 3 桁

S2 は `measure_single_inserts('buffer')`、S2b は `'iceberg'`。条件（件数・1 件ずつ・sleep・payload）は同じで、差は書き先と `id` の明示だけである。

---

## 7. Iceberg compaction（VACUUM）

直書きで増えた小さな Parquet は、公式どおり **`VACUUM (ICEBERG)`** で大きなファイルへ結合する。適用は S2c。autovacuum も約 10 分間隔で同様の処理を行う。

```sql
VACUUM (ICEBERG);
```

現行スナップショットのファイル数（正）:

```sql
SELECT count(*) AS files,
       sum(f.record_count) AS rows,
       sum(f.file_size_in_bytes) AS bytes
FROM iceberg_tables t,
     lake_iceberg.files(t.metadata_location) f
WHERE t.table_name = 'iceberg_logs';
```

`lake_iceberg.files` が使えない場合は `gcloud storage ls gs://<bucket>/<prefix>/` でオブジェクト数を数える。論理件数（`SELECT count(*) FROM iceberg_logs`）は変わらないこと。GCS 一覧は `delete_older_than` 前の残ファイルを含むことがある。

Iceberg の自動 compaction は **Heap の autovacuum とは別ワーカー**（`pg_lake_iceberg.autovacuum`、間隔は `autovacuum_naptime` 既定 600 秒）である。`pg_class` / `pg_stat_user_tables.last_autovacuum` には Iceberg ワーカーの実行時刻は出ない。走ったかの正は上のファイル数と Postgres ログ（`Vacuuming iceberg table` / `compacted iceberg table`）である。

```sql
SHOW pg_lake_iceberg.autovacuum;
SHOW pg_lake_iceberg.autovacuum_naptime;

-- Heap 側の統計。Iceberg ワーカーの実行確認には使わない
SELECT relname, last_vacuum, last_autovacuum, vacuum_count, autovacuum_count
FROM pg_stat_user_tables
WHERE relname = 'iceberg_logs';
```
