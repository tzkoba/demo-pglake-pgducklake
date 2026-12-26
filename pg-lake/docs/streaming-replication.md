# pg_lake と PostgreSQL streaming replication

本書は、この PoC の構成（Postgres 内蔵カタログ + Heap バッファ + GCS 上の Iceberg）に
streaming replication を載せたときの動きと注意点である。

**ここにある SQL を本体の `docker-compose.yml` に上から適用しない。**
単体 PoC の手順は [scenarios.md](scenarios.md)、オブジェクト定義は [data-model.md](data-model.md)。
本体 compose は primary 1 台 + `pgduck_server` 1 台のままである。
replica を組む手順は [pg-lake-repl](../pg-lake-repl/README.md)。

公式の根拠は [How pg_lake works / Backups and replicas](https://snowflake-labs.github.io/pg_lake/concepts.html) である。
物理バックアップや streaming replica は pg_lake のカタログを持ち、Iceberg テーブルをクエリできる、とある。

---

## 1. 結論

standby で pg_lake を使い、GCS 上の Iceberg テーブルを **読むことはできる。**
公式も読み取りレプリカを想定している。推奨されないのは、standby を
**同じ Iceberg `location` への第二の書き込みノード** にすることである。

| 役割 | できること | できないこと |
| --- | --- | --- |
| primary | INSERT、flush、`VACUUM (ICEBERG)`、`pg_cron`、Iceberg DDL | — |
| standby（hot standby） | `iceberg_logs` / `all_logs` の `SELECT`。カタログが指す GCS スナップショットを読む | flush、cron の実行、Iceberg への書き込み |

書き込みは primary → GCS とカタログ更新まで行い、standby は WAL でカタログを追って同じ GCS を読む。

旧 primary を止めてから standby を昇格する（クリーンフェイルオーバー）は、同じ Iceberg `location` の書き手を交代するだけである。公式の「二系統書き」禁止には当たらない。手順は [pg-lake-repl/docs/scenarios.md](../pg-lake-repl/docs/scenarios.md) の R5。`CALL lake_table.finish_postgres_recovery();` は使わない。R5 のあとで旧 `primary-postgres` を `start` / `up -d` しても standby にはならない（同シナリオの注意）。

---

## 2. 構成図

WAL が運ぶのは Postgres 内の Heap と Iceberg カタログだけである。
Parquet と Iceberg メタデータファイルは GCS を共有する。
`pgduck_server` は Unix ソケット前提なので、**各ホストに 1 プロセス** 置く。

```mermaid
flowchart TB
  AppWrite["アプリ / psql 書き込み"]
  AppRead["アプリ / psql 読み取り"]

  subgraph primaryHost [primary]
    PrimaryPG["PostgreSQL + pg_lake + pg_cron"]
    PrimaryDuck["pgduck_server"]
    Buffer["buffer_logs Heap"]
    Catalog["iceberg_tables カタログ"]
    PrimaryPG --- Buffer
    PrimaryPG --- Catalog
    PrimaryPG <-->|"Unix socket"| PrimaryDuck
  end

  subgraph standbyHost [standby]
    StandbyPG["PostgreSQL hot standby"]
    StandbyDuck["pgduck_server"]
    ReplicaBuffer["buffer_logs 複製"]
    ReplicaCatalog["iceberg_tables 複製"]
    StandbyPG --- ReplicaBuffer
    StandbyPG --- ReplicaCatalog
    StandbyPG <-->|"Unix socket"| StandbyDuck
  end

  GCS["GCS gs://bucket/prefix"]

  AppWrite -->|"INSERT / flush"| PrimaryPG
  AppRead -->|"SELECT"| StandbyPG
  PrimaryPG -->|"WAL"| StandbyPG
  PrimaryDuck -->|"Parquet / metadata 書き込み"| GCS
  StandbyDuck -->|"同じオブジェクトを読む"| GCS
```

`all_logs`（Heap と Iceberg の `UNION ALL`）も standby で読める。
見える混合状態は、その時点まで適用された WAL と一致する。
flush のトランザクションが適用されたあと、バッファから消え Iceberg 側に出る。

---

## 3. 何が複製され、何がされないか

Iceberg はファイルを上書きしない。primary がコミットしたスナップショットを
standby のカタログが指せば、そのファイルはまだ GCS にある
（参照されなくなったファイルは既定で約 10 日残る。後述）。

```mermaid
flowchart LR
  subgraph inPostgres [PostgreSQL WAL で複製]
    Heap["buffer_logs Heap"]
    IcebergCat["Iceberg カタログ metadata_location"]
    CronJob["cron.job の定義"]
  end

  subgraph notWal [WAL に入らない]
    Files["Parquet / Iceberg metadata"]
    DuckSecret["pgduck_server の DuckDB SECRET"]
    Cache["ホストローカルのファイルキャッシュ"]
  end

  Heap --> ReplicaPG["standby の Postgres"]
  IcebergCat --> ReplicaPG
  CronJob --> ReplicaPG
  Files --> GCS["共有 GCS"]
  ReplicaPG -.->|"同じパスを指す"| GCS
```

| もの | 場所 | streaming replication |
| --- | --- | --- |
| `buffer_logs`（Heap） | Postgres | WAL で複製される |
| Iceberg カタログ（`iceberg_tables` など） | Postgres | WAL で複製される |
| `cron.job` のジョブ定義 | Postgres | WAL で複製される |
| Parquet / Iceberg メタデータファイル | GCS | **複製されない**（両系が同じオブジェクトを見る） |
| GCS 認証（ADC JSON / HMAC） | `pgduck_server` | **複製されない** |
| DuckDB ファイルキャッシュ | 各ホストの `--cache_dir` | **複製されない**（standby は最初コールド） |

カタログ更新は、ファイルを GCS に置いたあと **同じ Postgres トランザクション** でコミットされる。
WAL 上は Heap の増減とカタログ更新が一つのコミットなので、replica 遅延の分だけ古い状態が見えるだけで、
カタログだけ先に進むことはない。

---

## 4. 認証は Postgres に無い

公式どおり、Postgres 本体はオブジェクトストレージの認証を持たない。
この PoC では起動時に一度だけ `pgduck_server` 側へ入る。クエリのたびに `.env` は読まない。

```mermaid
flowchart LR
  Env["Compose env（GCS HMAC）"]
  Entrypoint["entrypoint-pgduck-server.sh"]
  DuckSecret["DuckDB CREATE SECRET"]
  PG["PostgreSQL"]

  Env --> Entrypoint
  Entrypoint --> DuckSecret
  PG -.->|"認証を保持しない"| DuckSecret
```

- 検証できた認証: `GCS_KEY_ID` と `GCS_SECRET`（GCS HMAC）。entrypoint が `/tmp` に `CREATE SECRET` を書き、
  `pgduck_server --init_file_path` が実行する
- SA JSON / ADC（`credential_chain`）は未検証（おそらく pg_lake 側の問題）。参考として残している。HMAC 未設定時のフォールバック先
- 実体は `pgduck_server` のメモリと、DuckDB のローカル DB（既定 `~/.pglake/pgduck_server.db`）

したがって primary の WAL を追っても、standby の Postgres に HMAC や SA JSON は出ない。
standby で Iceberg を読むには、**そのホストの `pgduck_server` に同じ HMAC（`GCS_KEY_ID` / `GCS_SECRET`）を置く。**

`GCS_LOCATION_PREFIX`（`pg_lake_iceberg.default_location_prefix`）は `postgresql.conf` に入る。
新規テーブルの置き場所であり、認証情報ではない。

実装は [`docker/scripts/entrypoint-pgduck-server.sh`](../docker/scripts/entrypoint-pgduck-server.sh) と
[`docker-compose.yml`](../docker-compose.yml) の `pgduck-server` サービス。

---

## 5. pg_cron は standby では走らない

ジョブ定義（`cron.job`）は Postgres にあるので複製される。スケジューラの **実行** は複製されない。

pg_cron は hot standby ではジョブを動かさず、promote されると自動で始まる。
`flush_logs_job` が primary にあっても、standby で flush は走らない。
standby 専用に `cron.unschedule` する必要はない。`unschedule` は primary への書き込みで、
WAL 経由で定義自体が消える。

failover 用には、standby にも `shared_preload_libraries` に `pg_cron` を入れておく。
入れておかないと promote 後にジョブが残っていてもスケジューラが起きない。

任意の追加:

- `cron.launch_active_jobs = off`（reload 可）。そのノードではジョブを起動しない。promote 後に `on` に戻す
- Iceberg autovacuum も書き込みなので、primary だけが行う想定にする

---

## 6. 注意点

読み取り専用レプリカとしては公式どおり可能な構成である。
Iceberg の実体を WAL で運ばなくてよいので、分析読みを standby に寄せる用途と相性が良い。
次は避ける。

### 二系統が同じ Iceberg テーブルに書く

クローンを primary として起こし、元も動いたまま同じ `location` に書くと壊れる。
公式は、そのときはコピー側で次を実行し、Iceberg テーブルを読み取り専用にする、と書いている。

```sql
CALL lake_table.finish_postgres_recovery();
```

superuser で実行する。クエリと、新しいテーブルへのコピーはできる。元のテーブルは触らない。

### replica 遅延が orphan 保持を超える

参照されなくなったファイルは `pg_lake_engine.orphaned_file_retention_period`（既定 10 日）残る。
遅延がこれを超えると、standby のカタログが指すファイルを primary の `VACUUM (ICEBERG)` が消したあと、
読みが失敗し得る。PITR も同じ理由で、戻したい地点より保持を長くする。

### standby に `pgduck_server` が無い

Postgres だけ replica にしても Iceberg の `SELECT` は `pgduck_server` に委譲する。
Unix ソケットで **同じマシン** にプロセスが要る。この PoC の Compose を複製するだけでは足りない。

### キャッシュはホストごと

`--cache_dir` はローカルディスク。standby は最初コールドで、GCS から読む。

---

## 7. 本 PoC との関係

- カタログは Postgres 内蔵（`catalog = 'postgres'`）。外部 REST Catalog は使わない
- 認証の正は `pgduck_server`。HMAC を使う場合も Postgres 表には入れない
- 本体 scenarios は single-node の読み書き・flush・View・compaction まで。replication は非目的
- replica 用 compose は [`pg-lake-repl/`](../pg-lake-repl/README.md)。primary / standby それぞれに Postgres と `pgduck_server`、同じ GCS 認証、別 GCS prefix、primary だけの cron 実行、という分担にする。クリーンフェイルオーバーは R5（旧 primary は止めたまま）

## 参考

- [How pg_lake works](https://snowflake-labs.github.io/pg_lake/concepts.html)（Backups and replicas）
- [検証シナリオ](scenarios.md)
- [データモデル](data-model.md)
- [pg_cron README](https://github.com/citusdata/pg_cron)（hot standby ではジョブを実行しない）
