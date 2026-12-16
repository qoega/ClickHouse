#!/usr/bin/env python3
"""Corpus harness for the fuzz_lab oracle fleet.

Why: 48 oracles on a starved corpus found 0 new correctness bugs. The oracles that found every
historical real bug are the QUERY-REWRITE ones (TLP/NoREC/DQP/wrap/identity/prewhere/skip-index/
setting-flip) -- they consume the *fuzzed* query, so input diversity is everything. The AST fuzzer
already layers aggregate combinators (-State/-OrDefault/-OrNull/-If/-Array/...) onto any aggregate
it finds; what seeds must supply is STRUCTURAL variety: GROUP BY modifiers (CUBE/ROLLUP/GROUPING
SETS/TOTALS), every JOIN kind, correlated subqueries, windows, ARRAY JOIN, PREWHERE, FINAL, SAMPLE,
WITH FILL, LIMIT BY -- over rich table shapes (populate_rich.sql).

Subcommands
  shapes    generate templates/oracle_shapes.sql: combinatorial structural cocktails over the
            populate + populate_rich tables, each validated against the reference server so the
            fuzzer is never fed a broken seed.
  mine      build templates/known_bugs_corpus.sql from tests/queries/0_stateless: tests that
            reference a GitHub issue (= a fixed bug, proven bug-prone territory) ranked by how many
            historical-bug fingerprints they hit; validated file-by-file.
  coverage  sum per-oracle ASTFuzzerOracle*Checks / *Mismatches across the live fleet, so a corpus
            change can be measured by which oracles it lights up.
"""
import argparse, itertools, os, random, re, subprocess, sys
from pathlib import Path

ROOT = Path("/home/ubuntu/clickhouse")
CH = ROOT / "build_oracle/programs/clickhouse"
TPL = ROOT / "tmp/fuzz_lab/templates"
STATELESS = ROOT / "tests/queries/0_stateless"
REF_PORT = 19833
FLEET_PORTS = list(range(19200, 19301, 10))  # 19200..19300 step 10


