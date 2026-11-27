"""Test the semantic layer: each view must reproduce known-correct golden answers.

Run from the project root:  python db/test_semantic.py
Like dbt tests: if a definition in db/semantic.sql breaks, a test fails before the
copilot (or a dashboard) uses the wrong number.
"""

import json
import sqlite3
import sys
import time
from pathlib import Path

import pandas as pd

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "evals"))
from compare import compare_results  # noqa: E402

DB = ROOT / "logistics.db"
GOLDEN = ROOT / "evals" / "golden_questions.csv"

# 1. Structure: views must not add or drop rows versus their source table.
ROW_TESTS = {
    "v_shipments has one row per shipment":
        "SELECT (SELECT COUNT(*) FROM v_shipments) = (SELECT COUNT(*) FROM shipments)",
    "v_truck_runs has one row per run":
        "SELECT (SELECT COUNT(*) FROM v_truck_runs) = (SELECT COUNT(*) FROM truck_runs)",
    "v_attainment_daily has one row per forecast":
        "SELECT (SELECT COUNT(*) FROM v_attainment_daily) = (SELECT COUNT(*) FROM forecasts)",
    "v_shipper_avoidable_cost has one row per stop":
        "SELECT (SELECT COUNT(*) FROM v_shipper_avoidable_cost) = (SELECT COUNT(*) FROM run_stops)",
    "cost split adds back to total run cost":
        "SELECT ABS((SELECT SUM(cost_share_eur) FROM v_shipper_avoidable_cost)"
        " - (SELECT SUM(cost_eur) FROM truck_runs WHERE run_id IN (SELECT run_id FROM run_stops))) < 0.01",
    "is_on_time is NULL exactly for cancelled or not-yet-due shipments":
        "SELECT COUNT(*) = 0 FROM v_shipments WHERE (is_on_time IS NULL) <> (is_cancelled = 1 OR is_due = 0)",
    "not-yet-due = promised after the last day of data":
        "SELECT COUNT(*) = 0 FROM v_shipments"
        " WHERE is_due = 0 AND promised_date <= (SELECT MAX(run_date) FROM truck_runs)",
    "pickup_delay_min is NULL for every non-completed run":
        "SELECT COUNT(*) = 0 FROM v_truck_runs WHERE run_outcome <> 'completed' AND pickup_delay_min IS NOT NULL",
    "v_node_days has one row per node per day":
        "SELECT (SELECT COUNT(*) FROM v_node_days) = (SELECT COUNT(*) FROM nodes)"
        " * (julianday((SELECT MAX(run_date) FROM truck_runs)) - julianday((SELECT MIN(run_date) FROM truck_runs)) + 1)",
    "no trucks arrive at a closed node":
        "SELECT COUNT(*) = 0 FROM v_node_days WHERE is_open = 0 AND trucks_arrived > 0",
    "v_shipper_nodes shares add up to 1 per shipper":
        "SELECT MAX(ABS(t - 1)) < 1e-9 FROM (SELECT SUM(share_of_volume) t FROM v_shipper_nodes"
        " GROUP BY shipper_id HAVING SUM(packages) > 0)",
    "v_shipper_daily volume equals total volume":
        "SELECT (SELECT SUM(actual_packages) FROM v_shipper_daily)"
        " = (SELECT SUM(packages) FROM shipments WHERE status <> 'Cancelled')",
}

