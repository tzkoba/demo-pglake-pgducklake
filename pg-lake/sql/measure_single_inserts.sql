-- measure_single_inserts
-- buffer_logs または iceberg_logs へ 1 件ずつ INSERT し、INSERT だけを測る。
-- sleep は行間の間隔用で平均に入れない。payload は行ごとに異なる約 50 バイト。
-- Iceberg の id は buffer_logs_id_seq（同じ BIGSERIAL）。適用は S2 / S2b。
-- 解説は docs/data-model.md。

CREATE OR REPLACE FUNCTION measure_single_inserts(
    p_target TEXT,
    p_n INT DEFAULT 100,
    p_sleep_seconds NUMERIC DEFAULT 1
)
RETURNS TABLE (
    target TEXT,
    n INT,
    avg_ms NUMERIC,
    min_ms NUMERIC,
    max_ms NUMERIC,
    total_insert_ms NUMERIC
)
LANGUAGE plpgsql
AS $$
DECLARE
    i INT;
    t0 TIMESTAMPTZ;
    t1 TIMESTAMPTZ;
    elapsed_ms NUMERIC;
    total_ms NUMERIC := 0;
    min_elapsed NUMERIC;
    max_elapsed NUMERIC := 0;
    payload JSONB;
    v_target TEXT;
    v_id_seq TEXT;
BEGIN
    v_target := lower(btrim(p_target));
    IF v_target NOT IN ('buffer', 'iceberg') THEN
        RAISE EXCEPTION 'p_target must be buffer or iceberg';
    END IF;
    IF p_n IS NULL OR p_n <= 0 THEN
        RAISE EXCEPTION 'p_n must be a positive integer';
    END IF;
    IF p_sleep_seconds IS NULL OR p_sleep_seconds < 0 THEN
        RAISE EXCEPTION 'p_sleep_seconds must be >= 0';
    END IF;

    -- Iceberg 直書きも同じシーケンスから id を採る。S1 の buffer_logs が先
    v_id_seq := pg_get_serial_sequence('buffer_logs', 'id');
    IF v_id_seq IS NULL THEN
        RAISE EXCEPTION 'buffer_logs.id sequence not found; create buffer_logs first';
    END IF;

    FOR i IN 1..p_n LOOP
        -- 行ごとに変える（同一 JSON だと Parquet 圧縮が甘く見積もられる）
        payload := jsonb_build_object(
            'u', gen_random_uuid()::text,
            'r', substr(md5(random()::text || i::text), 1, 8)
        );

        -- now() はトランザクション開始時刻。1 件ごとの実時間は clock_timestamp()
        t0 := clock_timestamp();
        IF v_target = 'buffer' THEN
            -- id / created_at はデフォルト（BIGSERIAL / NOW()）
            INSERT INTO buffer_logs (device_id, payload)
            VALUES (i, payload);
        ELSE
            -- Iceberg に DEFAULT が無いので id と created_at を明示する
            INSERT INTO iceberg_logs (id, device_id, payload, created_at)
            VALUES (nextval(v_id_seq), i, payload, clock_timestamp());
        END IF;
        t1 := clock_timestamp();

        elapsed_ms := EXTRACT(EPOCH FROM (t1 - t0)) * 1000;
        total_ms := total_ms + elapsed_ms;
        IF min_elapsed IS NULL OR elapsed_ms < min_elapsed THEN
            min_elapsed := elapsed_ms;
        END IF;
        IF elapsed_ms > max_elapsed THEN
            max_elapsed := elapsed_ms;
        END IF;

        -- 最後の行は待たない。sleep は total_ms に足さない
        IF i < p_n AND p_sleep_seconds > 0 THEN
            PERFORM pg_sleep(p_sleep_seconds);
        END IF;
    END LOOP;

    target := v_target;
    n := p_n;
    avg_ms := round(total_ms / p_n, 3);
    min_ms := round(min_elapsed, 3);
    max_ms := round(max_elapsed, 3);
    total_insert_ms := round(total_ms, 3);

    RAISE NOTICE 'target=%, n=%, avg_ms=%, min_ms=%, max_ms=%, total_insert_ms=% (sleep excluded)',
        target, n, avg_ms, min_ms, max_ms, total_insert_ms;

    RETURN NEXT;
END;
$$;

COMMENT ON FUNCTION measure_single_inserts(TEXT, INT, NUMERIC) IS
'Insert N rows one-by-one into buffer or iceberg (shared BIGSERIAL sequence) and return INSERT latency stats (sleep excluded)';
