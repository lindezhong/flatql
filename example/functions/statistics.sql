-- median and percentiles: of each service's response times, over a moving window, and in
-- the standard's WITHIN GROUP form.

-- The middle time, the 90th percentile between the values, and one of the values.
SELECT service, count(*), median(ms), percentile(ms, 90), percentile_disc(ms, 0.9)
FROM latency GROUP BY service ORDER BY service;
-- service | count(*) | median(ms) | percentile(ms, 90) | percentile_disc(ms, 0.9)
-- api     | 6        | 130.0      | 1240.0             | 2300.0
-- web     | 6        | 350.0      | 830.0              | 1250.0

-- The standard's form is the same aggregate.
SELECT service, percentile_cont(0.5) WITHIN GROUP (ORDER BY ms) AS p50
FROM latency GROUP BY service ORDER BY service;
-- service | p50
-- api     | 130.0
-- web     | 350.0

-- A median of the last three days: one slow day does not move it much.
SELECT day, ms, median(ms) OVER last3 AS median_3, round(avg(ms) OVER last3, 1) AS avg_3
FROM latency WHERE service = 'api'
WINDOW last3 AS (ORDER BY day ROWS 2 PRECEDING) ORDER BY day;
-- day        | ms   | median_3 | avg_3
-- 2026-12-01 | 120  | 120.0    | 120.0
-- 2026-12-02 | 95   | 107.5    | 107.5
-- 2026-12-03 | 180  | 120.0    | 131.7
-- 2026-12-04 | 101  | 101.0    | 125.3
-- 2026-12-05 | 140  | 140.0    | 140.3
-- 2026-12-06 | 2300 | 140.0    | 847.0
