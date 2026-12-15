-- =====================================================================
-- 05  VIEW: v_txn_enriched, the single clean table Power BI connects to
-- One row per transaction (all statuses), with the Q1-Q3 logic turned into
-- columns and 1/0 flags, so Power BI only needs to SUM / COUNT them.
-- =====================================================================

USE payment_analysis;

CREATE OR REPLACE VIEW v_txn_enriched AS
WITH ranked AS (
    -- Number each order's charges per status, oldest first.
    -- For SUCCESS rows, rn > 1 = an extra (duplicate) charge (same logic as Q2c).
    SELECT t.*,
           ROW_NUMBER() OVER (PARTITION BY t.order_id, t.status
                              ORDER BY t.created_at, t.txn_id) AS rn
    FROM transactions t
)
SELECT r.txn_id,
       r.order_id,
       r.user_id,
       u.city,
       r.amount,
       r.payment_method,
       r.gateway,
       r.bank,
       r.status,
       r.failure_reason,
       r.attempt_no,
       r.created_at,

       -- Time
       DATE(r.created_at)                                  AS txn_date,
       HOUR(r.created_at)                                  AS txn_hour,
       CASE WHEN HOUR(r.created_at) IN (20, 21) THEN 'Peak 8-10pm'
            ELSE 'Off-peak' END                            AS time_slot,

       -- Q2: duplicate charge flag
       (r.status = 'SUCCESS' AND r.rn > 1)                 AS is_duplicate,

       -- Q3: reconciliation flags
       (w.txn_id IS NOT NULL)                              AS has_webhook,
       (s.txn_id IS NOT NULL)                              AS has_settlement,
       s.fee,
       s.settled_amount,
       CASE WHEN s.settled_amount < r.amount - s.fee - 1
            THEN 1 ELSE 0 END                              AS is_short_paid,
       CASE WHEN s.settled_amount < r.amount - s.fee - 1
            THEN (r.amount - s.fee) - s.settled_amount
            ELSE 0 END                                     AS shortfall
FROM ranked r
JOIN users u             ON u.user_id = r.user_id
LEFT JOIN webhook_logs w ON w.txn_id  = r.txn_id
LEFT JOIN settlements s  ON s.txn_id  = r.txn_id;

-- Checks (expected values come from 03 and 04):
SELECT COUNT(*)            AS total_rows,        -- 49,180
       SUM(is_duplicate)   AS duplicates,        -- 445
       SUM(has_settlement) AS settled,           -- 44,623
       SUM(is_short_paid)  AS short_paid,        -- 223
       SUM(shortfall)      AS total_shortfall    -- 47,017.66
FROM v_txn_enriched;
