# pg_lake streaming replica 検証シナリオ

本書は `pg-lake/pg-lake-repl` で実施する検証の**手順書**である。上から順に実行する。  
単体 PoC（S0–S7）は [../docs/scenarios.md](../docs/scenarios.md) のまま別スタックで行う。オブジェクト定義は [../docs/data-model.md](../docs/data-model.md)。replication の動きは [../docs/streaming-replication.md](../docs/streaming-replication.md)。

接続はコンテナの `psql`（ホストの 5434 / 5435 ではない）:

```bash
cd pg-lake/pg-lake-repl
docker compose exec -T primary-postgres psql -U postgres
docker compose exec -T standby-postgres psql -U postgres
```

未実施の SELECT 結果は書かない。観測したら手順の下に残す。

---

## 1. 検証の目的

| ID | 目的 |
| --- | --- |
| G-R1 | primary / standby と、それぞれに付く `pgduck_server` が起動すること |
| G-R2 | Heap INSERT が WAL で standby に見えること |
| G-R3 | flush 後、standby が同じ GCS 上の Iceberg スナップショットを読めること |
| G-R4 | standby では INSERT / flush / Iceberg 書き込みが拒否されること |
| G-R5 | 旧 primary を止めて standby を昇格したあと、同じ Iceberg `location` へ書き続けられること |

非目的:

- 本体 PoC のレイテンシ測定（S2 / S2b）や compaction（S2c）
- 同じ `GCS_LOCATION_PREFIX` を本体 PoC と共有すること
- 旧 primary を戻しての二系統書き、`pg_rewind`、Patroni 等の自動 HA、flush 中クラッシュ、新 standby の組み直し

---

## 2. 実施

| 順 | ID | 名称 | 目的 |
| --- | --- | --- | --- |
| 1 | R0 | 環境起動と replication 接続 | G-R1 |
| 2 | R1 | primary に最小オブジェクトを作る | G-R2, G-R3 |
| 3 | R2 | Heap INSERT が standby に届く | G-R2 |
| 4 | R3 | flush 後に standby から Iceberg を読む | G-R3 |
| 5 | R4 | standby への書き込みが拒否される | G-R4 |
| 6 | R5 | 旧 primary 停止と standby 昇格 | G-R5 |

### R0. 環境起動と replication 接続

**手順**

1. 親 PoC と同じイメージ（`pg_lake:local` / `pgduck-server:local`）があること。認証は親の `.env` の GCS HMAC（`GCS_KEY_ID` / `GCS_SECRET`）。compose がマウントする `pg-lake/secrets/gcp-sa.json` は通常ファイルであること（HMAC 利用時は空で可）
2. このディレクトリで起動する（親ディレクトリで `-f` しない）

```bash
cd pg-lake/pg-lake-repl
cp .env.example .env
# GCS_LOCATION_PREFIX を gs://<bucket>/pg-lake-repl/ など、本体と重ならない値にする
docker compose up -d
docker compose ps
```

3. prefix と replication 状態を確認する

```bash
docker compose exec -T primary-postgres psql -U postgres -c "SHOW pg_lake_iceberg.default_location_prefix;"
docker compose exec -T primary-postgres psql -U postgres -c "SELECT client_addr, state, application_name FROM pg_stat_replication;"
docker compose exec -T standby-postgres psql -U postgres -c "SELECT pg_is_in_recovery();"
```

出力例（prefix は本体の `.../pg-lake/` と別。`client_addr` は compose ネットワーク上の standby で実行ごとに変わる。`state=streaming` と `application_name=standby1` が接続できている印）:

```
 pg_lake_iceberg.default_location_prefix
------------------------------------------
 gs://poc-pglake-pgducklake/pg-lake-repl/
(1 row)

 client_addr |   state   | application_name
-------------+-----------+------------------
 172.18.0.5  | streaming | standby1
(1 row)

 pg_is_in_recovery
-------------------
 t
(1 row)
```

**確認観点**

- 4 サービスが起動している（Postgres×2、`pgduck_server`×2）
- prefix が `gs://.../pg-lake-repl/` のように本体と違う
- `pg_stat_replication` に standby が見える（`application_name` は `standby1`）
- standby の `pg_is_in_recovery()` が `t`

**合格条件**

- 上記がエラーなく、standby が recovery 中である

---

### R1. primary に最小オブジェクトを作る

測定ループは使わない。テーブル定義は親の S1 / S5 と同じ。flush 関数は親 SQL を `\i` する。

**手順**

1. primary でバッファと Iceberg を作る

