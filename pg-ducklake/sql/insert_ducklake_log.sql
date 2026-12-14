-- DuckLake INSERT は DuckDB が計画する。nextval('seq') は
-- nextval('seq'::regclass) に展開され Catalog Error になる。
-- jsonb_build_object も DuckDB 計画に載せない。
-- 採番と JSON 生成は Postgres 側で済ませ、INSERT には bigint / json の値だけ渡す。
-- 適用は S1。S1 / S5 / measure_single_inserts から呼ぶ。解説は docs/data-model.md。

CREATE OR REPLACE FUNCTION insert_ducklake_log(p_device_id INT, p_payload JSON)
RETURNS BIGINT
LANGUAGE plpgsql
AS $$
DECLARE
    v_id BIGINT;
BEGIN
    v_id := nextval('ducklake_logs_id_seq');
    INSERT INTO ducklake_logs (id, device_id, payload)
    VALUES (v_id, p_device_id, p_payload);
    RETURN v_id;
END;
$$;

COMMENT ON FUNCTION insert_ducklake_log(INT, JSON) IS
'Assign nextval in Postgres, then INSERT one ducklake_logs row (avoids DuckDB regclass)';
