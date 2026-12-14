-- =====================================================================
-- 04  ANALYSIS: where is PayKart losing money, and why?
-- Q1 Payment failures | Q2 Duplicate charges | Q3 Reconciliation leaks
-- =====================================================================

USE payment_analysis;

-- =====================================================================
-- Q1. Where and why do payments fail?
-- =====================================================================

-- 1a. Failure rate by gateway
SELECT gateway,
       COUNT(*)                                          AS total_attempts,
       SUM(status = 'FAILED')                            AS failed,
       ROUND(100 * SUM(status = 'FAILED') / COUNT(*), 1) AS failure_percent
FROM transactions
GROUP BY gateway
ORDER BY failure_percent DESC;

-- 1b. Failure rate by gateway and hour (hours with < 200 attempts excluded as noise)
SELECT gateway,
       HOUR(created_at)                                  AS txn_hour,
       COUNT(*)                                          AS total_attempts,
       SUM(status = 'FAILED')                            AS failed,
       ROUND(100 * SUM(status = 'FAILED') / COUNT(*), 1) AS failure_percent
FROM transactions
GROUP BY gateway, txn_hour
HAVING COUNT(*) >= 200
ORDER BY failure_percent DESC;

-- 1c. GW-B: peak (8-10pm) vs off-peak
SELECT CASE WHEN HOUR(created_at) IN (20, 21) THEN 'Peak 8-10pm'
            ELSE 'Off-peak' END                          AS time_band,
       COUNT(*)                                          AS total_attempts,
       SUM(status = 'FAILED')                            AS failed,
       ROUND(100 * SUM(status = 'FAILED') / COUNT(*), 1) AS failure_percent
FROM transactions
WHERE gateway = 'GW-B'
GROUP BY time_band;

-- 1d. UPI failure rate by bank
SELECT bank,
       COUNT(*)                                          AS total_attempts,
       SUM(status = 'FAILED')                            AS failed,
       ROUND(100 * SUM(status = 'FAILED') / COUNT(*), 1) AS failure_percent
FROM transactions
WHERE payment_method = 'UPI'
GROUP BY bank
ORDER BY failure_percent DESC;

-- 1e. Failure rate by payment method
SELECT payment_method,
       COUNT(*)                                          AS total_attempts,
       SUM(status = 'FAILED')                            AS failed,
       ROUND(100 * SUM(status = 'FAILED') / COUNT(*), 1) AS failure_percent
FROM transactions
GROUP BY payment_method
ORDER BY failure_percent DESC;

-- 1f. Failure reasons: overall
SELECT failure_reason,
       COUNT(*)                                          AS total_failures,
       ROUND(100 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)  AS share_percent
FROM transactions
WHERE status = 'FAILED'
GROUP BY failure_reason
ORDER BY total_failures DESC;

-- 1g. Failure reasons: GW-B at peak
SELECT failure_reason,
       COUNT(*)                                          AS total_failures,
       ROUND(100 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)  AS share_percent
FROM transactions
WHERE status = 'FAILED'
  AND gateway = 'GW-B'
  AND HOUR(created_at) IN (20, 21)
GROUP BY failure_reason
ORDER BY total_failures DESC;

-- 1h. Failure reasons: Bank C UPI
SELECT failure_reason,
       COUNT(*)                                          AS total_failures,
       ROUND(100 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)  AS share_percent
FROM transactions
WHERE status = 'FAILED'
  AND bank = 'Bank C'
  AND payment_method = 'UPI'
GROUP BY failure_reason
ORDER BY total_failures DESC;

-- Q1 findings:
-- GW-B fails 19.8% at 8-10pm vs 7.0% off-peak (~454 extra failures); GW-A/GW-C stay ~6-7% at the same hours.
-- 74.4% of GW-B peak failures are GATEWAY_TIMEOUT -> capacity problem at peak load.
-- GW-B = 36% of attempts but 44% of failures.
-- Bank C UPI fails 15.2% vs 6.8-7.1% for other banks (~460 extra); 56.4% are BANK_SERVER_DOWN,
-- and all 484 BANK_SERVER_DOWN failures come from Bank C UPI.
-- Fix: route peak traffic away from GW-B; nudge Bank C UPI users to another method + escalate to the bank.

-- =====================================================================
-- Q2. Duplicate charges: which orders were charged more than once?
-- =====================================================================

-- 2a. Orders with more than one successful charge
SELECT order_id,
       user_id,
       gateway,
       COUNT(*)    AS success_count,
       MAX(amount) AS order_amount,
       SUM(amount) AS total_charged
FROM transactions
WHERE status = 'SUCCESS'
GROUP BY order_id, user_id, gateway
HAVING COUNT(*) > 1
ORDER BY total_charged DESC;

-- 2b. Total impact: orders affected and refund due
WITH dup_orders AS (
    SELECT order_id,
           user_id,
           gateway,
           COUNT(*)    AS success_count,
           MAX(amount) AS order_amount,
           SUM(amount) AS total_charged
    FROM transactions
    WHERE status = 'SUCCESS'
    GROUP BY order_id, user_id, gateway
    HAVING COUNT(*) > 1
)
SELECT COUNT(*)                          AS duplicate_orders,
       SUM(success_count - 1)            AS extra_charges,
       SUM(total_charged - order_amount) AS refund_due
FROM dup_orders;

-- 2c. Where duplicates happen: gateway x time slot (rn > 1 = extra charge)
WITH ranked AS (
    SELECT order_id,
           gateway,
           created_at,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY created_at) AS rn
    FROM transactions
    WHERE status = 'SUCCESS'
)
SELECT gateway,
       CASE WHEN HOUR(created_at) IN (20, 21) THEN 'Peak 8-10pm'
            ELSE 'Off-peak' END                                AS time_slot,
       COUNT(DISTINCT order_id)                                AS paid_orders,
       SUM(rn > 1)                                             AS duplicate_charges,
       ROUND(100 * SUM(rn > 1) / COUNT(DISTINCT order_id), 2)  AS duplicate_rate_pct
