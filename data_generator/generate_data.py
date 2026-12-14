"""
Generate synthetic payment data for PayKart (Jan-Jun 2026).

Creates 4 CSV files in ../data:
    users.csv, transactions.csv, webhook_logs.csv, settlements.csv

The data is random but "planted" with known business problems, so the SQL
analysis has real findings to discover:
    1. Gateway GW-B fails far more often at the 8-10 pm peak.
    2. Bank C's UPI payments fail more than other banks.
    3. Some orders are charged twice (duplicate charges), mostly on GW-B at peak.
    4. Some successful payments never get a webhook (order not confirmed), mostly on GW-C.
    5. Some successful payments are never settled, or settled short.
    6. Customers who fail twice in a row usually give up.

A fixed SEED makes every run produce exactly the same data.
"""

from datetime import datetime, timedelta
from pathlib import Path

import numpy as np
import pandas as pd

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
SEED = 42
N_USERS = 8_000
N_ORDERS = 46_000                     # each order has 1+ payment attempts
START_DATE = datetime(2026, 1, 1)
N_DAYS = 181                          # 1 Jan - 30 Jun 2026
OUT_DIR = Path(__file__).resolve().parent.parent / "data"

GATEWAYS = ["GW-A", "GW-B", "GW-C"]
GATEWAY_SHARE = [0.40, 0.35, 0.25]

METHODS = ["UPI", "Card", "NetBanking", "Wallet"]
METHOD_SHARE = [0.55, 0.25, 0.10, 0.10]

BANKS = ["Bank A", "Bank B", "Bank C", "Bank D", "Bank E"]
BANK_SHARE = [0.28, 0.24, 0.20, 0.16, 0.12]

CITIES = ["Mumbai", "Delhi", "Bengaluru", "Hyderabad", "Pune",
          "Chennai", "Kolkata", "Ahmedabad", "Jaipur", "Indore"]
CITY_SHARE = [0.16, 0.15, 0.14, 0.10, 0.09, 0.09, 0.08, 0.07, 0.06, 0.06]

# How likely an order is placed in each hour of the day (0 = midnight).
# Evening (7-10 pm) is the busiest time.
HOUR_WEIGHTS = [1, 0.5, 0.3, 0.2, 0.2, 0.3, 0.8, 1.5, 2.5, 3.5, 4, 4.5,
                5, 5, 4.5, 4, 4, 4.5, 5.5, 6.5, 7.5, 7.5, 5, 2.5]

# --- Planted problems -------------------------------------------------------
BASE_FAIL_RATE = 0.06                 # normal failure rate per attempt
PEAK_HOURS = {20, 21}                 # 8-10 pm
GWB_PEAK_FAIL_RATE = 0.20             # problem 1
WEAK_BANK = "Bank C"
WEAK_BANK_UPI_FAIL_RATE = 0.15        # problem 2
PENDING_RATE = 0.005                  # attempts stuck with no final result

RETRY_AFTER_1ST_FAIL = 0.75           # chance the customer tries again
RETRY_AFTER_2ND_FAIL = 0.30           # problem 6: most give up after 2 failures
MAX_ATTEMPTS = 3

DUPLICATE_RATE = 0.008                # problem 3: normal duplicate-charge rate
DUPLICATE_RATE_GWB_PEAK = 0.04        # much higher on GW-B at peak (timeouts)

WEBHOOK_MISSING_RATE = {"GW-A": 0.01, "GW-B": 0.01, "GW-C": 0.05}   # problem 4
FAILED_WEBHOOK_MISSING_RATE = 0.03

SETTLEMENT_MISSING_RATE = {"GW-A": 0.005, "GW-B": 0.02, "GW-C": 0.005}  # problem 5
SHORT_SETTLEMENT_RATE = 0.005
GATEWAY_FEE_RATE = {"GW-A": 0.018, "GW-B": 0.019, "GW-C": 0.020}
SETTLEMENT_DELAY_DAYS = {"GW-A": 1, "GW-B": 2, "GW-C": 1}           # T+1 / T+2

GENERIC_FAIL_REASONS = ["INSUFFICIENT_FUNDS", "USER_CANCELLED", "INCORRECT_PIN",
                        "BANK_DECLINE", "GATEWAY_TIMEOUT"]
GENERIC_FAIL_WEIGHTS = [0.30, 0.25, 0.15, 0.15, 0.15]

rng = np.random.default_rng(SEED)


def fmt(ts):
    """Format a datetime the way MySQL expects."""
    return ts.strftime("%Y-%m-%d %H:%M:%S")


