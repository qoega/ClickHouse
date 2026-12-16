-- 04068_window_function_type_mismatch_with_rollup_and_group_by_use_nulls.sql  issues=85465  hits=combinator,cube_rollup_totals,window
-- https://github.com/ClickHouse/ClickHouse/issues/85465
SET enable_analyzer = 1;
SELECT 1 x, lag(1) OVER () GROUP BY x WITH ROLLUP ORDER BY ALL SETTINGS group_by_use_nulls = 1;
SELECT toInt32OrDefault('a') x, min(x) OVER () GROUP BY CUBE(x) WITH TOTALS ORDER BY ALL SETTINGS group_by_use_nulls = 1;