def ch(sql, port=REF_PORT, timeout=20):
    """Run one statement; return (ok, output)."""
    try:
        r = subprocess.run([str(CH), "client", "--port", str(port), "--max_execution_time=8", "-q", sql],
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode == 0, (r.stdout + r.stderr)
    except subprocess.TimeoutExpired:
        return False, "timeout"


# ----------------------------------------------------------------------------- shapes
# Tables: (name, group cols, numeric cols, nullable col, string col, key col)
TABLES = {
    "_s1":      dict(g=["g", "c"], num=["a", "d"], nul="b", s="c", key="a"),
    "_r_part":  dict(g=["k", "u"], num=["id", "v"], nul="n", s="s", key="id"),
    "_r_proj":  dict(g=["g", "tag"], num=["val", "f"], nul=None, s="tag", key="id"),
    "_r_null":  dict(g=["a", "d"], num=["b", "c"], nul="b", s="d", key="id"),
    "_r_lc":    dict(g=["a", "c"], num=["c", "d"], nul="d", s="a", key="id"),
    "_r_wide":  dict(g=["en8", "bl"], num=["i128", "f32"], nul=None, s="fs", key="id"),
    "_r_idx":   dict(g=["cat", "low"], num=["num", "nn"], nul="nn", s="txt", key="id"),
}
AGGS = ["count()", "sum({n})", "avg({n})", "min({n})", "max({n})", "uniq({n})", "uniqExact({n})",
        "any({n})", "anyLast({n})", "argMax({n}, {k})", "quantile(0.5)({n})", "groupArray(3)({n})",
        "sumIf({n}, {n} > 0)", "countIf({nul} IS NULL)", "topK(3)({n})", "median({n})",
        "stddevPop({n})", "corr({n}, {k})", "groupBitmap(toUInt32({k}))", "uniqHLL12({n})"]
GB_MODS = ["", " WITH ROLLUP", " WITH CUBE", " WITH TOTALS", " WITH ROLLUP WITH TOTALS",
           " WITH CUBE WITH TOTALS"]
PREDS = ["{n} > 0", "{nul} IS NULL", "{nul} IS NOT NULL", "{k} % 3 = 1", "{s} != ''",
         "({n} > 0) AND ({k} % 2 = 0)", "({nul} IS NULL) OR ({n} < 0)", "NOT ({k} % 5 = 0)",
         "{n} IN (SELECT {n} FROM {t} WHERE {k} % 7 = 0)", "toString({k}) LIKE '%1%'"]
WINDOWS = ["row_number() OVER (PARTITION BY {g0} ORDER BY {k})",
           "rank() OVER (ORDER BY {n} NULLS FIRST, {k})",
           "dense_rank() OVER (PARTITION BY {g0} ORDER BY {n} DESC NULLS LAST, {k})",
           "sum({n}) OVER (PARTITION BY {g0} ORDER BY {k} ROWS BETWEEN 1 PRECEDING AND CURRENT ROW)",
           "lagInFrame({n}, 1) OVER (PARTITION BY {g0} ORDER BY {k})",
           "count() OVER (PARTITION BY {g1} ORDER BY {k} RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)"]
JOINS = ["INNER JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL OUTER JOIN", "LEFT ANY JOIN", "LEFT SEMI JOIN",
         "LEFT ANTI JOIN", "RIGHT ANTI JOIN", "ASOF LEFT JOIN"]


def fill(tpl, t, meta, rng):
    n = rng.choice(meta["num"]); k = meta["key"]; s = meta["s"]
    nul = meta["nul"] or n; g0, g1 = meta["g"][0], meta["g"][-1]
    return tpl.format(n=n, k=k, s=s, nul=nul, t=t, g0=g0, g1=g1)


def gen_shapes(seed=1, per_family=40):
    rng = random.Random(seed)
    out = []
    # A. aggregate x GROUP BY modifier x predicate (the historical cocktail skeleton)
    for _ in range(per_family * 3):
        t = rng.choice(list(TABLES)); m = TABLES[t]
        aggs = ", ".join(fill(a, t, m, rng) for a in rng.sample(AGGS, rng.randint(1, 3)))
        gb = ", ".join(m["g"][: rng.randint(1, 2)])
        mod = rng.choice(GB_MODS)
        where = rng.choice(["WHERE", "PREWHERE"]) + " " + fill(rng.choice(PREDS), t, m, rng)
        having = f" HAVING {fill(rng.choice(['count() > 1', 'sum({n}) != 0', 'min({n}) IS NOT NULL']), t, m, rng)}" if rng.random() < 0.4 else ""
        if rng.random() < 0.2:
            g0, g1 = m["g"][0], m["g"][-1]
            gs = rng.choice([f"(({g0}), ({g0}, {g1}), ())", f"(({g0}), ({g1}))", f"(({g0}, {g1}), ())"])
            tot = " WITH TOTALS" if rng.random() < 0.4 else ""
            out.append(f"SELECT {g0}, {g1}, {aggs} FROM {t} {where} GROUP BY GROUPING SETS {gs}{tot}{having} ORDER BY ALL")
        else:
            out.append(f"SELECT {gb}, {aggs} FROM {t} {where} GROUP BY {gb}{mod}{having} ORDER BY ALL")
    # F. NON-aggregate GROUP BY + WHERE: the TLPGroupBy gate (WHERE + GROUP BY, no aggregates, no HAVING).
    # Family A always carries an aggregate, so it routes to TLPAggregate and TLPGroupBy starved (40 checks).
    for _ in range(per_family * 3):  # TLPGroupBy/KeyPermutation were the lowest-share targets (3x); triple the no-agg GROUP BY seeds
        t = rng.choice(list(TABLES)); m = TABLES[t]
        gb = ", ".join(m["g"][: rng.randint(1, 2)])
        where = "WHERE " + fill(rng.choice(PREDS), t, m, rng)
        mod = rng.choice(["", "", "", "", " WITH ROLLUP", " WITH CUBE", " WITH TOTALS"])
        out.append(f"SELECT {gb} FROM {t} {where} GROUP BY {gb}{mod} ORDER BY ALL")
    # G. RICH WHERE predicates, single table, NO aggregate / NO GROUP BY: the TLP WHERE + NoREC +
    # Identity WHERE gates (historically the #1 bug-finders: TLP partitions p / NOT p / p IS NULL, so
    # NULL-logic, array, string, IN-subquery and boolean-combo predicates are where wrong results live).
    RICH_PREDS = [
        "{nul} IS NULL", "{nul} IS NOT NULL", "({n} > 0) OR ({nul} IS NULL)", "NOT ({nul} IS NULL)",
        "({n} > 0) AND NOT ({k} % 3 = 0)", "({nul} IS NULL) != ({n} < 0)", "coalesce({nul}, 0) > 0",
        "{n} BETWEEN -10 AND 10", "{k} IN (1, 2, 3, 5, 8, 13, 21)", "{k} NOT IN (SELECT {k} FROM {t} WHERE {n} < 0)",
        "{s} LIKE '%1%'", "{s} NOT LIKE 'a%'", "match({s}, '^[0-9]')", "startsWith({s}, '1') OR endsWith({s}, '2')",
        "toString({k}) = {s}", "length({s}) > 1", "{s} != '' AND {nul} IS NOT NULL", "{n} = {n}", "{n} != {n}",
        "isNaN(toFloat64({n}))", "toInt64OrNull(toString({k})) IS NOT NULL", "{k} % 2 = ({k} % 4) % 2",
        "if({nul} IS NULL, {k} % 2 = 0, {k} % 3 = 0)", "multiIf({n} > 0, 1, {n} < 0, 0, NULL) = 1",
        "({n} > 0) = ({n} >= 1)", "not({n} > 0 or {nul} is null) or {k} = 0", "{k} > (SELECT avg({k}) FROM {t})",
        "({k}, {n}) IN (SELECT {k}, {n} FROM {t} WHERE {k} % 5 = 0)", "toUInt8({k} % 2) AND toUInt8({k} % 3)",
        "greatest({n}, 0) > least({n}, 0)", "{nul} = {n}", "{nul} != {n}", "{nul} < {n} OR {nul} > {n}",
    ]
    for _ in range(per_family * 2):
        t = rng.choice(list(TABLES)); m = TABLES[t]
        pred = fill(rng.choice(RICH_PREDS), t, m, rng)
        if rng.random() < 0.3:
            pred = f"({pred}) {rng.choice(['AND', 'OR'])} ({fill(rng.choice(RICH_PREDS), t, m, rng)})"
        proj = rng.choice([f"{m['key']}", f"{m['key']}, {m['g'][0]}", f"{m['key']}, {m['num'][0]}, {m['nul'] or m['num'][0]}", "*"])
        out.append(f"SELECT {proj} FROM {t} WHERE {pred} ORDER BY ALL LIMIT 500")
    # H. PLAIN aggregate + HAVING (no modifier): the TLPHaving gate. Family A yields HAVING only 40% of
    # the time and a plain modifier 1/6 of the time, so plain-HAVING seeds were nearly absent (TLPHaving=0
    # in the plain-agg experiment) even though a single such seed does reach the oracle.
    HAVINGS = ["count() > 1", "count() >= 2", "sum({n}) != 0", "min({n}) IS NOT NULL", "max({n}) > avg({n})",
               "uniq({n}) > 1", "countIf({nul} IS NULL) > 0", "sum({n}) > (SELECT avg({n}) FROM {t})", "any({n}) IS NOT NULL",
               "count() > 1 AND min({n}) < max({n})", "argMax({n}, {k}) > 0 OR count() = 1"]
    for _ in range(per_family * 2):  # TLPHaving stuck ~3x while TLPGroupBy hit 19x: double the plain-HAVING seeds
        t = rng.choice(list(TABLES)); m = TABLES[t]
        gb = ", ".join(m["g"][: rng.randint(1, 2)])
        aggs = ", ".join(fill(a, t, m, rng) for a in rng.sample(AGGS[:12], rng.randint(1, 2)))
        where = rng.choice(["WHERE", "PREWHERE"]) + " " + fill(rng.choice(PREDS[:8]), t, m, rng)
        having = fill(rng.choice(HAVINGS), t, m, rng)
        out.append(f"SELECT {gb}, {aggs} FROM {t} {where} GROUP BY {gb} HAVING {having} ORDER BY ALL")
    # B. JOIN cocktails (with USING / ON, aggregates over joined rows, GROUP BY modifiers)
    partners = [("_r_part", "_r_left", "id"), ("_r_proj", "_r_right", "id"), ("_s1", "_s3", None),
                ("_r_part", "_r_right", "id"), ("_r_null", "_r_left", "id")]
    for _ in range(per_family * 2):
        a, b, key = rng.choice(partners); j = rng.choice(JOINS)
        cond = f"USING ({key})" if key and "ASOF" not in j else (f"ON {a}.id = {b}.id AND {a}.id >= {b}.id" if "ASOF" in j else f"ON {a}.a = {b}.id")
        ma = TABLES.get(a, TABLES["_s1"])
        agg = fill(rng.choice(AGGS), a, ma, rng)
        mod = rng.choice(GB_MODS)
        proj = rng.choice([f"{a}.{ma['g'][0]}", "*", f"{a}.{ma['key']}, {b}.id"])
        if rng.random() < 0.5:
            out.append(f"SELECT {a}.{ma['g'][0]}, {agg} FROM {a} {j} {b} {cond} GROUP BY {a}.{ma['g'][0]}{mod} ORDER BY ALL")
        else:
            out.append(f"SELECT {proj} FROM {a} {j} {b} {cond} WHERE {fill(rng.choice(PREDS[:4]), a, ma, rng)} ORDER BY ALL LIMIT 200")
    # C. correlated / scalar / EXISTS subqueries + CTEs
    for _ in range(per_family):
        t = rng.choice(list(TABLES)); m = TABLES[t]; n = rng.choice(m["num"]); k = m["key"]
        form = rng.choice([
            f"SELECT {k}, {n} FROM {t} AS o WHERE {n} > (SELECT avg({n}) FROM {t} AS i WHERE i.{m['g'][0]} = o.{m['g'][0]}) ORDER BY ALL",
            f"SELECT {k} FROM {t} AS o WHERE EXISTS (SELECT 1 FROM _r_left AS l WHERE l.id = o.{k}) ORDER BY ALL",
            f"SELECT {k} FROM {t} AS o WHERE NOT EXISTS (SELECT 1 FROM _r_right AS r WHERE r.id = o.{k} AND r.g > 5) ORDER BY ALL",
            f"WITH (SELECT max({n}) FROM {t}) AS mx SELECT {k}, {n} / mx FROM {t} WHERE {n} > 0 ORDER BY ALL",
            f"WITH cte AS (SELECT {m['g'][0]} AS gg, count() AS c FROM {t} GROUP BY gg) SELECT gg, c FROM cte WHERE c > 1 ORDER BY ALL",
            f"SELECT {m['g'][0]}, count() FROM {t} WHERE {k} IN (SELECT id FROM _r_left WHERE lv IS NOT NULL) GROUP BY {m['g'][0]} WITH TOTALS ORDER BY ALL",
            f"SELECT {k}, ({n}, {m['g'][0]}) IN (SELECT {n}, {m['g'][0]} FROM {t} WHERE {k} % 2 = 0) FROM {t} ORDER BY ALL LIMIT 100",
        ])
        out.append(form)
    # D. window functions (ordered, deterministic keys) + QUALIFY / LIMIT BY / DISTINCT ON
    for _ in range(per_family):
        t = rng.choice(list(TABLES)); m = TABLES[t]; k = m["key"]
        w = fill(rng.choice(WINDOWS), t, m, rng)
        form = rng.choice([
            f"SELECT {k}, {w} AS w FROM {t} ORDER BY ALL LIMIT 300",
            f"SELECT {k}, {w} AS w FROM {t} QUALIFY w <= 3 ORDER BY ALL",
            f"SELECT {m['g'][0]}, {k} FROM {t} ORDER BY {m['g'][0]}, {k} LIMIT 2 BY {m['g'][0]}",
            f"SELECT DISTINCT ON ({m['g'][0]}) {m['g'][0]}, {k} FROM {t} ORDER BY {m['g'][0]}, {k}",
            f"SELECT {k}, {w} AS w FROM {t} WHERE {fill(rng.choice(PREDS[:3]), t, m, rng)} ORDER BY ALL LIMIT 200",
        ])
        out.append(form)
    # E. FINAL / SAMPLE / ARRAY JOIN / WITH FILL / dictGet / -Merge state columns
    # I. EXPRESSION-RICH shapes (date/tz, decimal/wide-int, string fns, conditionals, JSON/Dynamic/
    # Variant, tuple/map/array access) over the rich tables. The rewrite oracles operate on any SELECT
    # with a WHERE; these expression classes were entirely absent from the corpus yet are historically
    # bug-prone (the toString-injective real bug was date+timezone). Prepended to the fixed list.
    # J. TYPE-BOUNDARY shapes: unusual/degenerate result types flowing into GROUP BY / DISTINCT / ORDER
    # BY keys and cross-type comparisons. Both real bugs found 2026-09-02 came from this vein (a Nothing-
    # typed key not collapsed by GROUP BY; a String-cast DateTime key mispruned by KeyCondition). The
    # DISTINCT-via-GROUP-BY and TLP-WHERE oracles operate on any SELECT, so putting edge-typed
    # expressions in the projection / WHERE feeds them directly. All deterministic (gate-safe).
    type_shapes = [
        # degenerate NULL / Nothing keys into GROUP BY (the Nullable(Nothing) collapse vein)
        "SELECT nullIf(g, g) AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT toNullable(g) AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT if(g > 1000000, g, NULL) AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT ifNull(nullIf(c, c), 'x') AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT DISTINCT coalesce(nullIf(a, a), b, a) AS e FROM _r_null ORDER BY e",
        "SELECT greatest(a, NULL) AS e, count() FROM _r_null GROUP BY e ORDER BY e",
        "SELECT least(g, NULL) AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT assumeNotNull(toNullable(g)) AS e, count() FROM _s1 GROUP BY e ORDER BY e",
        "SELECT count() FROM _r_null WHERE (a = NULL) IS NULL ORDER BY ALL",
        # cast / reinterpret round-trips as keys (the String-cast key vein)
        "SELECT CAST(id AS String) AS e, count() FROM _s4 GROUP BY e ORDER BY e",
        "SELECT reinterpretAsUInt64(reinterpretAsString(id)) AS e, count() FROM _s4 GROUP BY e ORDER BY e",
        "SELECT toLowCardinality(k) AS e, count() FROM _r_part GROUP BY e ORDER BY e",
        "SELECT CAST(en8 AS Int8) AS e, count() FROM _r_wide GROUP BY e ORDER BY e",
        "SELECT count() FROM _s4 WHERE id::String = toString(id) ORDER BY ALL",
        "SELECT count() FROM _r_wide WHERE dec128 > toDecimal128(0, 4) AND dec256 != toDecimal256(0, 4) ORDER BY ALL",
        # timezone-typed keys and cross-tz comparison (the tz-PK vein)
        "SELECT toDateTime(id, 'Asia/Tokyo') AS e, count() FROM _s4 GROUP BY e ORDER BY e",
        "SELECT count() FROM _s4 WHERE toDateTime(id) = toDateTime(id, 'UTC') ORDER BY ALL",
        "SELECT toString(toDateTime(id, 'America/New_York')) AS e, count() FROM _s4 GROUP BY e ORDER BY e",
        # dynamic/variant type-name keys
        "SELECT toTypeName(dyn) AS e, count() FROM _r_dyn GROUP BY e ORDER BY e",
        "SELECT DISTINCT variantType(var) AS e FROM _r_dyn ORDER BY e",
    ]
    expr_shapes = [
        "SELECT count() FROM _s4 WHERE toStartOfHour(dt) > '2023-01-01 00:00:00' ORDER BY ALL",
        "SELECT toTimeZone(dt, 'Asia/Tokyo') AS t, count() FROM _s4 GROUP BY t ORDER BY t",
        'SELECT count() FROM _s4 WHERE toYYYYMMDD(dt) % 2 = 0 AND dt64 < now64(3)',
        "SELECT id FROM _s4 WHERE dateDiff('day', toDate(dt), toDate('2023-06-01')) > 0 ORDER BY ALL LIMIT 300",
        'SELECT toStartOfInterval(dt, INTERVAL 6 HOUR) AS b, count() FROM _s4 GROUP BY b WITH TOTALS ORDER BY b',
        "SELECT count() FROM _r_part WHERE (d + INTERVAL 3 DAY) BETWEEN '2024-01-01' AND '2024-06-01' ORDER BY ALL",
        'SELECT toYYYYMM(d) AS m, count() FROM _r_part WHERE toDayOfWeek(d) IN (6, 7) GROUP BY m ORDER BY m',
        "SELECT count() FROM _r_wide WHERE toTimeZone(dt64, 'UTC') != dt64",
        'SELECT toStartOfDay(dt) AS dd, count() FROM _s4 GROUP BY dd ORDER BY dd LIMIT 300',
        'SELECT count() FROM _r_wide WHERE i128 < 0 AND dec128 > 0 ORDER BY ALL',
        'SELECT count(), sum(f32) FROM _r_wide WHERE dec256 != 0 AND i128 % 3 = 0',
        'SELECT id FROM _r_wide WHERE toDecimal128(dec128, 5) = dec128 ORDER BY ALL LIMIT 300',
        'SELECT en8, count() FROM _r_wide WHERE u256 > toUInt256(0) GROUP BY en8 WITH ROLLUP ORDER BY ALL',
        'SELECT count() FROM _s4 WHERE dec > 10 AND toDecimal64(dec, 2) < (dec + 1)',
        'SELECT count() FROM _s4 WHERE round(dec, 1) != dec ORDER BY ALL',
        "SELECT count() FROM _s1 WHERE substring(c, 1, 1) = '1' ORDER BY ALL",
        "SELECT count() FROM _s1 WHERE position(c, '2') > 0 OR e IS NULL",
        'SELECT lower(s) AS l, count() FROM _r_part GROUP BY l ORDER BY l',
        "SELECT count() FROM _r_part WHERE replaceAll(s, 's', 'x') != s",
        "SELECT count() FROM _r_idx WHERE splitByChar(' ', txt)[1] = 'World' ORDER BY ALL",
        "SELECT count() FROM _r_idx WHERE length(extractAll(txt, '[a-z]+')) > 1",
        "SELECT concat(c, '_', toString(g)) AS k, count() FROM _s1 GROUP BY k ORDER BY k LIMIT 300",
        "SELECT multiIf(b IS NULL, 'null', b > 0, 'pos', 'neg') AS c, count() FROM _s1 GROUP BY c ORDER BY c",
        'SELECT count() FROM _s1 WHERE if(g = 0, a > 100, a < 100) ORDER BY ALL',
        'SELECT count() FROM _r_null WHERE (coalesce(a, 0) + coalesce(b, 0)) > 0',
        "SELECT count() FROM _r_null WHERE ifNull(d, 'x') = 'x' AND assumeNotNull(a) >= 0",
        'SELECT count() FROM _s1 WHERE ((b > 0) ? (a % 2 = 0) : (a % 3 = 0)) ORDER BY ALL',
        'SELECT dynamicType(dyn) AS t, count() FROM _r_dyn WHERE dyn IS NOT NULL GROUP BY t ORDER BY t',
        "SELECT count() FROM _r_dyn WHERE dynamicType(dyn) = 'String'",
        'SELECT variantType(var) AS t, count() FROM _r_dyn GROUP BY t WITH TOTALS ORDER BY t',
        "SELECT count() FROM _r_dyn WHERE variantElement(var, 'UInt64') > 100",
        'SELECT id FROM _r_dyn WHERE js.a IS NOT NULL ORDER BY ALL LIMIT 300',
        "SELECT count() FROM _r_dyn WHERE toString(dyn) != '' AND dynamicType(dyn) != 'Float64'",
        'SELECT tup.1 AS t1, count() FROM _s4 GROUP BY t1 ORDER BY t1',
        "SELECT count() FROM _s4 WHERE mp['k0'] != '' AND tup.2 != ''",
        'SELECT count() FROM _s4 WHERE arrayExists(x -> x > 2, arr) ORDER BY ALL',
        "SELECT count() FROM _s4 WHERE has(arr, 3) OR mapContains(mp, 'k1')",
    ]
    fixed = type_shapes + expr_shapes + [
        "SELECT k, count(), any(val) FROM _r_replacing FINAL GROUP BY k ORDER BY k",
        "SELECT k, sum(cnt), sum(amt) FROM _r_summing FINAL GROUP BY k WITH TOTALS ORDER BY k",
        "SELECT k, sum(val * sign) FROM _r_collapsing FINAL GROUP BY k WITH ROLLUP ORDER BY ALL",
        "SELECT count(), uniq(k) FROM _r_replacing FINAL WHERE n IS NOT NULL",
        "SELECT k, count() FROM _r_part SAMPLE 1/2 GROUP BY k ORDER BY k",
        "SELECT count() FROM _r_part SAMPLE 0.3 OFFSET 0.2 WHERE v > 0",
        "SELECT k, count() FROM _r_part SAMPLE 1/4 WHERE n IS NULL GROUP BY k WITH CUBE ORDER BY ALL",
        "SELECT id, x, y FROM _r_nested ARRAY JOIN nest ORDER BY ALL LIMIT 300",
        "SELECT id, t.a, t.b FROM _r_nested ARRAY JOIN at AS t WHERE t.c IS NOT NULL ORDER BY ALL",
        "SELECT id, arr_el, count() OVER (PARTITION BY id) FROM _r_part ARRAY JOIN arr AS arr_el ORDER BY ALL LIMIT 300",
        "SELECT id, k, v FROM _r_nested ARRAY JOIN ma AS m, mapKeys(ma) AS k, mapValues(ma) AS v ORDER BY ALL LIMIT 200",
        "SELECT id, sumArray(aa) FROM _r_nested LEFT ARRAY JOIN aa ORDER BY ALL LIMIT 200",
        "SELECT g, count() FROM _r_proj GROUP BY g ORDER BY g WITH FILL FROM 0 TO 25",
        "SELECT d, count() FROM _r_part GROUP BY d ORDER BY d WITH FILL STEP 1",
        "SELECT id, dictGet('_r_dict', 'name', id), dictGet('_r_dict', 'weight', id) FROM _r_part WHERE id < 400 ORDER BY id",
        "SELECT dictGet('_r_dict', 'grp', id) AS grp, count(), sum(v) FROM _r_part WHERE id < 400 GROUP BY grp WITH TOTALS ORDER BY ALL",
        "SELECT p.id, p.k, j.jv FROM _r_part AS p LEFT ANY JOIN _r_join AS j ON p.id = j.k ORDER BY ALL LIMIT 200",
        "SELECT g, uniqMerge(uniq_st), sumMerge(sum_st), avgMerge(avg_st), quantilesMerge(0.5, 0.9)(q_st) FROM _r_agg GROUP BY g ORDER BY g",
        "SELECT uniqMerge(uniq_st), sumMerge(sum_st) FROM _r_agg",
        "SELECT g, finalizeAggregation(uniq_st), anyLastMerge(any_st) FROM _r_agg ORDER BY g",
        "SELECT g, uniqMerge(uniq_st) FROM _r_agg GROUP BY g WITH ROLLUP WITH TOTALS ORDER BY ALL",
        "SELECT id, dyn, dynamicType(dyn), var, variantType(var) FROM _r_dyn ORDER BY id LIMIT 300",
        "SELECT dynamicType(dyn) AS t, count() FROM _r_dyn GROUP BY t WITH TOTALS ORDER BY t",
        "SELECT id, js.a, js.b, js.nested.x FROM _r_dyn ORDER BY id LIMIT 300",
        "SELECT variantElement(var, 'UInt64') AS u, count() FROM _r_dyn GROUP BY u ORDER BY u",
        "SELECT id, dyn.UInt64, dyn.String, var.String FROM _r_dyn WHERE dynamicType(dyn) != 'Float64' ORDER BY id LIMIT 300",
        "SELECT a, b, count() FROM _r_lc GROUP BY a, b WITH CUBE ORDER BY ALL",
        "SELECT lowCardinalityKeys(a), count() FROM _r_lc GROUP BY 1 ORDER BY 1",
        "SELECT en8, count(), sum(f32), max(i128) FROM _r_wide GROUP BY en8 WITH TOTALS ORDER BY en8",
        "SELECT toStartOfHour(dt64), count() FROM _r_wide GROUP BY 1 ORDER BY 1",
        "SELECT CAST(i128, 'Decimal128(3)'), CAST(dec256, 'Float64'), CAST(d32, 'String') FROM _r_wide ORDER BY id LIMIT 200",
        "SELECT cat, low, count() FROM _r_idx WHERE hasToken(txt, 'World') GROUP BY cat, low ORDER BY ALL",
        "SELECT count() FROM _r_idx WHERE num BETWEEN -10 AND 10 AND cat IN (1, 3, 5)",
        "SELECT low, count() FROM _r_idx WHERE nn IS NULL AND txt LIKE '%gamma%' GROUP BY low WITH ROLLUP ORDER BY ALL",
        "SELECT a, count(), sum(b), avg(c) FROM _r_null GROUP BY a WITH CUBE WITH TOTALS ORDER BY ALL",
        "SELECT count(), countIf(a IS NULL), any(d), anyLast(e) FROM _r_null WHERE b IS NULL OR c > 0",
        "SELECT id, coalesce(a, 0), ifNull(d, 'none'), assumeNotNull(b) FROM _r_null WHERE a IS NOT NULL ORDER BY id LIMIT 200",
        "SELECT g, count() FROM _r_proj GROUP BY g HAVING count() > 60 ORDER BY g",
        "SELECT tag, max(val), min(f) FROM _r_proj WHERE val > 0 GROUP BY tag ORDER BY tag",
        "SELECT k, count() FROM _r_part WHERE d BETWEEN '2024-01-01' AND '2024-02-15' GROUP BY k ORDER BY k",
        "SELECT toYYYYMM(d) AS m, k, count() FROM _r_part GROUP BY m, k WITH ROLLUP ORDER BY ALL",
        "SELECT * FROM _r_part WHERE k = 'red' AND id > 100 ORDER BY id LIMIT 100",
        "SELECT k, arrayJoin(arr) AS e, count() FROM _r_part GROUP BY k, e ORDER BY ALL",
        "SELECT id, arrayMap(x -> x * 2, arr), arraySum(arr), arrayFilter(x -> x > 0, arr) FROM _r_part WHERE length(arr) > 2 ORDER BY id LIMIT 200",
        "SELECT k, groupArray(id), groupUniqArray(u) FROM _r_part WHERE id < 200 GROUP BY k ORDER BY k",
        "SELECT * FROM (SELECT k, count() AS c FROM _r_part GROUP BY k) WHERE c > 100 ORDER BY ALL",
        "SELECT k, c FROM (SELECT k, count() AS c FROM _r_part GROUP BY k WITH TOTALS) ORDER BY ALL",
        "SELECT p.k, count() FROM _r_part AS p GLOBAL IN (SELECT id FROM _r_left) GROUP BY p.k ORDER BY ALL",
    ]
    out.extend(fixed)
    return out


def cmd_shapes(args):
    cands = gen_shapes(seed=args.seed, per_family=args.per_family)
    seen, keep, bad = set(), [], 0
    for q in cands:
        if q in seen:
            continue
        seen.add(q)
        ok, msg = ch(q)
        if ok:
            keep.append(q)
        else:
            bad += 1
            if args.verbose:
                print("DROP:", q[:90], "|", msg.strip().splitlines()[-1][:100] if msg.strip() else "", file=sys.stderr)
    hdr = ("-- oracle_shapes.sql: GENERATED by bin/corpus_builder.py shapes (seed=%d). Structural cocktails\n"
           "-- (GROUP BY modifiers x JOIN kinds x correlated subqueries x windows x ARRAY JOIN x FINAL x SAMPLE x\n"
           "-- WITH FILL x dictGet x -Merge states x Dynamic/Variant/JSON) over populate(+rich) tables. Every\n"
           "-- statement validated against the reference server. The AST fuzzer layers aggregate combinators\n"
           "-- (-State/-OrDefault/-OrNull/-If/-Array/...) on top -- the historical real-bug recipe.\n" % args.seed)
    (TPL / "oracle_shapes.sql").write_text(hdr + ";\n".join(keep) + ";\n")
    print(f"shapes: {len(keep)} kept, {bad} dropped -> {TPL/'oracle_shapes.sql'}")


# ----------------------------------------------------------------------------- mine
FINGERPRINTS = {
    "combinator": r"OrDefault\(|OrNull\(|IGNORE NULLS|Distinct\(|State\(|Merge\(|ArrayIf|ForEach\(",
    "cube_rollup_totals": r"WITH CUBE|WITH ROLLUP|GROUPING SETS|WITH TOTALS",
    "correlated": r"EXISTS \(|correlated|GLOBAL IN|GLOBAL NOT IN",
    "join": r"ASOF|FULL (OUTER )?JOIN|ANTI JOIN|SEMI JOIN|ANY JOIN|CROSS JOIN|PASTE JOIN",
    "window": r"OVER \(",
    "prewhere": r"PREWHERE",
    "final": r"\bFINAL\b",
    "sample": r"\bSAMPLE\b",
    "array_join": r"ARRAY JOIN|arrayJoin",
    "lowcard": r"LowCardinality",
    "newtypes": r"Dynamic|Variant\(|\bJSON\b",
    "limitby_qualify": r"QUALIFY|LIMIT \d+ BY|DISTINCT ON",
    "with_fill": r"WITH FILL",
    "nulls_order": r"NULLS (FIRST|LAST)",
    "mutation": r"ALTER TABLE .* (UPDATE|DELETE)|lightweight",
    "projection": r"PROJECTION",
    "skip_index": r"INDEX .* TYPE",
}
ISSUE_RE = re.compile(r"github\.com/ClickHouse/ClickHouse/issues/(\d+)")
SKIP_TAGS = re.compile(r"no-fasttest|no-parallel|long|no-random-settings|no-replicated|zookeeper|distributed|s3|shard|no-tsan|no-asan|no-msan|no-ubsan|no-debug|disabled|race", re.I)


def score_test(path):
    txt = path.read_text(errors="replace")
    if len(txt) > 60_000 or len(txt) < 40:
        return None
    head = "\n".join(txt.splitlines()[:6])
    if re.search(r"^--\s*Tags?:", head, re.M) and SKIP_TAGS.search(head):
        return None
    if re.search(r"\b(system\.|INFORMATION_SCHEMA|SYSTEM |KILL |OPTIMIZE .*FINAL|ATTACH |DETACH |ReplicatedMergeTree|remote\(|cluster\(|url\(|file\(|s3\(|sleep|Kafka|RabbitMQ|Distributed\()", txt):
        return None  # env-dependent / side-effecting / not fuzzable seeds
    issues = ISSUE_RE.findall(txt)
    hits = [k for k, rx in FINGERPRINTS.items() if re.search(rx, txt)]
    if not issues and len(hits) < 2:
        return None
    n_sel = len(re.findall(r"\bSELECT\b", txt, re.I))
    return dict(path=path, issues=issues, hits=hits, score=(2 if issues else 0) + len(hits) + min(n_sel, 20) / 10.0)


def cmd_mine(args):
    scored = [s for s in (score_test(p) for p in sorted(STATELESS.glob("*.sql"))) if s]
    scored.sort(key=lambda s: -s["score"])
    print(f"mine: {len(scored)} candidate bug-fingerprint tests; validating top {args.top} on ref server ...")
    keep, dropped = [], 0
    for s in scored[: args.top]:
        txt = s["path"].read_text(errors="replace")
        # a seed is usable if its statements mostly succeed (tables it creates must materialize)
        stmts = [x.strip() for x in re.split(r";\s*\n", txt) if x.strip() and not x.strip().startswith("--")]
        if not stmts:
            continue
        ok_n = 0
        for st in stmts[:40]:
            ok, _ = ch(st, timeout=15)
            ok_n += ok
        ratio = ok_n / min(len(stmts), 40)
        if ratio >= args.min_ok:
            keep.append((s, txt))
        else:
            dropped += 1
        if args.verbose:
            print(f"  {'KEEP' if ratio >= args.min_ok else 'drop'} {ratio:.2f} {s['path'].name} issues={s['issues'][:2]} hits={s['hits']}", file=sys.stderr)
    body = ["-- known_bugs_corpus.sql: GENERATED by bin/corpus_builder.py mine. Stateless tests that reference a",
            "-- fixed GitHub issue and/or hit >=2 historical real-bug fingerprints (aggregate combinators, CUBE/",
            "-- ROLLUP/TOTALS, correlated subqueries, exotic JOINs, windows, PREWHERE, FINAL, SAMPLE, ARRAY JOIN,",
            "-- LowCardinality, Dynamic/Variant/JSON, ...), ranked by fingerprint density, validated against the",
            "-- reference server. Proven bug-prone territory -- seeded FIRST in every batch, before random tests.", ""]
    for s, txt in keep:
        body.append(f"-- ==== {s['path'].name}  issues={','.join(s['issues'][:3])}  hits={','.join(s['hits'])}")
        body.append(txt.rstrip() + ("\n" if txt.rstrip().endswith(";") else ";\n"))
    (TPL / "known_bugs_corpus.sql").write_text("\n".join(body))
    print(f"mine: kept {len(keep)}, dropped {dropped} -> {TPL/'known_bugs_corpus.sql'} "
          f"({sum(len(t) for _, t in keep)//1024} KB)")


# ----------------------------------------------------------------------------- coverage
def cmd_coverage(args):
    """Restart-robust: ProfileEvents reset on every server recycle (BATCHES_PER_RESTART), so raw
    cumulative counts are not comparable across ticks. Report each oracle's SHARE of all checks and
    the fleet-wide checks/minute rate (sum(value)/sum(uptime)), both invariant to restarts."""
    tot = {}
    up = 0
    uptime_s = 0
    for port in FLEET_PORTS:
        ok, out = ch("SELECT event, value FROM system.events WHERE event LIKE 'ASTFuzzerOracle%' FORMAT TSV", port=port, timeout=8)
        if not ok:
            continue
        up += 1
        ok2, u = ch("SELECT uptime()", port=port, timeout=8)
        # The client may print warnings ("Unknown settings: ..., skipping") on stdout; take the first numeric token.
        uptime_s += int(next((tok for tok in u.split() if tok.isdigit()), "0")) if ok2 else 0
        for line in out.splitlines():
            if "\t" in line:
                e, v = line.split("\t", 1)
                if v.strip().isdigit():
                    tot[e] = tot.get(e, 0) + int(v)
    tot["__uptime_s"] = uptime_s
    names = sorted({re.sub(r"(Checks|Mismatches)$", "", e) for e in tot if e != "ASTFuzzerOracleChecks"})
    total = tot.get("ASTFuzzerOracleChecks", 0)
    mins = max(1.0, tot.get("__uptime_s", 0) / 60.0)
    print(f"fleet instances answering: {up}/{len(FLEET_PORTS)}   total oracle checks: {total}   "
          f"summed uptime: {mins:.0f} min   rate: {total/mins:.0f} checks/min")
    print(f"{'oracle':44} {'checks':>9} {'share%':>8} {'per_min':>8} {'mismatch':>9}")
    rows = []
    for n in names:
        if n.startswith("__"):
            continue
        c = tot.get(n + "Checks", 0); m = tot.get(n + "Mismatches", 0)
        rows.append((n.replace("ASTFuzzerOracle", ""), c, m))
    for n, c, m in sorted(rows, key=lambda r: -r[1]):
        flag = "  <-- NEVER RUNS" if c == 0 else ("  <-- MISMATCH" if m else "")
        print(f"{n:44} {c:9d} {100.0*c/max(1,total):8.3f} {c/mins:8.2f} {m:9d}{flag}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("shapes"); s.add_argument("--seed", type=int, default=1); s.add_argument("--per-family", type=int, default=40); s.add_argument("-v", "--verbose", action="store_true"); s.set_defaults(fn=cmd_shapes)
    m = sub.add_parser("mine"); m.add_argument("--top", type=int, default=250); m.add_argument("--min-ok", type=float, default=0.7); m.add_argument("-v", "--verbose", action="store_true"); m.set_defaults(fn=cmd_mine)
    c = sub.add_parser("coverage"); c.set_defaults(fn=cmd_coverage)
    a = ap.parse_args(); a.fn(a)


if __name__ == "__main__":
    main()
