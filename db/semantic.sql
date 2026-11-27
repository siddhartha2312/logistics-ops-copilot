-- =====================================================================
-- Semantic layer: verified views holding the business definitions.
-- Spec and column meanings: docs/semantic_layer.md
-- Built by generate_data.py after the tables (DROP + CREATE, so re-runnable).
-- =====================================================================

-- One row per shipment, with pickup date, week, both countries and flags.
DROP VIEW IF EXISTS v_shipments;
CREATE VIEW v_shipments AS
SELECT s.shipment_id,
       s.shipper_id,
       sh.name                                          AS shipper_name,
       sh.account_manager,
       sh.country                                       AS shipper_country,
       s.run_id,
       s.node_id,
       n.country                                        AS node_country,
       tr.run_type,
       tr.carrier,
       s.service_level,
       s.status,
       s.hold_reason,
       s.created_date,
       tr.run_date                                      AS pickup_date,
       date(tr.run_date, '-' || strftime('%w', tr.run_date) || ' days') AS week_start,
       s.promised_date,
       s.delivered_to_node_date,
       CASE WHEN s.status = 'Cancelled' THEN 1 ELSE 0 END AS is_cancelled,
       CASE WHEN s.status = 'Cancelled' THEN 0 ELSE s.packages END AS volume_packages,
       s.packages,
       s.pallets,
       -- Due = promised date on or before the last day of data. Later ones can't be judged yet.
       CASE WHEN s.promised_date <= (SELECT MAX(run_date) FROM truck_runs) THEN 1 ELSE 0 END AS is_due,
       -- NULL for cancelled and not-yet-due, so AVG() uses due, non-cancelled shipments
       CASE WHEN s.status = 'Cancelled' THEN NULL
            WHEN s.promised_date > (SELECT MAX(run_date) FROM truck_runs) THEN NULL
            WHEN s.delivered_to_node_date IS NOT NULL
             AND s.delivered_to_node_date <= s.promised_date THEN 1
            ELSE 0 END                                  AS is_on_time,
       CASE WHEN s.status = 'Cancelled' THEN NULL
            WHEN s.hold_reason = 'At Customs' THEN 1
            ELSE 0 END                                  AS is_customs_hold
FROM shipments s
JOIN shippers sh     ON sh.shipper_id = s.shipper_id
LEFT JOIN truck_runs tr ON tr.run_id = s.run_id
LEFT JOIN nodes n    ON n.node_id = s.node_id;


-- One row per shipper per forecast day. Actuals aggregated before the join.
DROP VIEW IF EXISTS v_attainment_daily;
CREATE VIEW v_attainment_daily AS
WITH daily_actual AS (
    SELECT s.shipper_id, tr.run_date AS day, SUM(s.packages) AS actual_packages
    FROM shipments s
    JOIN truck_runs tr ON tr.run_id = s.run_id
    WHERE s.status <> 'Cancelled'
    GROUP BY s.shipper_id, tr.run_date
)
SELECT f.shipper_id,
       sh.name                                          AS shipper_name,
       sh.account_manager,
       sh.country                                       AS shipper_country,
       f.forecast_date                                  AS day,
       date(f.forecast_date, '-' || strftime('%w', f.forecast_date) || ' days') AS week_start,
       f.forecast_packages,
       COALESCE(a.actual_packages, 0)                   AS actual_packages
FROM forecasts f
JOIN shippers sh ON sh.shipper_id = f.shipper_id
LEFT JOIN daily_actual a
       ON a.shipper_id = f.shipper_id AND a.day = f.forecast_date;


