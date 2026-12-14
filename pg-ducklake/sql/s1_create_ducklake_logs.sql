-- S1: DuckLake のログテーブル（Heap バッファは置かない）。
-- id は Postgres シーケンス + BIGINT。列 DEFAULT は付けない。
-- BIGSERIAL は nextval('..._id_seq'::regclass) に展開され、DuckDB に
-- regclass が無い（Catalog Error: Type with name regclass does not exist）。
-- DEFAULT nextval('seq') もカタログ上は ::regclass になるので使わない。
-- INSERT 文に nextval を書くと同じエラーになる。採番は insert_ducklake_log()。
-- payload は JSON（JSONB ではない）。DuckDB に jsonb は無い。
-- 後の DELETE でシーケンスを巻き戻さない。解説は docs/data-model.md。
-- 作り直し: DROP TABLE IF EXISTS ducklake_logs; DROP SEQUENCE IF EXISTS ducklake_logs_id_seq;

CREATE SEQUENCE ducklake_logs_id_seq;

CREATE TABLE ducklake_logs (
    id BIGINT NOT NULL,
    device_id INT NOT NULL,
    payload JSON NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
) USING ducklake;

ALTER SEQUENCE ducklake_logs_id_seq OWNED BY ducklake_logs.id;
