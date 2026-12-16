SET allow_suspicious_low_cardinality_types = 1;
SET allow_experimental_dynamic_type = 1;
SET allow_experimental_variant_type = 1;
SET allow_experimental_json_type = 1;
SET allow_suspicious_types_in_group_by = 1;
SET allow_suspicious_types_in_order_by = 1;
-- Rich seed schema (idempotent; cat'd into every batch after populate.sql).
-- Purpose: give the QUERY-REWRITE oracles (TLP/NoREC/DQP/wrap/identity/prewhere/skip-index/
-- setting-flip + engine/partition/sample/projection/LC/dictGet/FINAL) real table shapes to bite
-- on. populate.sql's _s1.._s4 are 4 trivial MergeTree tables; these add partitioning, sampling,
-- projections, skip indices, FINAL-style engines, aggregate states, LowCardinality, Dynamic/
-- Variant/JSON, nested arrays, a dictionary, a Join engine and heavy NULL density -- the shapes
-- behind every historical real bug (aggregate-combinator x CUBE/ROLLUP/TOTALS x JOIN x
-- correlated-subquery x PREWHERE cocktails).

-- Partitioned + sampled: partition / SAMPLE / setting-flip / read-in-order oracles.
DROP TABLE IF EXISTS _r_part;
CREATE TABLE _r_part
(
    id UInt64, k LowCardinality(String), d Date, v Nullable(Float64), s String,
    arr Array(Int32), n Nullable(Int64), u UInt8
)
ENGINE = MergeTree PARTITION BY toYYYYMM(d) ORDER BY (k, id) SAMPLE BY id
SETTINGS index_granularity = 64;
INSERT INTO _r_part
SELECT number,
       ['red','green','blue','x'][1 + number % 4],
       toDate('2024-01-01') + intDiv(number, 30),
       multiIf(number % 11 = 0, NULL, number % 13 = 0, nan, number % 17 = 0, inf, number * 1.5 - 300),
       concat('s', toString(number % 50)),
       arrayMap(i -> toInt32(i * (number % 7) - 3), range(number % 6)),
       if(number % 5 = 0, NULL, toInt64(number) - 500),
       number % 3
FROM numbers(1200);

-- Projection (aggregate + reorder): projection-equivalence oracle.
DROP TABLE IF EXISTS _r_proj;
CREATE TABLE _r_proj
(
    id UInt64, g UInt16, val Int64, f Float32, tag String,
    PROJECTION p_agg (SELECT g, count(), sum(val), max(f) GROUP BY g),
    PROJECTION p_ord (SELECT * ORDER BY tag, val)
)
ENGINE = MergeTree ORDER BY id SETTINGS index_granularity = 128;
INSERT INTO _r_proj SELECT number, number % 23, toInt64(number) * 3 - 700, number / 7.0, concat('t', toString(number % 40)) FROM numbers(1500);

-- Skip indices (minmax/set/bloom/tokenbf/ngrambf) + a plain text index: skip-index-equivalence oracle.
-- (No `preprocessor` on the text index on purpose: that is the KNOWN #117077 family.)
DROP TABLE IF EXISTS _r_idx;
CREATE TABLE _r_idx
(
    id UInt64, num Int32, cat UInt8, txt String, low LowCardinality(String), nn Nullable(UInt32),
    INDEX i_mm num TYPE minmax GRANULARITY 2,
    INDEX i_set cat TYPE set(16) GRANULARITY 2,
    INDEX i_bf low TYPE bloom_filter(0.01) GRANULARITY 2,
    INDEX i_tok txt TYPE tokenbf_v1(512, 3, 0) GRANULARITY 2,
    INDEX i_ngr txt TYPE ngrambf_v1(3, 512, 3, 0) GRANULARITY 2,
    INDEX i_nn nn TYPE minmax GRANULARITY 2
)
ENGINE = MergeTree ORDER BY id SETTINGS index_granularity = 32;
INSERT INTO _r_idx
SELECT number, toInt32(number % 97) - 40, number % 9,
       arrayStringConcat(arrayMap(i -> ['alpha','beta','gamma','delta','World','hello'][1 + (number + i) % 6], range(1 + number % 4)), ' '),
       ['a','b','c','d','e'][1 + number % 5],
       if(number % 6 = 0, NULL, toUInt32(number % 300))
FROM numbers(2000);

-- FINAL-style engines: FINAL-merge dedup oracle, engine-equivalence oracle.
DROP TABLE IF EXISTS _r_replacing;
CREATE TABLE _r_replacing (k UInt32, ver UInt32, val String, n Nullable(Int32))
ENGINE = ReplacingMergeTree(ver) ORDER BY k;
INSERT INTO _r_replacing SELECT number % 200, number, concat('v', toString(number)), if(number % 4 = 0, NULL, toInt32(number)) FROM numbers(800);

DROP TABLE IF EXISTS _r_summing;
CREATE TABLE _r_summing (k UInt32, d Date, cnt UInt64, amt Int64, m Map(String, UInt64))
ENGINE = SummingMergeTree((cnt, amt)) ORDER BY (k, d);
INSERT INTO _r_summing SELECT number % 60, toDate('2024-03-01') + number % 5, 1, toInt64(number % 17) - 5, map('a', number % 3, 'b', number % 4) FROM numbers(900);

DROP TABLE IF EXISTS _r_collapsing;
CREATE TABLE _r_collapsing (k UInt32, sign Int8, val UInt64) ENGINE = CollapsingMergeTree(sign) ORDER BY k;
INSERT INTO _r_collapsing SELECT number % 150, if(number % 3 = 2, -1, 1), number FROM numbers(600);

-- AggregateFunction columns: aggregate-state-column oracle, -Merge/-State combinators.
DROP TABLE IF EXISTS _r_agg;
CREATE TABLE _r_agg
(
    g UInt16,
    uniq_st AggregateFunction(uniq, UInt64),
    sum_st AggregateFunction(sum, Int64),
    avg_st AggregateFunction(avg, Float64),
    q_st AggregateFunction(quantiles(0.5, 0.9), UInt32),
    any_st AggregateFunction(anyLast, Nullable(String))
)
ENGINE = AggregatingMergeTree ORDER BY g;
INSERT INTO _r_agg
SELECT number % 30, uniqState(number), sumState(toInt64(number) - 50), avgState(number / 3.0),
       quantilesState(0.5, 0.9)(toUInt32(number % 1000)), anyLastState(if(number % 7 = 0, NULL, toString(number)))
FROM numbers(3000) GROUP BY number % 30;

-- LowCardinality-heavy: LowCardinality-equivalence oracle.
DROP TABLE IF EXISTS _r_lc;
CREATE TABLE _r_lc
(
    id UInt64, a LowCardinality(String), b LowCardinality(Nullable(String)),
    c LowCardinality(UInt16), d LowCardinality(Nullable(Int32)), e LowCardinality(FixedString(4))
)
ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_lc SELECT number, toString(number % 12), if(number % 5 = 0, NULL, toString(number % 9)),
       number % 40, if(number % 7 = 0, NULL, toInt32(number % 25) - 10), toFixedString(toString(number % 100), 4) FROM numbers(1000);

-- Dynamic / Variant / JSON: composite-subcolumn oracle + the hottest new-type bug surface.
DROP TABLE IF EXISTS _r_dyn;
CREATE TABLE _r_dyn
(
    id UInt64,
    dyn Dynamic,
    var Variant(UInt64, String, Array(UInt64), Float64),
    js JSON
)
ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_dyn
SELECT number,
       multiIf(number % 4 = 0, CAST(number, 'Dynamic'), number % 4 = 1, CAST(toString(number), 'Dynamic'), number % 4 = 2, CAST([number, number + 1], 'Dynamic'), CAST(number / 2.0, 'Dynamic')),
       multiIf(number % 4 = 0, CAST(number, 'Variant(UInt64, String, Array(UInt64), Float64)'), number % 4 = 1, CAST(toString(number), 'Variant(UInt64, String, Array(UInt64), Float64)'), number % 4 = 2, CAST([number, number + 1], 'Variant(UInt64, String, Array(UInt64), Float64)'), CAST(number / 2.0, 'Variant(UInt64, String, Array(UInt64), Float64)')),
       CAST(toJSONString(map('a', toString(number), 'b', toString(number % 3), 'nested', toString(map('x', number)))), 'JSON')
FROM numbers(600);

-- Nested / Array(Tuple) / Map of arrays: ARRAY JOIN identity, subcolumn oracles.
DROP TABLE IF EXISTS _r_nested;
CREATE TABLE _r_nested
(
    id UInt64,
    at Array(Tuple(a UInt32, b String, c Nullable(Float64))),
    ma Map(String, Array(UInt64)),
    nest Nested(x UInt32, y String),
    aa Array(Array(Int16)),
    an Array(Nullable(String))
)
ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_nested
SELECT number,
       arrayMap(i -> (toUInt32(i), toString(i * number), if(i % 2 = 0, NULL, i / 3.0)), range(number % 5)),
       map('k1', range(number % 4), 'k2', [number, number * 2]),
       range(number % 3), arrayMap(i -> toString(i), range(number % 3)),
       arrayMap(i -> arrayMap(j -> toInt16(i * j - 5), range(i)), range(number % 4)),
       arrayMap(i -> if(i % 3 = 0, NULL, toString(i)), range(number % 6))
FROM numbers(700);

-- Dictionary (from a source table): dictGet-vs-JOIN oracle.
DROP DICTIONARY IF EXISTS _r_dict;
-- The fuzzer's any_query batches create dictionaries that SOURCE this table, after which DROP fails
-- with Code 630 (dependents) and the source would accumulate duplicate rows every batch (a dictGet-vs-
-- JOIN false-positive source). IF NOT EXISTS + TRUNCATE is idempotent regardless of dependents.
DROP TABLE IF EXISTS _r_dict_src;
CREATE TABLE IF NOT EXISTS _r_dict_src (key UInt64, name String, weight Float64, grp LowCardinality(String)) ENGINE = MergeTree ORDER BY key;
TRUNCATE TABLE _r_dict_src;
INSERT INTO _r_dict_src SELECT number, concat('name', toString(number)), number * 0.25, ['g0','g1','g2'][1 + number % 3] FROM numbers(400);
CREATE DICTIONARY _r_dict (key UInt64, name String, weight Float64, grp String)
PRIMARY KEY key
SOURCE(CLICKHOUSE(TABLE '_r_dict_src'))
LAYOUT(HASHED()) LIFETIME(MIN 0 MAX 0);

-- Join engine: join-engine / join-order oracles.
DROP TABLE IF EXISTS _r_join;
CREATE TABLE _r_join (k UInt32, jv String, jn Nullable(Int64)) ENGINE = Join(ANY, LEFT, k);
INSERT INTO _r_join SELECT number, concat('j', toString(number)), if(number % 3 = 0, NULL, toInt64(number) * 11) FROM numbers(250);

-- Heavy NULL density across many types: NULL-identity oracle + combinator/IGNORE NULLS cocktails.
DROP TABLE IF EXISTS _r_null;
CREATE TABLE _r_null
(
    id UInt64, a Nullable(UInt8), b Nullable(Int64), c Nullable(Float64), d Nullable(String),
    e Nullable(Date), f Nullable(DateTime), g Nullable(Decimal(12,3)), h Nullable(UUID), i Nullable(Bool)
)
ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_null
SELECT number,
       if(number % 2 = 0, NULL, toUInt8(number % 250)), if(number % 3 = 0, NULL, toInt64(number) - 400),
       if(number % 4 = 0, NULL, number * 0.7), if(number % 5 = 0, NULL, toString(number % 33)),
       if(number % 6 = 0, NULL, toDate('2023-06-01') + number % 90), if(number % 7 = 0, NULL, toDateTime('2023-06-01 00:00:00') + number * 61),
       if(number % 8 = 0, NULL, toDecimal64(number * 1.234, 3)), if(number % 9 = 0, NULL, generateUUIDv4(number)),
       if(number % 10 = 0, NULL, number % 2 = 1)
FROM numbers(800);

-- Wide numeric/temporal/enum types: CAST-round-trip oracle + conversion edge cases.
DROP TABLE IF EXISTS _r_wide;
CREATE TABLE _r_wide
(
    id UInt64, i128 Int128, u256 UInt256, dec128 Decimal128(10), dec256 Decimal256(20),
    dt64 DateTime64(9, 'Europe/Amsterdam'), d32 Date32, en8 Enum8('x' = 1, 'y' = 2, 'z' = -3), en16 Enum16('p' = 100, 'q' = 200),
    ip6 IPv6, fs FixedString(6), bl Bool, f32 Float32
)
ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_wide
SELECT number, toInt128(number) * 1000000000000 - 5, toUInt256(number) * toUInt256('123456789012345678901234567890'),
       toDecimal128(number, 10) / 7, toDecimal256(number, 20) * 3,
       toDateTime64('2021-01-01 00:00:00.000000000', 9, 'Europe/Amsterdam') + INTERVAL number SECOND, toDate32('1950-01-01') + number * 40,
       ['x','y','z'][1 + number % 3], if(number % 2 = 0, 'p', 'q'),
       toIPv6(concat('2001:db8::', lower(hex(number % 65535)))), toFixedString(toString(number % 100000), 6), number % 3 = 0,
       multiIf(number % 50 = 0, nan, number % 51 = 0, -inf, number / 3.0)
FROM numbers(500);

-- Two small correlated-subquery / JOIN partner tables sharing keys with _r_part/_r_proj.
DROP TABLE IF EXISTS _r_left;
CREATE TABLE _r_left (id UInt64, k LowCardinality(String), lv Nullable(Int32), ld Date) ENGINE = MergeTree ORDER BY id;
INSERT INTO _r_left SELECT number * 2, ['red','green','blue','x','none'][1 + number % 5], if(number % 3 = 0, NULL, toInt32(number) - 60), toDate('2024-01-01') + number % 40 FROM numbers(700);
DROP TABLE IF EXISTS _r_right;
CREATE TABLE _r_right (id UInt64, g UInt16, rv String, rn Nullable(Float64)) ENGINE = MergeTree ORDER BY (g, id);
INSERT INTO _r_right SELECT number * 3, number % 23, concat('r', toString(number % 20)), if(number % 4 = 0, NULL, number / 9.0) FROM numbers(600);

-- warm the lazy dictionary so dictGet oracles/shapes see it LOADED
SELECT dictGetOrDefault('_r_dict', 'name', toUInt64(1), '') FORMAT Null;