-- One row per truck run, with late flag and avoidable cost.
DROP VIEW IF EXISTS v_truck_runs;
CREATE VIEW v_truck_runs AS
WITH stops AS (
    SELECT run_id, COUNT(*) AS n_stops FROM run_stops GROUP BY run_id
)
SELECT tr.run_id,
       tr.run_date,
       date(tr.run_date, '-' || strftime('%w', tr.run_date) || ' days') AS week_start,
       tr.run_type,
       tr.carrier,
       tr.node_id,
       n.country                                        AS node_country,
       tr.run_outcome,
       tr.pallet_capacity,
       tr.pallets_loaded,
       tr.cost_eur,
       tr.is_adhoc,
       CASE WHEN tr.run_outcome = 'wasted' THEN 1 ELSE 0 END AS is_wasted,
       -- NULL unless completed, so AVG() gives the late rate over completed runs
       CASE WHEN tr.run_outcome <> 'completed' OR tr.actual_arrival_time IS NULL THEN NULL
            WHEN tr.actual_arrival_time > tr.planned_arrival_time THEN 1
            ELSE 0 END                                  AS is_late,
       -- Minutes late at pickup; NULL unless completed (wasted runs have a pickup time but no pickup)
       CASE WHEN tr.run_outcome = 'completed' AND tr.actual_pickup_time IS NOT NULL
            THEN (julianday(tr.actual_pickup_time) - julianday(tr.planned_pickup_time)) * 1440
            END                                         AS pickup_delay_min,
       CASE WHEN tr.is_adhoc = 1 THEN tr.cost_eur * 0.6 / 1.6 ELSE 0 END AS adhoc_premium_eur,
       CASE WHEN tr.run_outcome = 'wasted' THEN tr.cost_eur ELSE 0 END
     + CASE WHEN tr.is_adhoc = 1 THEN tr.cost_eur * 0.6 / 1.6 ELSE 0 END AS avoidable_cost_eur,
       COALESCE(st.n_stops, 0)                          AS n_stops
FROM truck_runs tr
LEFT JOIN nodes n ON n.node_id = tr.node_id
LEFT JOIN stops st ON st.run_id = tr.run_id;


-- One row per shipper per run stop: run cost split equally across stops.
DROP VIEW IF EXISTS v_shipper_avoidable_cost;
CREATE VIEW v_shipper_avoidable_cost AS
SELECT rs.run_id,
       r.run_date,
       r.week_start,
       rs.shipper_id,
       sh.account_manager,
       sh.country                                       AS shipper_country,
       r.cost_eur / r.n_stops                           AS cost_share_eur,
       r.avoidable_cost_eur / r.n_stops                 AS avoidable_cost_share_eur
FROM run_stops rs
JOIN v_truck_runs r ON r.run_id = rs.run_id
JOIN shippers sh    ON sh.shipper_id = rs.shipper_id;