# ---------------------------------------------------------------------------
# 1. Users
# ---------------------------------------------------------------------------
user_ids = [f"U{i:05d}" for i in range(1, N_USERS + 1)]
signup_offsets = rng.integers(0, 730, N_USERS)            # signed up in 2024-2025
users = pd.DataFrame({
    "user_id": user_ids,
    "city": rng.choice(CITIES, N_USERS, p=CITY_SHARE),
    "signup_date": [(datetime(2024, 1, 1) + timedelta(days=int(d))).strftime("%Y-%m-%d")
                    for d in signup_offsets],
})

# Some customers shop much more often than others.
user_activity = rng.gamma(0.8, 1.0, N_USERS)
user_activity /= user_activity.sum()

# ---------------------------------------------------------------------------
# 2. Orders (one row per checkout, before any payment attempt)
# ---------------------------------------------------------------------------
hour_p = np.array(HOUR_WEIGHTS) / sum(HOUR_WEIGHTS)
order_times = [
    START_DATE + timedelta(days=int(d), hours=int(h), minutes=int(m), seconds=int(s))
    for d, h, m, s in zip(rng.integers(0, N_DAYS, N_ORDERS),
                          rng.choice(24, N_ORDERS, p=hour_p),
                          rng.integers(0, 60, N_ORDERS),
                          rng.integers(0, 60, N_ORDERS))
]
orders = pd.DataFrame({
    "created_at": order_times,
    "user_id": rng.choice(user_ids, N_ORDERS, p=user_activity),
    # Order values: most are a few hundred rupees, a few are large.
    "amount": np.clip(np.round(rng.lognormal(np.log(800), 0.9, N_ORDERS)), 49, 50_000).astype(int),
    "payment_method": rng.choice(METHODS, N_ORDERS, p=METHOD_SHARE),
    "gateway": rng.choice(GATEWAYS, N_ORDERS, p=GATEWAY_SHARE),
    "bank": rng.choice(BANKS, N_ORDERS, p=BANK_SHARE),
}).sort_values("created_at", ignore_index=True)
orders["order_id"] = [f"O{i:06d}" for i in range(1, N_ORDERS + 1)]
orders.loc[orders["payment_method"] == "Wallet", "bank"] = None   # wallets have no bank


# ---------------------------------------------------------------------------
# 3. Payment attempts (transactions)
# ---------------------------------------------------------------------------
def failure_rate(gateway, method, bank, hour):
    rate = BASE_FAIL_RATE
    if gateway == "GW-B" and hour in PEAK_HOURS:
        rate = GWB_PEAK_FAIL_RATE
    if method == "UPI" and bank == WEAK_BANK:
        rate = max(rate, WEAK_BANK_UPI_FAIL_RATE)
    return rate


def failure_reason(gateway, method, bank, hour):
    # Extra failures caused by a planted problem get that problem's reason.
    if gateway == "GW-B" and hour in PEAK_HOURS and rng.random() < 0.7:
        return "GATEWAY_TIMEOUT"
    if method == "UPI" and bank == WEAK_BANK and rng.random() < 0.6:
        return "BANK_SERVER_DOWN"
    return rng.choice(GENERIC_FAIL_REASONS, p=GENERIC_FAIL_WEIGHTS)


attempts = []
for o in orders.itertuples(index=False):
    ts, attempt_no = o.created_at, 1
    while True:
        hour = ts.hour
        roll = rng.random()
        fail_rate = failure_rate(o.gateway, o.payment_method, o.bank, hour)
        if roll < PENDING_RATE:
            status, reason = "PENDING", None
        elif roll < PENDING_RATE + fail_rate:
            status, reason = "FAILED", failure_reason(o.gateway, o.payment_method, o.bank, hour)
        else:
            status, reason = "SUCCESS", None

        attempts.append([o.order_id, o.user_id, o.amount, o.payment_method, o.gateway,
                         o.bank, status, reason, attempt_no, ts])

        if status == "SUCCESS":
            # Duplicate charge: the same order is charged again a few seconds later.
            dup_rate = (DUPLICATE_RATE_GWB_PEAK
                        if o.gateway == "GW-B" and hour in PEAK_HOURS else DUPLICATE_RATE)
            if rng.random() < dup_rate:
                dup_ts = ts + timedelta(seconds=int(rng.integers(20, 180)))
                attempts.append([o.order_id, o.user_id, o.amount, o.payment_method, o.gateway,
                                 o.bank, "SUCCESS", None, attempt_no + 1, dup_ts])
            break
        if status == "PENDING":
            break

        # Failed: does the customer try again?
        retry_chance = {1: RETRY_AFTER_1ST_FAIL, 2: RETRY_AFTER_2ND_FAIL}.get(attempt_no, 0)
        if attempt_no >= MAX_ATTEMPTS or rng.random() >= retry_chance:
            break
        attempt_no += 1
        ts += timedelta(seconds=int(rng.integers(30, 300)))

