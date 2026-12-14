-- =====================================================================
-- 03  DATA QUALITY CHECKS
-- Run before analysis to confirm the data can be trusted.
-- Checks that look for problems should return 0.
-- =====================================================================

USE payment_analysis;

-- 1. Transactions per status
SELECT status, COUNT(*) AS txn_count
FROM transactions
GROUP BY status;
-- Result: SUCCESS 45,113 (91.7%) | FAILED 3,817 (7.8%) | PENDING 250 (0.5%)
-- Note: 250 attempts are stuck in PENDING with no final result; flag for follow-up with gateways.

-- 2. Date range
SELECT MIN(created_at) AS first_txn, MAX(created_at) AS last_txn
FROM transactions;
-- Result: 2026-01-01 00:00:42 to 2026-06-30 23:52:52. OK (6 months).

-- 3. Amount range, and any zero or negative amounts
SELECT MIN(amount)      AS min_amount,
       MAX(amount)      AS max_amount,
       AVG(amount)      AS avg_amount,
       SUM(amount <= 0) AS bad_amounts
FROM transactions;
-- Result: min 49, max 31,738, avg 1,198.54, bad_amounts 0. OK.

-- 4. FAILED rows must have a failure_reason; other rows must not
SELECT COUNT(*) AS bad_rows
FROM transactions
WHERE (status = 'FAILED' AND failure_reason IS NULL)
   OR (status <> 'FAILED' AND failure_reason IS NOT NULL);
-- Result: 0. OK.

-- 5. bank must be NULL only for Wallet payments
SELECT payment_method,
       SUM(bank IS NULL)     AS null_bank,
       SUM(bank IS NOT NULL) AS has_bank
FROM transactions
GROUP BY payment_method;
-- Result: Wallet 4,794 NULL / 0 with bank; UPI, Card, NetBanking all have a bank. OK.

-- 6. Settlements must belong only to SUCCESS transactions
SELECT COUNT(*) AS bad_settlements
FROM settlements s
JOIN transactions t ON t.txn_id = s.txn_id
WHERE t.status <> 'SUCCESS';
-- Result: 0. OK.

-- 7. Webhook event_type must match the transaction status
SELECT COUNT(*) AS mismatches
FROM webhook_logs w
JOIN transactions t ON t.txn_id = w.txn_id
WHERE (w.event_type = 'payment.captured' AND t.status <> 'SUCCESS')
   OR (w.event_type = 'payment.failed'   AND t.status <> 'FAILED');
-- Result: 0. OK.