-- One row per node per day: is the node open? (closed on Sundays if Mon-Sat;
-- closed on its country's bank holidays unless a truck arrived for a holiday pickup)
DROP VIEW IF EXISTS v_node_days;
CREATE VIEW v_node_days AS
WITH RECURSIVE days(day) AS (
    SELECT MIN(run_date) FROM truck_runs
    UNION ALL
    SELECT date(day, '+1 day') FROM days WHERE day < (SELECT MAX(run_date) FROM truck_runs)
),
arrivals AS (
    SELECT node_id, run_date AS day, COUNT(*) AS trucks_arrived, SUM(pallets_loaded) AS pallets_arrived
    FROM truck_runs
    GROUP BY node_id, run_date
)
SELECT n.node_id,
       n.city,
       n.country,
       n.node_type,
       n.operating_days,
       d.day,
       date(d.day, '-' || strftime('%w', d.day) || ' days') AS week_start,
       CASE WHEN strftime('%w', d.day) = '0' THEN 1 ELSE 0 END AS is_sunday,
       CASE WHEN h.holiday_date IS NOT NULL THEN 1 ELSE 0 END AS is_bank_holiday,
       h.holiday_name,
       COALESCE(a.trucks_arrived, 0)                    AS trucks_arrived,
       COALESCE(a.pallets_arrived, 0)                   AS pallets_arrived,
       n.daily_capacity_pallets,
       CASE WHEN n.operating_days = 'Mon-Sat' AND strftime('%w', d.day) = '0' THEN 0
            WHEN h.holiday_date IS NOT NULL AND COALESCE(a.trucks_arrived, 0) = 0 THEN 0
            ELSE 1 END                                  AS is_open,
       CASE WHEN n.operating_days = 'Mon-Sat' AND strftime('%w', d.day) = '0' THEN 'Sunday (Mon-Sat node)'
            WHEN h.holiday_date IS NOT NULL AND COALESCE(a.trucks_arrived, 0) = 0 THEN 'Bank holiday'
            END                                         AS closed_reason
FROM nodes n
CROSS JOIN days d
LEFT JOIN holidays h ON h.country = n.country AND h.holiday_date = d.day
LEFT JOIN arrivals a ON a.node_id = n.node_id AND a.day = d.day;


-- One row per shipper per node: where each shipper's packages are dropped.
DROP VIEW IF EXISTS v_shipper_nodes;
CREATE VIEW v_shipper_nodes AS
WITH by_node AS (
    SELECT shipper_id, node_id,
           SUM(volume_packages)               AS packages,
           COUNT(DISTINCT CASE WHEN is_cancelled = 0 THEN pickup_date END) AS pickup_days,
           MIN(pickup_date)                   AS first_pickup_date,
           MAX(pickup_date)                   AS last_pickup_date
    FROM v_shipments
    GROUP BY shipper_id, node_id
),
ranked AS (
    SELECT b.*,
           1.0 * b.packages / SUM(b.packages) OVER (PARTITION BY b.shipper_id) AS share_of_volume,
           ROW_NUMBER() OVER (PARTITION BY b.shipper_id ORDER BY b.packages DESC, b.node_id) AS node_rank
    FROM by_node b
)
SELECT r.shipper_id,
       sh.name                                          AS shipper_name,
       sh.account_manager,
       sh.country                                       AS shipper_country,
       r.node_id,
       n.city                                           AS node_city,
       n.country                                        AS node_country,
       r.packages,
       r.pickup_days,
       r.first_pickup_date,
       r.last_pickup_date,
       r.share_of_volume,
       CASE WHEN r.node_rank = 1 THEN 1 ELSE 0 END      AS is_main_node
FROM ranked r
JOIN shippers sh ON sh.shipper_id = r.shipper_id
JOIN nodes n     ON n.node_id = r.node_id;


-- One row per shipper per day with a forecast OR actual volume (unforecast days included).
DROP VIEW IF EXISTS v_shipper_daily;
CREATE VIEW v_shipper_daily AS
WITH actual AS (
    SELECT s.shipper_id, tr.run_date AS day, SUM(s.packages) AS actual_packages
    FROM shipments s
    JOIN truck_runs tr ON tr.run_id = s.run_id
    WHERE s.status <> 'Cancelled'
    GROUP BY s.shipper_id, tr.run_date
),
keys AS (
    SELECT shipper_id, day FROM actual
    UNION
    SELECT shipper_id, forecast_date FROM forecasts
)
SELECT k.shipper_id,
       sh.name                                          AS shipper_name,
       sh.account_manager,
       sh.country                                       AS shipper_country,
       k.day,
       date(k.day, '-' || strftime('%w', k.day) || ' days') AS week_start,
       CASE WHEN f.shipper_id IS NOT NULL THEN 1 ELSE 0 END AS has_forecast,
       COALESCE(f.forecast_packages, 0)                 AS forecast_packages,
       COALESCE(a.actual_packages, 0)                   AS actual_packages,
       COALESCE(a.actual_packages, 0) - COALESCE(f.forecast_packages, 0) AS gap_packages,
       ABS(COALESCE(a.actual_packages, 0) - COALESCE(f.forecast_packages, 0)) AS abs_gap_packages
FROM keys k
JOIN shippers sh ON sh.shipper_id = k.shipper_id
LEFT JOIN actual a    ON a.shipper_id = k.shipper_id AND a.day = k.day
LEFT JOIN forecasts f ON f.shipper_id = k.shipper_id AND f.forecast_date = k.day;