FROM ranked
GROUP BY gateway, time_slot
ORDER BY duplicate_rate_pct DESC;

-- Q2 findings:
-- 445 orders charged twice -> Rs 5.31 lakh must be refunded (every duplicate = exactly 1 extra charge).
-- GW-B at 8-10pm: 4.31% duplicate rate vs 0.74-0.90% for all other gateway/time slots (~5-6x).
-- GW-B peak = ~6% of paid orders but 26% of duplicates; GW-B off-peak is normal (0.74%).
-- Same root cause as Q1: GW-B overloads at peak.
-- Fix: route peak traffic away from GW-B + idempotency keys so a retry can't charge twice.

-- =====================================================================
-- Q3. Reconciliation: charged -> webhook -> settlement. Where does it break?
-- Pre-checks (expect 0 rows) so the LEFT JOINs below don't multiply rows:
--   SELECT txn_id FROM webhook_logs GROUP BY txn_id HAVING COUNT(*) > 1;
--   SELECT txn_id FROM settlements  GROUP BY txn_id HAVING COUNT(*) > 1;
-- =====================================================================

-- 3a. Successful payments with no webhook (customer charged, order unconfirmed)
SELECT t.gateway,
       COUNT(*)                                                 AS paid_txns,
       SUM(w.txn_id IS NULL)                                    AS missing_webhook,
       ROUND(100 * SUM(w.txn_id IS NULL) / COUNT(*), 2)         AS missing_pct,
       SUM(CASE WHEN w.txn_id IS NULL THEN t.amount ELSE 0 END) AS amount_unconfirmed
FROM transactions t
LEFT JOIN webhook_logs w ON t.txn_id = w.txn_id
WHERE t.status = 'SUCCESS'
GROUP BY t.gateway
ORDER BY missing_pct DESC;

-- 3b. Successful payments never settled (money never reached PayKart)
SELECT t.gateway,
       COUNT(*)                                                 AS paid_txns,
       SUM(s.txn_id IS NULL)                                    AS missing_settlement,
       ROUND(100 * SUM(s.txn_id IS NULL) / COUNT(*), 2)         AS missing_pct,
       SUM(CASE WHEN s.txn_id IS NULL THEN t.amount ELSE 0 END) AS amount_not_settled
FROM transactions t
LEFT JOIN settlements s ON t.txn_id = s.txn_id
WHERE t.status = 'SUCCESS'
GROUP BY t.gateway
ORDER BY missing_pct DESC;

-- 3c. Short-paid settlements (settled < amount - fee, Rs 1 rounding tolerance)
SELECT t.gateway,
       COUNT(*)                                                         AS settled_txns,
       SUM(s.settled_amount < t.amount - s.fee - 1)                     AS short_paid,
       ROUND(100 * SUM(s.settled_amount < t.amount - s.fee - 1) / COUNT(*), 2) AS short_pct,
       SUM(CASE WHEN s.settled_amount < t.amount - s.fee - 1
                THEN (t.amount - s.fee) - s.settled_amount
                ELSE 0 END)                                             AS total_shortfall
FROM transactions t
JOIN settlements s ON t.txn_id = s.txn_id
WHERE t.status = 'SUCCESS'
GROUP BY t.gateway
ORDER BY short_pct DESC;

-- 3d. Leakage summary: all money leaks in one table
WITH ranked AS (
    SELECT txn_id,
           amount,
           ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY created_at) AS rn
    FROM transactions
    WHERE status = 'SUCCESS'
),
leaks AS (
    SELECT 'Duplicate charges (refund due)' AS issue,
           COUNT(*)    AS txn_count,
           SUM(amount) AS amount
    FROM ranked
    WHERE rn > 1

    UNION ALL

    SELECT 'Unconfirmed - no webhook', COUNT(*), SUM(t.amount)
    FROM transactions t
    LEFT JOIN webhook_logs w ON t.txn_id = w.txn_id
    WHERE t.status = 'SUCCESS' AND w.txn_id IS NULL

    UNION ALL

    SELECT 'Unsettled - money not received', COUNT(*), SUM(t.amount)
    FROM transactions t
    LEFT JOIN settlements s ON t.txn_id = s.txn_id
    WHERE t.status = 'SUCCESS' AND s.txn_id IS NULL

    UNION ALL

    SELECT 'Short-paid settlements', COUNT(*), SUM((t.amount - s.fee) - s.settled_amount)
    FROM transactions t
    JOIN settlements s ON t.txn_id = s.txn_id
    WHERE t.status = 'SUCCESS'
      AND s.settled_amount < t.amount - s.fee - 1
)
SELECT issue, txn_count, amount
FROM leaks
ORDER BY amount DESC;

-- Q3 findings:
-- 3a: 870 payments (Rs 9.89L) never got a webhook; GW-C 4.70% vs ~1% (25% of paid txns, 61% of missing).
-- 3b: 490 payments (Rs 6.00L) never settled; GW-B 2.12% vs ~0.5% (35% of paid txns, 68% of unsettled).
-- 3c: 223 settlements short-paid (Rs 47,018); even across gateways (0.43-0.55%) -> process gap.
--     Check: settled_txns + missing_settlement = paid_txns for every gateway.
-- 3d: leak types can overlap, so amounts are not strictly additive; "unconfirmed" is at risk, not lost.
-- Priority: 1) GW-B peak routing + idempotency  2) GW-C webhook polling job
--           3) daily settlement reconciliation including amount check
