-- flush_buffer_to_iceberg
-- buffer_logs（Heap）→ iceberg_logs のマイクロバッチ移送。
-- id は再採番せずコピーする（両側が buffer_logs_id_seq の値を共有）。
--
-- 1 呼び出し = 1 バッチ（空になるまで自分では回さない）。
-- 成功: 未ロック行を id 順に LIMIT → DELETE RETURNING → 同じ文で Iceberg INSERT。
-- 失敗: BEGIN/EXCEPTION のセーブポイントでその回だけ戻し、1s → 2s の指数バックオフ後に再試行。
-- 適用は S3（\i）。init では作られない。解説は docs/data-model.md。

CREATE OR REPLACE FUNCTION flush_buffer_to_iceberg(
    p_batch_size INT DEFAULT 10000,
    p_max_retries INT DEFAULT 3
)
RETURNS INT
LANGUAGE plpgsql
AS $$
DECLARE
    v_retry_count INT := 0;
    v_processed_count INT := 0;
    v_success BOOLEAN := FALSE;
BEGIN
    -- 0 / NULL を黙って 0 件成功にしない
    IF p_batch_size IS NULL OR p_batch_size <= 0 THEN
        RAISE EXCEPTION 'p_batch_size must be a positive integer';
    END IF;
    IF p_max_retries IS NULL OR p_max_retries <= 0 THEN
        RAISE EXCEPTION 'p_max_retries must be a positive integer';
    END IF;

    WHILE v_retry_count < p_max_retries AND NOT v_success LOOP
        BEGIN
            -- 選ぶ → 消す → 書く、を 1 ステートメントにまとめる。
            -- EXCEPTION 時はこのブロック（セーブポイント）だけ取り消される。
            WITH target_rows AS (
                -- 古い id から FIFO。他セッションのロック行は待たず飛ばす（S6）
                SELECT id
                FROM buffer_logs
                ORDER BY id ASC
                LIMIT p_batch_size
                FOR UPDATE SKIP LOCKED
            ),
            deleted_rows AS (
                -- ロックできた行だけ削除し、列をそのまま返す
                DELETE FROM buffer_logs
                WHERE id IN (SELECT id FROM target_rows)
                RETURNING id, device_id, payload, created_at
            )
            -- nextval しない。バッファの id を Iceberg にコピーする
            INSERT INTO iceberg_logs (id, device_id, payload, created_at)
            SELECT id, device_id, payload, created_at
            FROM deleted_rows;

            GET DIAGNOSTICS v_processed_count = ROW_COUNT;
            v_success := TRUE;

        EXCEPTION
            WHEN OTHERS THEN
                -- GCS / DuckDB 側の失敗を含む。この回の DELETE/INSERT は取消済み
                v_retry_count := v_retry_count + 1;

                RAISE WARNING
                    'flush_buffer_to_iceberg failed (attempt %/%): % - %',
                    v_retry_count, p_max_retries, SQLSTATE, SQLERRM;

                IF v_retry_count < p_max_retries THEN
                    -- 1s, 2s, ...（2^(試行-1)）
                    PERFORM pg_sleep(POWER(2, v_retry_count - 1));
                ELSE
                    RAISE EXCEPTION
                        'flush_buffer_to_iceberg exceeded retry limit; rolled back. detail: %',
                        SQLERRM;
                END IF;
        END;
    END LOOP;

    -- 空バッファなら 0。呼び出し側（cron 含む）はこれを件数として使う
    RETURN v_processed_count;
END;
$$;

COMMENT ON FUNCTION flush_buffer_to_iceberg(INT, INT) IS
'Micro-batch move from buffer_logs to iceberg_logs with SKIP LOCKED and retry/backoff';
