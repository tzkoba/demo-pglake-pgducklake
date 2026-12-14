-- measure_single_inserts
-- ducklake_logs へ 1 件ずつ INSERT し、INSERT だけを測る。
-- sleep は行間の間隔用で平均に入れない。payload は行ごとに異なる約 50 バイト。
-- inlining の ON/OFF は関数内では切り替えない（シナリオの set_option）。
-- id は insert_ducklake_log() が Postgres 側で nextval してから INSERT する。
-- INSERT 文に nextval を書くと DuckDB が ::regclass を見て失敗する。適用は S2 / S2b。

CREATE OR REPLACE FUNCTION measure_single_inserts(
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
    payload JSON;
BEGIN
    IF p_n IS NULL OR p_n <= 0 THEN
        RAISE EXCEPTION 'p_n must be a positive integer';
    END IF;
    IF p_sleep_seconds IS NULL OR p_sleep_seconds < 0 THEN
        RAISE EXCEPTION 'p_sleep_seconds must be >= 0';
    END IF;
    -- S1 の CREATE と insert_ducklake_log が先。経路は set_option 済みであること
    IF to_regclass('ducklake_logs') IS NULL THEN
        RAISE EXCEPTION 'ducklake_logs not found; run sql/s1_create_ducklake_logs.sql first';
    END IF;
    IF to_regprocedure('insert_ducklake_log(integer, json)') IS NULL THEN
        RAISE EXCEPTION 'insert_ducklake_log not found; run sql/insert_ducklake_log.sql first';
    END IF;

    FOR i IN 1..p_n LOOP
        -- 行ごとに変える（同一 JSON だと Parquet 圧縮が甘く見積もられる）
        payload := jsonb_build_object(
            'u', gen_random_uuid()::text,
            'r', substr(md5(random()::text || i::text), 1, 8)
        )::json;

        -- now() はトランザクション開始時刻。1 件ごとの実時間は clock_timestamp()
        t0 := clock_timestamp();
        -- 採番は関数内の Postgres 代入。DuckLake INSERT には bigint / json だけ渡す
        PERFORM insert_ducklake_log(i, payload);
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

    target := 'ducklake';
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

COMMENT ON FUNCTION measure_single_inserts(INT, NUMERIC) IS
'Insert N rows one-by-one into ducklake_logs and return INSERT latency stats (sleep excluded)';
