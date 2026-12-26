# pg_lake バックアップ / リストア検証シナリオ

本書は `pg-lake/pg-lake-backup` で実施する検証の**手順書**である。上から順に実行する。  
単体 PoC（S0–S7）は [../../docs/scenarios.md](../../docs/scenarios.md)、replica（R0–R5）は [../../pg-lake-repl/docs/scenarios.md](../../pg-lake-repl/docs/scenarios.md) のまま別スタックで行う。オブジェクト定義は [../../docs/data-model.md](../../docs/data-model.md)。構成は [../README.md](../README.md)。

接続はコンテナの `psql`（ホストの 5436 ではない）:

```bash
cd pg-lake/pg-lake-backup
docker compose exec -T backup-postgres psql -U postgres
```

未実施の SELECT 結果は書かない。観測したら手順の下に残す。

このスタックは最初から `archive_mode = on` である。バックアップ時点へのリストアでも PITR でも、設定は変えない。変えるのは、戻した PGDATA に `recovery.signal` を置くかどうかだけである。

---

## 1. 検証の目的

| ID | 目的 |
| --- | --- |
| G-B1 | Postgres と `pgduck_server` が起動し、`archive_mode=on` で WAL がアーカイブされること |
| G-B2 | `pg_basebackup` が PGDATA の外にベースバックアップを残せること |
| G-B3 | 元を止めてバックアップ時点へ戻すと、バックアップ後の Heap / Iceberg 行が見えないこと |
| G-B4 | 同じベースバックアップから PITR すると、目標時刻より前の行だけが見えること |

非目的:

- 本体 PoC のレイテンシ測定（S2 / S2b）や compaction（S2c）
- replica の昇格（R5）
- 同じ `GCS_LOCATION_PREFIX` を本体 PoC や replica と共有すること
- 元を動かしたままのクローン、`finish_postgres_recovery()`、別インスタンスへのリストア、`pg_dump`

---

## 2. 実施

| 順 | ID | 名称 | 目的 |
| --- | --- | --- | --- |
| 1 | B0 | 環境起動とアーカイブ確認 | G-B1 |
| 2 | B1 | 最小オブジェクトを作り、バックアップ前の行を入れる | G-B2, G-B3 |
| 3 | B2 | `pg_basebackup` でベースバックアップを取る | G-B2 |
| 4 | B3 | バックアップ後に 2 回書き、PITR の目標時刻を残す | G-B3, G-B4 |
| 5 | B4 | バックアップ時点へリストアする | G-B3 |
| 6 | B5 | 同じバックアップから PITR する | G-B4 |

件数の対応（この手順どおりに進めた場合）:

| 時点 | buffer | iceberg | all |
| --- | --- | --- | --- |
| B1 のあと（バックアップ直前） | 0 | 3 | 3 |
| B3 のあと（A のあと / B のあと） | 0 | 5 / 7 | 5 / 7 |
| B4 のあと（バックアップ時点） | 0 | 3 | 3 |
| B5 のあと（A の直後まで） | 0 | 5 | 5 |

```mermaid
flowchart LR
  B1["B1 3行 flush"] --> B2["B2 base backup"]
  B2 --> A["B3 バッチ A → 5行"]
  A --> T["目標時刻を記録"]
  T --> B["B3 バッチ B → 7行"]
  B --> B4["B4 バックアップ時点 → 3行"]
  B4 --> B5["B5 PITR → 5行"]
```

### B0. 環境起動とアーカイブ確認

**手順**

1. 親 PoC と同じイメージ（`pg_lake:local` / `pgduck-server:local`）があること。認証は親の `.env` の GCS HMAC（`GCS_KEY_ID` / `GCS_SECRET`）。compose がマウントする `pg-lake/secrets/gcp-sa.json` は通常ファイルであること（HMAC 利用時は空で可）
2. このディレクトリで起動する（親ディレクトリで `-f` しない）

```bash
cd pg-lake/pg-lake-backup
cp .env.example .env
# GCS_LOCATION_PREFIX を gs://<bucket>/pg-lake-backup/ など、本体・replica と重ならない値にする
# GCS HMAC（GCS_KEY_ID / GCS_SECRET）を編集する
docker compose up -d
docker compose ps
```

3. prefix とアーカイブ設定を確認する

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
SHOW pg_lake_iceberg.default_location_prefix;
SHOW wal_level;
SHOW archive_mode;
SHOW archive_command;
SELECT pg_is_in_recovery();
SQL
```

4. WAL を切り替え、アーカイブにファイルが出ることを見る

```bash
docker compose exec -T backup-postgres psql -U postgres -c "SELECT pg_switch_wal();"
docker compose exec -T backup-postgres psql -U postgres -c "SELECT last_archived_wal, last_failed_wal FROM pg_stat_archiver;"
docker compose exec -T backup-postgres bash -lc 'ls /wal-archive | tail'
```

**確認観点**

- 2 サービスが起動している
- prefix が `gs://.../pg-lake-backup/` のように本体・replica と違う
- `archive_mode` が `on`、`wal_level` が `replica`
- `pg_stat_archiver.last_archived_wal` が入り、`/wal-archive` に WAL ファイルがある
- `pg_is_in_recovery()` が `f`