```bash
docker compose exec -T primary-postgres psql -U postgres <<'SQL'
CREATE TABLE buffer_logs (
    id BIGSERIAL PRIMARY KEY,
    device_id INT NOT NULL,
    payload JSONB NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE iceberg_logs (
    id BIGINT NOT NULL,
    device_id INT,
    payload JSONB,
    created_at TIMESTAMPTZ
) USING iceberg;

CREATE OR REPLACE VIEW all_logs AS
SELECT id, device_id, payload, created_at FROM buffer_logs
UNION ALL
SELECT id, device_id, payload, created_at FROM iceberg_logs;
SQL
```

2. flush 関数を載せる

```bash
docker compose exec -T primary-postgres psql -U postgres -f /sql/flush_buffer_to_iceberg.sql
```

3. Iceberg 疎通のため 1 行だけ直書きする（以降の Heap 検証と混ぜない）

```bash
docker compose exec -T primary-postgres psql -U postgres <<'SQL'
INSERT INTO iceberg_logs (id, device_id, payload, created_at)
VALUES (
    nextval(pg_get_serial_sequence('buffer_logs', 'id')),
    0,
    jsonb_build_object('src', 'r1'),
    clock_timestamp()
);
SELECT count(*) AS iceberg_n FROM iceberg_logs;
SELECT table_name, metadata_location
FROM iceberg_tables
WHERE table_name = 'iceberg_logs';
SQL
```

**確認観点**

- `metadata_location` がこのスタックの `gs://.../pg-lake-repl/` 配下である
- standby でも同じテーブル定義が見える（次で件数を見る）

**合格条件**

- primary で Iceberg 1 行が読め、カタログがこの prefix を指す

---

### R2. Heap INSERT が standby に届く

**手順**

1. primary のバッファへ 3 行入れる

```bash
docker compose exec -T primary-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
SELECT i, jsonb_build_object('src', 'r2', 'i', i)
FROM generate_series(1, 3) AS i;
SELECT count(*) AS buffer_n FROM buffer_logs;
SQL
```

2. standby で同じ件数を見る（数秒待っても 0 なら `pg_stat_replication` を見返す）

```bash
docker compose exec -T standby-postgres psql -U postgres -c "SELECT count(*) AS buffer_n FROM buffer_logs;"
```

**確認観点**

- standby の `buffer_logs` が 3 行
- この時点では flush していないので、standby の `iceberg_logs` は R1 の 1 行のまま

**合格条件**

- Heap の 3 行が standby から読める

---

### R3. flush 後に standby から Iceberg を読む

WAL が運ぶのはカタログ更新とバッファの増減である。Parquet 自体は primary の `pgduck_server` が GCS に書き、standby の `pgduck_server` が同じオブジェクトを読む。

**手順**

1. primary で flush する

```bash
docker compose exec -T primary-postgres psql -U postgres -c "SELECT flush_buffer_to_iceberg(10000, 3);"
docker compose exec -T primary-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

出力例（flush 戻り値 3 は R2 のバッファ 3 行。`iceberg_n=4` は R1 の直書き 1 行 + 移送 3 行）:

```
 flush_buffer_to_iceberg
-------------------------
                       3
(1 row)

 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         4 |     4
(1 row)
```

2. standby で同じ内訳を見る

```bash
docker compose exec -T standby-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SELECT pg_is_in_recovery();
SQL
```

出力例（primary と同じ内訳。recovery のまま Iceberg を読んでいる）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         4 |     4
(1 row)

 pg_is_in_recovery
-------------------
 t
(1 row)
```

**確認観点**

- primary と standby で `buffer_n` / `iceberg_n` / `all_n` が一致する
- flush 後はバッファ 0、Iceberg は R1 の 1 行 + 移した 3 行
- standby はまだ `pg_is_in_recovery() = t`

**合格条件**

- standby から `iceberg_logs` / `all_logs` が primary と同じ件数で読める

---

### R4. standby への書き込みが拒否される

**手順**

1. standby で INSERT する（失敗が合格）

```bash
docker compose exec -T standby-postgres psql -U postgres -c \
  "INSERT INTO buffer_logs (device_id, payload) VALUES (9, '{\"src\":\"r4\"}'::jsonb);"
```

2. standby で flush する（失敗が合格）

```bash
docker compose exec -T standby-postgres psql -U postgres -c "SELECT flush_buffer_to_iceberg(10000, 3);"
```

**確認観点**

- いずれも read-only トランザクションとして拒否される（`cannot execute ... in a read-only transaction` など）
- primary の件数は変わらない

**合格条件**

- standby では Heap INSERT も flush も成功しない

任意: `docker compose stop standby-pgduck` のあと standby で `SELECT count(*) FROM iceberg_logs` すると Iceberg 側は失敗する。Heap の `buffer_logs` は Postgres だけで読める。確認後は `docker compose start standby-pgduck` で戻す。R5 に進むなら、この任意確認のあと `standby-pgduck` が起動していること。