# 2. Definitions: the golden question answered through the views must match
#    the golden answer computed from raw tables.
GOLDEN_TESTS = {
    "E3": """SELECT 100.0 * AVG(is_customs_hold) AS customs_hold_pct
             FROM v_shipments WHERE shipper_country = 'UK'""",
    "M1": """SELECT s.run_type, 100.0 * AVG(s.is_on_time) AS on_time_pct,
                    c.cost / SUM(s.volume_packages) AS cost_per_package
             FROM v_shipments s
             JOIN (SELECT run_type, SUM(cost_eur) AS cost FROM v_truck_runs
                   WHERE run_date BETWEEN '2026-07-01' AND '2026-09-30' GROUP BY run_type) c
               ON c.run_type = s.run_type
             WHERE s.pickup_date BETWEEN '2026-07-01' AND '2026-09-30'
             GROUP BY s.run_type""",
    "M2": """SELECT week_start, 100.0 * SUM(actual_packages) / SUM(forecast_packages) AS attainment_pct
             FROM v_attainment_daily
             WHERE shipper_country = 'FR' AND week_start BETWEEN '2026-07-01' AND '2026-09-30'
             GROUP BY week_start""",
    "M3": """SELECT shipper_id, 100.0 * SUM(actual_packages) / SUM(forecast_packages) AS attainment_pct
             FROM v_attainment_daily WHERE day BETWEEN '2026-07-01' AND '2026-09-30'
             GROUP BY shipper_id HAVING SUM(forecast_packages) >= 500
             ORDER BY attainment_pct LIMIT 10""",
    "M5": """SELECT node_country AS country, 100.0 * SUM(pallets_loaded) / SUM(pallet_capacity) AS utilisation_pct
             FROM v_truck_runs WHERE run_date BETWEEN '2026-09-01' AND '2026-09-30'
             GROUP BY node_country""",
    "H1": """SELECT node_id, COUNT(*) AS days_over_capacity FROM (
               SELECT r.node_id, r.run_date, SUM(r.pallets_loaded) AS load
               FROM v_truck_runs r WHERE r.run_date BETWEEN '2025-11-28' AND '2025-12-24'
               GROUP BY r.node_id, r.run_date) d
             JOIN nodes n USING (node_id)
             WHERE d.load > n.daily_capacity_pallets GROUP BY node_id""",
    "H3": """SELECT d.shipper_country AS country, SUM(d.actual_packages) AS unplanned_packages
             FROM v_shipper_daily d
             JOIN holidays h ON h.country = d.shipper_country AND h.holiday_date = d.day
             WHERE d.has_forecast = 0 AND d.day BETWEEN '2026-01-01' AND '2026-12-31'
             GROUP BY d.shipper_country""",
    "M9": """SELECT day, shipper_name, gap_packages AS gap FROM v_shipper_daily
             WHERE day >= '2026-01-01' AND ABS(gap_packages) > 200""",
    "M10": """SELECT i.node_id FROM v_node_days i
              WHERE i.country = 'IT' AND i.day = '2026-06-02' AND i.is_open = 0
                AND EXISTS (SELECT 1 FROM v_node_days e
                            WHERE e.country = 'ES' AND e.day = '2026-06-02' AND e.is_open = 1)""",
    "H2": """SELECT account_manager, SUM(avoidable_cost_share_eur) AS avoidable_cost_eur
             FROM v_shipper_avoidable_cost WHERE run_date BETWEEN '2026-07-01' AND '2026-09-30'
             GROUP BY account_manager ORDER BY avoidable_cost_eur DESC""",
    "M11": """SELECT carrier, AVG(pickup_delay_min) AS avg_delay_min
              FROM v_truck_runs
              WHERE node_country = 'UK' AND run_date BETWEEN '2026-07-01' AND '2026-09-30'
              GROUP BY carrier""",
    "M12": """SELECT shipper_id, shipper_name AS name,
                     100.0 * (SUM(CASE WHEN pickup_date >= '2026-07-01' THEN volume_packages ELSE 0 END)
                            - SUM(CASE WHEN pickup_date <  '2026-07-01' THEN volume_packages ELSE 0 END))
                           / SUM(CASE WHEN pickup_date <  '2026-07-01' THEN volume_packages ELSE 0 END) AS growth_pct
              FROM v_shipments WHERE pickup_date BETWEEN '2026-04-01' AND '2026-09-30'
              GROUP BY shipper_id
              HAVING SUM(CASE WHEN pickup_date < '2026-07-01' THEN volume_packages ELSE 0 END) >= 500
              ORDER BY growth_pct DESC LIMIT 10""",
    "M13": """SELECT shipper_country AS country,
                     100.0 * (1 - 1.0 * SUM(abs_gap_packages) / SUM(forecast_packages)) AS accuracy_pct
              FROM v_shipper_daily WHERE day BETWEEN '2026-09-01' AND '2026-09-30'
              GROUP BY shipper_country""",
    "M14": """SELECT 100.0 * AVG(is_on_time) AS on_time_pct
              FROM v_shipments WHERE pickup_date BETWEEN '2026-09-03' AND '2026-09-30'""",
}


def main():
    conn = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    golden = pd.read_csv(GOLDEN, keep_default_na=False).set_index("id")
    failures = 0

    print("Structure")
    for name, sql in ROW_TESTS.items():
        ok = bool(conn.execute(sql).fetchone()[0])
        failures += not ok
        print(f"  {'PASS' if ok else 'FAIL'}  {name}")

    print("\nDefinitions (view answer vs golden answer)")
    for qid, sql in GOLDEN_TESTS.items():
        start = time.perf_counter()
        view_result = pd.read_sql(sql, conn)
        seconds = time.perf_counter() - start
        gold = pd.DataFrame(json.loads(golden.loc[qid, "answer_json"]))
        ok, reason = compare_results(gold, view_result, golden.loc[qid, "check_columns"])
        failures += not ok
        print(f"  {'PASS' if ok else 'FAIL'}  {qid}  {seconds:4.1f}s  {reason}")

    print(f"\n{'All tests passed' if not failures else f'{failures} test(s) FAILED'}")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()