**合格条件**

- 上記がエラーなく、アーカイブが 1 本以上ある

---

### B1. 最小オブジェクトを作り、バックアップ前の行を入れる

測定ループは使わない。テーブル定義は親の S1 / S5 と同じ。flush 関数は親 SQL を読み込む。cron は登録しない。

**手順**

1. バッファと Iceberg を作る

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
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

CREATE VIEW all_logs AS
SELECT id, device_id, payload, created_at FROM buffer_logs
UNION ALL
SELECT id, device_id, payload, created_at FROM iceberg_logs;
SQL
```

2. flush 関数を入れる

```bash
docker compose exec -T backup-postgres psql -U postgres -f /sql/flush_buffer_to_iceberg.sql
```

3. 3 行入れて flush する

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
SELECT i, jsonb_build_object('src', 'b1', 'i', i)
FROM generate_series(1, 3) AS i;
SELECT flush_buffer_to_iceberg(10000, 3);
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

出力例（flush 戻り値 3。バックアップ直前の正）:

```
 flush_buffer_to_iceberg
-------------------------
                       3
(1 row)

 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         3 |     3
(1 row)
```

**確認観点**

- `iceberg_logs` が GCS 上に作られている
- flush 後の件数が buffer 0 / iceberg 3 / all 3

**合格条件**

- 上記の件数が揃い、エラーが無い

---

### B2. `pg_basebackup` でベースバックアップを取る

`-X stream`（既定）で、バックアップ中の WAL を同梱する。`-R` は付けない（付けると standby になる）。出力先は PGDATA の外の `./backup/base`。

**手順**

1. いまの timeline を残す（B5 の PITR で使う）

```bash
mkdir -p backup
docker compose exec -T backup-postgres psql -U postgres -tAc \
  "SELECT timeline_id FROM pg_control_checkpoint();" | tee backup/timeline.txt
```

2. ベースバックアップを取る

```bash
docker compose exec -T backup-postgres bash -lc \
  'rm -rf /backup/base && /home/postgres/pgsql-18/bin/pg_basebackup -U postgres -D /backup/base -Fp -X stream --checkpoint=fast'
ls backup/base/PG_VERSION backup/base/backup_label
```

`PG_MAJOR` を 18 以外にしたら、パスの `pgsql-18` を合わせる。

**確認観点**

- `backup/base/PG_VERSION` と `backup_label` がある
- `backup/base/standby.signal` が無い
- `backup/timeline.txt` に数字が 1 行ある（初回起動なら通常 `1`）

**合格条件**

- ベースバックアップが PGDATA の外にあり、Postgres は書き込み可能なまま

---

### B3. バックアップ後に 2 回書き、PITR の目標時刻を残す

バッチ A のあとで時刻を記録し、少し待ってからバッチ B を入れる。B4 では A も B も消える。B5 では A だけ残る。

**手順**

1. バッチ A（2 行）を入れて flush する

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
SELECT i, jsonb_build_object('src', 'b3-a', 'i', i)
FROM generate_series(11, 12) AS i;
SELECT flush_buffer_to_iceberg(10000, 3);
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

出力例（B1 の 3 行に A の 2 行）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         5 |     5
(1 row)
```

2. PITR の目標時刻を残し、2 秒待つ

```bash
docker compose exec -T backup-postgres psql -U postgres -tAc \
  "SELECT clock_timestamp();" | tee backup/pitr-target.txt
docker compose exec -T backup-postgres psql -U postgres -c "SELECT pg_sleep(2);"
```

3. バッチ B（2 行）を入れて flush する

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
INSERT INTO buffer_logs (device_id, payload)
SELECT i, jsonb_build_object('src', 'b3-b', 'i', i)
FROM generate_series(21, 22) AS i;
SELECT flush_buffer_to_iceberg(10000, 3);
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SELECT payload->>'src' AS src, count(*)
FROM iceberg_logs
GROUP BY 1
ORDER BY 1;
SQL
```

出力例（A と B のあと。`src` は `b1` が 3、`b3-a` が 2、`b3-b` が 2）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         7 |     7
(1 row)
```

4. バッチ B の WAL をアーカイブしてから止める準備をする

```bash
docker compose exec -T backup-postgres psql -U postgres -c "SELECT pg_switch_wal();"
docker compose exec -T backup-postgres psql -U postgres -c "SELECT last_archived_wal FROM pg_stat_archiver;"
```

`last_archived_wal` が切り替わるまで、数秒待って見返す。

**確認観点**

- A のあと iceberg 5、B のあと iceberg 7
- `backup/pitr-target.txt` に時刻が 1 行ある
- バッチ B のあとアーカイブが進んでいる