---

### R5. 旧 primary 停止と standby 昇格

旧 primary を止めてから standby を昇格する。同じ Iceberg `location` の書き手が交代するだけで、公式の「二系統書き」禁止には当たらない。`CALL lake_table.finish_postgres_recovery();` は使わない（クローンを起こして元も書き続けるときの読み取り専用化）。

R3 直後はバッファ 0 件なので、止める前に未 flush の Heap を残す。昇格後の flush は新 primary の `standby-pgduck` が GCS へ書く。このスタックでは `flush_logs_job` を登録しないので、cron の発火は見ない。

**手順**

1. primary のバッファへ 2 行入れ、standby に届くまで待つ

```bash
docker compose exec -T primary-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
SELECT i, jsonb_build_object('src', 'r5', 'i', i)
FROM generate_series(1, 2) AS i;
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

```bash
docker compose exec -T standby-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SELECT pg_is_in_recovery();
SQL
```

出力例（R3 の Iceberg 4 行に、未 flush のバッファ 2 行。standby はまだ recovery）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        2 |         4 |     6
(1 row)

 pg_is_in_recovery
-------------------
 t
(1 row)
```

2. 旧 primary を止める（`docker compose stop` は `restart: unless-stopped` でも止めたままにする。`up -d` で戻さない）

```bash
docker compose stop primary-postgres primary-pgduck
docker compose ps
```

3. standby を昇格する

```bash
docker compose exec -T standby-postgres psql -U postgres -c "SELECT pg_promote();"
docker compose exec -T standby-postgres psql -U postgres -c "SELECT pg_is_in_recovery();"
```

`pg_promote()` は完了まで待つ（既定）。`pg_is_in_recovery()` が `f` であること。

4. 昇格後のノード（コンテナ名は `standby-postgres` のまま）で Heap INSERT する（R4 では拒否されていた）

```bash
docker compose exec -T standby-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
VALUES (30, jsonb_build_object('src', 'r5-after-promote'));
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

出力例（未 flush 2 行 + 昇格後 1 行。Iceberg はまだ 4）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        3 |         4 |     7
(1 row)
```

5. 新 primary で flush する

```bash
docker compose exec -T standby-postgres psql -U postgres -c "SELECT flush_buffer_to_iceberg(10000, 3);"
docker compose exec -T standby-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

出力例（flush 戻り値 3。Iceberg は R1 直書き 1 + R3 移送 3 + 今回 3）:

```
 flush_buffer_to_iceberg
-------------------------
                       3
(1 row)

 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         7 |     7
(1 row)
```

**確認観点**

- 停止前に standby へ届いたバッファ 2 行が、昇格後も残っている
- 昇格後は Heap INSERT と flush が成功する（R4 の逆転）
- flush 後の Iceberg 件数は停止前の Iceberg + バッファ残 + 昇格後 INSERT
- 書き込みは `standby-pgduck` 経由。旧 `primary-pgduck` は止めたまま
- 旧 `primary-postgres` を `start` / `up -d` で戻さない（下記「注意」）

**合格条件**

- `pg_is_in_recovery()` が `f`
- 昇格後の INSERT と flush がエラーなく、論理件数が欠けない・二重にならない
- 旧 primary は止まったままである

**注意（旧 primary を再起動しても standby にはならない）**

`docker compose start primary-postgres` や `up -d` で旧コンテナを戻しても、新 primary の standby としては組み込まれない。実行しない。

`primary-postgres` は常に [`entrypoint-primary.sh`](../docker/scripts/entrypoint-primary.sh) で、named volume `primary-pgdata` を **primary のまま** `pg_ctl start` する。`standby.signal` は書かず、昇格後ノードからの `pg_basebackup` もしない。standby 化は [`entrypoint-standby.sh`](../docker/scripts/entrypoint-standby.sh) 側の仕事である。

R5 の `pg_promote()` で WAL タイムラインは分岐している。旧 primary のディスクは停止時点のまま（未 flush の Heap と、昇格後 flush を知らないカタログ）なので、起き上がると書き込み可能な primary が 2 台になる。同じ Iceberg `location` への二系統書きであり、公式が禁じる構成である。昇格済みの `standby-postgres` はもう replica ではないため、旧 primary の `standby1` スロットにも誰も付かない。

旧ノードを新 primary の standby にするには、`primary-pgdata` を捨てて昇格後ノードから `pg_basebackup -R` し直すか、`pg_rewind` で巻き戻して follow し直す必要がある。このスタックではどちらもやらない（非目的）。
