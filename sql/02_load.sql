-- =====================================================================
-- 02  LOAD: import the 4 CSVs (run 01_schema.sql first)
--
-- One-time setup for LOAD DATA LOCAL INFILE:
--   1. Run once:  SET GLOBAL local_infile = 1;
--   2. In Workbench: Database > Manage Connections > your connection >
--      Advanced tab > "Others" box, add the line:  OPT_LOCAL_INFILE=1
--      Then close and reopen the connection.
-- Error 2068 ("file request rejected") means step 2 is missing.
--
-- Parents are loaded before children because of the foreign keys.
-- Empty CSV cells become NULL through NULLIF(@var, '').
-- =====================================================================

USE payment_analysis;

LOAD DATA LOCAL INFILE 'G:/payment-failure-analysis/data/users.csv'
INTO TABLE users
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 LINES
(user_id, city, signup_date);

LOAD DATA LOCAL INFILE 'G:/payment-failure-analysis/data/transactions.csv'
INTO TABLE transactions
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 LINES
(txn_id, order_id, user_id, amount, payment_method, gateway, @bank,
 status, @failure_reason, attempt_no, created_at)
SET bank           = NULLIF(@bank, ''),
    failure_reason = NULLIF(@failure_reason, '');

LOAD DATA LOCAL INFILE 'G:/payment-failure-analysis/data/webhook_logs.csv'
INTO TABLE webhook_logs
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 LINES
(webhook_id, txn_id, event_type, received_at, delivery_attempts);

LOAD DATA LOCAL INFILE 'G:/payment-failure-analysis/data/settlements.csv'
INTO TABLE settlements
FIELDS TERMINATED BY ',' OPTIONALLY ENCLOSED BY '"'
LINES TERMINATED BY '\r\n'
IGNORE 1 LINES
(settlement_id, txn_id, gateway, fee, settled_amount, settled_at, utr);

-- Quick check: expected 8000 / 49180 / 47952 / 44623
SELECT 'users' AS table_name, COUNT(*) AS row_count FROM users
UNION ALL SELECT 'transactions', COUNT(*) FROM transactions
UNION ALL SELECT 'webhook_logs', COUNT(*) FROM webhook_logs
UNION ALL SELECT 'settlements',  COUNT(*) FROM settlements;