-- =====================================================================
-- 01  SCHEMA: create the database and the 4 tables
-- Re-runnable: drops the tables first (children before parents).
-- =====================================================================

CREATE DATABASE IF NOT EXISTS payment_analysis;
USE payment_analysis;

DROP TABLE IF EXISTS settlements;
DROP TABLE IF EXISTS webhook_logs;
DROP TABLE IF EXISTS transactions;
DROP TABLE IF EXISTS users;

-- Customers
CREATE TABLE users (
    user_id      VARCHAR(10) PRIMARY KEY,
    city         VARCHAR(30) NOT NULL,
    signup_date  DATE        NOT NULL
);

-- Every payment attempt, including retries and duplicate charges.
-- One order (order_id) can have several attempts (txn_id).
CREATE TABLE transactions (
    txn_id          VARCHAR(10)   PRIMARY KEY,
    order_id        VARCHAR(10)   NOT NULL,
    user_id         VARCHAR(10)   NOT NULL,
    amount          DECIMAL(10,2) NOT NULL,
    payment_method  VARCHAR(15)   NOT NULL,   -- UPI, Card, NetBanking, Wallet
    gateway         VARCHAR(10)   NOT NULL,   -- GW-A, GW-B, GW-C
    bank            VARCHAR(15)   NULL,       -- NULL for wallets
    status          VARCHAR(10)   NOT NULL,   -- SUCCESS, FAILED, PENDING
    failure_reason  VARCHAR(30)   NULL,       -- only for FAILED
    attempt_no      TINYINT       NOT NULL,
    created_at      DATETIME      NOT NULL,
    FOREIGN KEY (user_id) REFERENCES users (user_id),
    INDEX idx_txn_order   (order_id),
    INDEX idx_txn_created (created_at),
    INDEX idx_txn_gateway (gateway, status)
);

-- Gateway notifications confirming each attempt's result.
-- A SUCCESS transaction with no row here = customer charged, order never confirmed.
CREATE TABLE webhook_logs (
    webhook_id         VARCHAR(10) PRIMARY KEY,
    txn_id             VARCHAR(10) NOT NULL,
    event_type         VARCHAR(30) NOT NULL,  -- payment.captured, payment.failed
    received_at        DATETIME    NOT NULL,
    delivery_attempts  TINYINT     NOT NULL,
    FOREIGN KEY (txn_id) REFERENCES transactions (txn_id),
    INDEX idx_wh_txn (txn_id)
);

-- Money paid out by the gateway to PayKart's bank (amount minus fee).
-- Expected settled_amount = transaction amount - fee.
CREATE TABLE settlements (
    settlement_id   VARCHAR(10)   PRIMARY KEY,
    txn_id          VARCHAR(10)   NOT NULL,
    gateway         VARCHAR(10)   NOT NULL,
    fee             DECIMAL(10,2) NOT NULL,
    settled_amount  DECIMAL(10,2) NOT NULL,
    settled_at      DATETIME      NOT NULL,
    utr             VARCHAR(20)   NOT NULL,   -- bank transfer reference number
    FOREIGN KEY (txn_id) REFERENCES transactions (txn_id),
    INDEX idx_st_txn (txn_id)
);