transactions = pd.DataFrame(attempts, columns=[
    "order_id", "user_id", "amount", "payment_method", "gateway", "bank",
    "status", "failure_reason", "attempt_no", "created_at"])
transactions = transactions.sort_values("created_at", ignore_index=True)
transactions.insert(0, "txn_id", [f"T{i:07d}" for i in range(1, len(transactions) + 1)])

# ---------------------------------------------------------------------------
# 4. Webhook logs (gateway tells PayKart the result of each attempt)
# ---------------------------------------------------------------------------
webhooks = []
for t in transactions.itertuples(index=False):
    if t.status == "PENDING":
        continue
    missing_rate = (WEBHOOK_MISSING_RATE[t.gateway] if t.status == "SUCCESS"
                    else FAILED_WEBHOOK_MISSING_RATE)
    if rng.random() < missing_rate:
        continue                                   # webhook never arrived
    tries = int(rng.choice([1, 2, 3], p=[0.90, 0.07, 0.03]))
    delay = int(rng.integers(2, 40)) + (tries - 1) * int(rng.integers(60, 600))
    webhooks.append([t.txn_id,
                     "payment.captured" if t.status == "SUCCESS" else "payment.failed",
                     t.created_at + timedelta(seconds=delay), tries])

webhook_logs = pd.DataFrame(webhooks, columns=["txn_id", "event_type", "received_at",
                                               "delivery_attempts"])
webhook_logs = webhook_logs.sort_values("received_at", ignore_index=True)
webhook_logs.insert(0, "webhook_id", [f"W{i:07d}" for i in range(1, len(webhook_logs) + 1)])

# ---------------------------------------------------------------------------
# 5. Settlements (gateway pays PayKart, minus its fee, T+1 or T+2 days later)
# ---------------------------------------------------------------------------
settles = []
for t in transactions[transactions["status"] == "SUCCESS"].itertuples(index=False):
    if rng.random() < SETTLEMENT_MISSING_RATE[t.gateway]:
        continue                                   # money never arrived
    fee = round(t.amount * GATEWAY_FEE_RATE[t.gateway], 2)
    settled = round(t.amount - fee, 2)
    if rng.random() < SHORT_SETTLEMENT_RATE:
        settled = round(settled * rng.uniform(0.70, 0.95), 2)    # paid less than due
    settle_day = t.created_at.date() + timedelta(days=SETTLEMENT_DELAY_DAYS[t.gateway])
    settled_at = datetime.combine(settle_day, datetime.min.time()) + timedelta(
        hours=10, minutes=int(rng.integers(0, 240)))
    settles.append([t.txn_id, t.gateway, fee, settled, settled_at,
                    f"UTR{rng.integers(10**11, 10**12)}"])

settlements = pd.DataFrame(settles, columns=["txn_id", "gateway", "fee", "settled_amount",
                                             "settled_at", "utr"])
settlements = settlements.sort_values("settled_at", ignore_index=True)
settlements.insert(0, "settlement_id", [f"S{i:07d}" for i in range(1, len(settlements) + 1)])

# ---------------------------------------------------------------------------
# 6. Save CSVs (dates as text, NULLs as empty cells)
# ---------------------------------------------------------------------------
OUT_DIR.mkdir(exist_ok=True)
for df, col in [(transactions, "created_at"), (webhook_logs, "received_at"),
                (settlements, "settled_at")]:
    df[col] = df[col].map(fmt)

users.to_csv(OUT_DIR / "users.csv", index=False)
transactions.to_csv(OUT_DIR / "transactions.csv", index=False)
webhook_logs.to_csv(OUT_DIR / "webhook_logs.csv", index=False)
settlements.to_csv(OUT_DIR / "settlements.csv", index=False)

print(f"users:        {len(users):>7,}")
print(f"transactions: {len(transactions):>7,}")
print(f"webhook_logs: {len(webhook_logs):>7,}")
print(f"settlements:  {len(settlements):>7,}")
print(f"Saved to {OUT_DIR}")