**合格条件**

- バックアップ後の 4 行が Iceberg に入り、目標時刻が残っている

---

### B4. バックアップ時点へリストアする

元を止めてから PGDATA を B2 のベースバックアップで置き換える。`recovery.signal` は置かない。`archive_mode=on` のままでも、アーカイブは再生されない。

GCS は戻さない。B3 で書いた Parquet / metadata はバケットに残ることがある。件数は、戻したカタログが指すスナップショットで見る。

**手順**

1. リストア直前の件数を残す（7 行であること）

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SQL
```

2. Postgres を止め、バックアップ時点へ戻して起動する

```bash
docker compose stop backup-postgres
docker compose run --rm --no-deps -e RESTORE_MODE=backup \
  --entrypoint /restore-pgdata.sh backup-postgres
docker compose start backup-postgres
```

3. recovery が終わるまで待つ

```bash
for i in $(seq 1 60); do
  if docker compose exec -T backup-postgres psql -U postgres -tAc \
    "SELECT pg_is_in_recovery()" | grep -qx f; then
    break
  fi
  sleep 2
done
docker compose exec -T backup-postgres psql -U postgres -c "SELECT pg_is_in_recovery();"
```

4. 件数を見る

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SELECT payload->>'src' AS src, count(*)
FROM iceberg_logs
GROUP BY 1
ORDER BY 1;
SQL
```

出力例（B1 の 3 行だけ。`b3-a` / `b3-b` は出ない）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         3 |     3
(1 row)

 src | count
-----+-------
 b1  |     3
(1 row)
```

**確認観点**

- 戻す前は iceberg 7
- 戻したあと `pg_is_in_recovery()` が `f`
- buffer 0 / iceberg 3 / all 3
- `src` が `b1` だけ
- `./backup/base` と `/wal-archive` は残っている

**合格条件**

- バックアップ後に入れた A / B が見えず、バックアップ直前の 3 行だけが読める

---

### B5. 同じバックアップから PITR する

B4 のあと、もう一度同じベースバックアップに戻し、今度は B3 で残した時刻までアーカイブを再生する。B4 で timeline が進んでいるので、`recovery_target_timeline` には B2 で残した値を使う。

**手順**

1. 目標時刻と timeline を確認する

```bash
cat backup/pitr-target.txt backup/timeline.txt
```

2. Postgres を止め、PITR 用に戻して起動する

`clock_timestamp()` の出力は `2026-12-25 09:12:34.56+00` のように途中に空白がある。空白を全部消すと時刻として読めない。前後の空白だけ落とす。

```bash
TARGET="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' backup/pitr-target.txt)"
TIMELINE="$(tr -d '[:space:]' < backup/timeline.txt)"
docker compose stop backup-postgres
docker compose run --rm --no-deps \
  -e RESTORE_MODE=pitr \
  -e RECOVERY_TARGET_TIME="${TARGET}" \
  -e RECOVERY_TARGET_TIMELINE="${TIMELINE}" \
  --entrypoint /restore-pgdata.sh backup-postgres
docker compose start backup-postgres
```

3. recovery が終わるまで待つ（B4 と同じループ）

```bash
for i in $(seq 1 60); do
  if docker compose exec -T backup-postgres psql -U postgres -tAc \
    "SELECT pg_is_in_recovery()" | grep -qx f; then
    break
  fi
  sleep 2
done
docker compose exec -T backup-postgres psql -U postgres -c "SELECT pg_is_in_recovery();"
```

4. 件数を見る

```bash
docker compose exec -T backup-postgres psql -U postgres <<'SQL'
SELECT
    (SELECT count(*) FROM buffer_logs) AS buffer_n,
    (SELECT count(*) FROM iceberg_logs) AS iceberg_n,
    (SELECT count(*) FROM all_logs) AS all_n;
SELECT payload->>'src' AS src, count(*)
FROM iceberg_logs
GROUP BY 1
ORDER BY 1;
SQL
```

出力例（B1 の 3 行 + バッチ A の 2 行。`b3-b` は出ない）:

```
 buffer_n | iceberg_n | all_n
----------+-----------+-------
        0 |         5 |     5
(1 row)

 src  | count
------+-------
 b1   |     3
 b3-a |     2
(2 rows)
```

**確認観点**

- `pg_is_in_recovery()` が `f`
- buffer 0 / iceberg 5 / all 5
- `src` が `b1` と `b3-a` だけ
- バッチ B（`b3-b`）は見えない

**合格条件**

- 目標時刻より前の行が残り、あとの行が見えない

**注意**

- B4 も B5 も、同じ `./backup/base` を使う。B4 のあとでベースバックアップを取り直さない
- PITR のあと timeline はさらに進む。やり直すときも、目標 timeline は B2 で残した値のまま
- `finish_postgres_recovery()` は使わない。元は止めたまま戻している
