-- Schema + seed data for the corpus tables _s1.._s4.
-- Matches the schema that the original tmp/ch_data was built against.

DROP TABLE IF EXISTS _s1;
CREATE TABLE _s1
(
    a UInt32, b Nullable(Int64), c String, d Float64,
    e Nullable(String), f Date, g UInt8, h Nullable(UInt16)
) ENGINE = MergeTree ORDER BY a;

INSERT INTO _s1
SELECT
    number,
    if(number % 3 = 0, NULL, number * 10),
    toString(number % 7),
    number * 0.1 - 50,
    if(number % 7 = 0, NULL, toString(number)),
    toDate('2020-01-01') + number,
    number % 3,
    if(number % 5 = 0, NULL, toUInt16(number))
FROM numbers(500);

DROP TABLE IF EXISTS _s2;
CREATE TABLE _s2 (x UInt32, y String, z Nullable(UInt8)) ENGINE = MergeTree ORDER BY x;
INSERT INTO _s2
SELECT number, toString(number % 5), if(number % 4 = 0, NULL, toUInt8(number % 200))
FROM numbers(300);

DROP TABLE IF EXISTS _s3;
CREATE TABLE _s3 (id UInt32, val Int64) ENGINE = MergeTree ORDER BY id;
INSERT INTO _s3 SELECT number, number * 7 FROM numbers(200);

DROP TABLE IF EXISTS _s4;
CREATE TABLE _s4
(
    id UInt32,
    en LowCardinality(String),
    uid UUID,
    dt DateTime,
    dt64 DateTime64(3),
    arr Array(UInt32),
    arr_n Array(Nullable(UInt16)),
    tup Tuple(UInt8, String),
    mp Map(String, String),
    fs FixedString(8),
    ip IPv4,
    lc_n LowCardinality(Nullable(String)),
    dec Decimal(10, 4)
) ENGINE = MergeTree ORDER BY id;

INSERT INTO _s4
SELECT
    number,
    ['a', 'b', 'c', 'd'][1 + number % 4],
    generateUUIDv4(number),
    toDateTime('2023-01-01 00:00:00') + number * 3600,
    toDateTime64('2023-01-01 00:00:00.000', 3) + INTERVAL number SECOND,
    range(number % 5),
    arrayMap(x -> if(x % 3 = 0, NULL, toUInt16(x)), range(number % 5)),
    (toUInt8(number % 10), toString(number)),
    map('k0', toString(number), 'k1', toString(number * 2)),
    toFixedString(toString(number % 1000000), 8),
    toIPv4('10.0.0.' || toString(number % 254 + 1)),
    if(number % 6 = 0, NULL, toString(number % 7)),
    toDecimal64(number * 0.5 + 0.0001, 4)
FROM numbers(150);
