#!/bin/bash
# Per-instance fuzzer loop. Expects these env vars (set by harness.py):
#   PORT           — TCP port of the target server
#   INST_DIR       — instance directory (tmp/fuzz_lab/inst/NN)
#   BIN            — full path to clickhouse binary
#   CORPUS         — path to the curated oracle_merged_queries.sql
#   STATELESS_DIR  — path to tests/queries/0_stateless (random-sample source)
#   FLEET_DIR      — tmp/fuzz_lab (for state/mismatches.persistent.log)
#   RAM_CAP_BYTES  — client-side memory cap
#
# Batch model (2026-06-09 redesign):
#   * --ignore-error: a failing seed no longer aborts the batch; previously
#     every batch died at the first broken seed and most of the corpus
#     never executed.
#   * Oracle mismatches are detected by grepping the client output for the
#     error text, NOT via exit codes: AST_FUZZER_ORACLE_MISMATCH is error
#     code 905 and the plain client exits 905 % 256 = 137, which collides
#     with SIGKILL/OOM. (The _exit(49) convention only exists in the
#     client-side fuzz loop, which we don't use.)
#   * Corpus blocks (curated / oracle-shapes / each stateless file) are
#     shuffled per batch and the batch is bounded by BATCH_TIMEOUT, so over
#     many batches every part of the corpus gets fuzzed instead of only the
#     head of a fixed-order file.
#   * Per-batch randomization mirroring CI: random session settings prelude,
#     random --compatibility (flips hundreds of setting defaults), and
#     occasional --ast_fuzzer_any_query=1 (DDL/INSERT fuzzing).

set -u

: "${PORT:?}"
: "${INST_DIR:?}"
: "${BIN:?}"
: "${CORPUS:?}"
: "${FLEET_DIR:?}"
: "${RAM_CAP_BYTES:?5368709120}"
: "${STATELESS_DIR:=/home/ubuntu/clickhouse/tests/queries/0_stateless}"

: "${BATCH_FILES:=12}"           # random stateless tests per batch (was 40 = 57.5% of seeds, the unchanged pre-deploy mix that diluted the shapes)
: "${AST_FUZZER_RUNS:=100}"      # fuzz mutants per seed query
: "${BATCH_TIMEOUT:=2400}"       # seconds before a batch is cut (timeout(1))
: "${BATCHES_PER_RESTART:=10}"   # server recycle cadence (see below)

ORACLE_SHAPES=/home/ubuntu/clickhouse/tmp/fuzz_lab/templates/oracle_shapes.sql
POPULATE=/home/ubuntu/clickhouse/tmp/fuzz_lab/templates/populate.sql
POPULATE_RICH=/home/ubuntu/clickhouse/tmp/fuzz_lab/templates/populate_rich.sql

STATUS_LOG="$INST_DIR/status.log"
RUNS_DIR="$INST_DIR/logs/runs"
SHARDS_DIR="$INST_DIR/logs/shards"
mkdir -p "$RUNS_DIR" "$SHARDS_DIR"

RUN=$(wc -l < "$STATUS_LOG" 2>/dev/null || echo 0)

# Pick one item from the arguments uniformly at random.
rnd_pick() { local n=$#; local i=$((RANDOM % n + 1)); echo "${!i}"; }

# Emit a random settings prelude: each pooled setting is included with
# probability 1/3, with a random value. All of these only change HOW a query
# executes, never the correct result, so oracle comparisons (which run
# within the same session) stay valid.
emit_settings_prelude() {
    (( RANDOM % 3 == 0 )) && echo "SET max_threads = $(rnd_pick 1 2 4);"
    (( RANDOM % 3 == 0 )) && echo "SET max_block_size = $(rnd_pick 31 100 1024 8192 65536);"
    (( RANDOM % 3 == 0 )) && echo "SET join_algorithm = '$(rnd_pick hash parallel_hash grace_hash partial_merge full_sorting_merge auto)';"
    (( RANDOM % 3 == 0 )) && echo "SET group_by_two_level_threshold = $(rnd_pick 1 100000);"
    (( RANDOM % 3 == 0 )) && echo "SET group_by_two_level_threshold_bytes = $(rnd_pick 1 50000000);"
    (( RANDOM % 3 == 0 )) && echo "SET optimize_aggregation_in_order = $(rnd_pick 0 1);"
    (( RANDOM % 3 == 0 )) && echo "SET optimize_read_in_order = $(rnd_pick 0 1);"
    (( RANDOM % 3 == 0 )) && echo "SET max_bytes_before_external_group_by = $(rnd_pick 0 1000000);"
    (( RANDOM % 3 == 0 )) && echo "SET max_bytes_before_external_sort = $(rnd_pick 0 1000000);"
    (( RANDOM % 3 == 0 )) && echo "SET compile_expressions = $(rnd_pick 0 1);"
    (( RANDOM % 3 == 0 )) && echo "SET min_count_to_compile_expression = $(rnd_pick 0 3);"
    (( RANDOM % 3 == 0 )) && echo "SET optimize_move_to_prewhere = $(rnd_pick 0 1);"
    (( RANDOM % 3 == 0 )) && echo "SET use_uncompressed_cache = $(rnd_pick 0 1);"
    # ---- 2026-09-05 extension: baseline diversity (each with probability 1/4). ----
    # Still execution-strategy only: planner/analyzer optimization on/off flags,
    # tiny blocks, spill/merge thresholds, storage read paths. None changes the
    # correct result, so every same-session oracle comparison stays sound; a
    # differing result under any of them IS the bug (the mismatch message lists
    # the active non-default settings for reproduction).
    (( RANDOM % 4 == 0 )) && echo "SET max_block_size = $(rnd_pick 7 13 100);"
    (( RANDOM % 4 == 0 )) && echo "SET max_threads = $(rnd_pick 3 8);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_enable_optimizations = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_filter_push_down = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_remove_redundant_sorting = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_remove_redundant_distinct = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_read_in_order = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_aggregation_in_order = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_lift_up_array_join = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_push_down_limit = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_split_filter = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_execute_functions_after_sorting = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_reuse_storage_ordering_for_window_functions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_lift_up_union = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_convert_outer_join_to_inner_join = $(rnd_pick 0 1);"
    # query_plan_convert_join_to_in removed 2026-09-08: crashes every aggregating correlated subquery
    # (finding #6, LOGICAL_ERROR -> abort on debug/sanitizer; 3 kills in 16 h). Re-enable after the upstream fix.
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_join_swap_table = $(rnd_pick auto false true);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_use_new_logical_join_step = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_optimize_join_order_limit = $(rnd_pick 0 1 10);"
    (( RANDOM % 4 == 0 )) && echo "SET query_plan_join_shard_by_pk_ranges = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_use_projections = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_use_implicit_projections = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET use_skip_indexes = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_rewrite_aggregate_function_with_if = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_rewrite_sum_if_to_count_if = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_injective_functions_in_group_by = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_group_by_function_keys = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_group_by_constant_keys = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_trivial_count_query = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_functions_to_subcolumns = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_syntax_fuse_functions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_if_chain_to_multiif = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_multiif_to_if = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_arithmetic_operations_in_aggregate_functions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_uniq_to_count = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_normalize_count_variants = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_move_functions_out_of_any = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_or_like_chain = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_redundant_functions_in_order_by = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_extract_common_expressions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_substitute_columns = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_append_index = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_time_filter_with_preimage = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_rewrite_array_exists_to_has = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_rewrite_regexp_functions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_min_equality_disjunction_chain_length = $(rnd_pick 1 3 100);"
    (( RANDOM % 4 == 0 )) && echo "SET optimize_skip_merged_partitions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET enable_optimize_predicate_expression = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET enable_vertical_final = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET do_not_merge_across_partitions_select_final = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET split_parts_ranges_into_intersecting_and_non_intersecting_final = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET compile_aggregate_expressions = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET min_count_to_compile_aggregate_expression = $(rnd_pick 0 3);"
    (( RANDOM % 4 == 0 )) && echo "SET aggregation_in_order_max_block_bytes = $(rnd_pick 1 1000 50000000);"
    (( RANDOM % 4 == 0 )) && echo "SET read_in_order_two_level_merge_threshold = $(rnd_pick 0 1 100);"
    (( RANDOM % 4 == 0 )) && echo "SET max_streams_to_max_threads_ratio = $(rnd_pick 1 4);"
    (( RANDOM % 4 == 0 )) && echo "SET merge_tree_min_rows_for_concurrent_read = $(rnd_pick 1 163840);"
    (( RANDOM % 4 == 0 )) && echo "SET min_bytes_to_use_direct_io = $(rnd_pick 0 1);"
    (( RANDOM % 4 == 0 )) && echo "SET max_rows_in_set_to_optimize_join = $(rnd_pick 0 1 100000);"
    (( RANDOM % 4 == 0 )) && echo "SET parallel_hash_join_threshold = $(rnd_pick 0 100000);"
    (( RANDOM % 4 == 0 )) && echo "SET min_joined_block_size_rows = $(rnd_pick 1 65409);"
    (( RANDOM % 4 == 0 )) && echo "SET max_joined_block_size_rows = $(rnd_pick 1 7 65409);"
    (( RANDOM % 4 == 0 )) && echo "SET cross_join_min_rows_to_compress = $(rnd_pick 1 10000000);"
    return 0
}

while true; do
    [ -f "$INST_DIR/.stopped" ] && { echo "[$(date +%H:%M:%S)] .stopped marker set; exiting loop" >> "$STATUS_LOG"; exit 0; }

    if ! "$BIN" client --port "$PORT" -q "SELECT 1" >/dev/null 2>&1; then
        echo "[$(date +%H:%M:%S)] server not up" >> "$STATUS_LOG"
        sleep 5
        continue
    fi

    RUN=$((RUN + 1))
    OUT="$RUNS_DIR/run_${RUN}.log"

    # ---- Build this batch's corpus -------------------------------------
    # populate.sql and the settings prelude always come first; after that,
    # the curated corpus, the oracle-shapes corpus, and each random
    # stateless file are independent blocks concatenated in random order.
    SHARD_FILE="$SHARDS_DIR/shard_${RUN}.sql"
    SHARD_LIST="$SHARDS_DIR/shard_${RUN}.list"

    PRELUDE=$(emit_settings_prelude)
    {
        echo "-- prelude"
        echo "$PRELUDE"
        cat "$POPULATE"
        [ -f "$POPULATE_RICH" ] && cat "$POPULATE_RICH"
    } > "$SHARD_FILE"

    # ---- Seeds: KNOWN-BUG tests + RICH oracle shapes FIRST, then random stateless tests --------
    # Why: 48 oracles on a starved corpus found 0 new correctness bugs. Every historical real bug
    # came from the query-rewrite oracles chewing on exotic structural shapes (GROUP BY modifiers x
    # JOINs x correlated subqueries x PREWHERE ...). Those seeds must be PRESENT IN EVERY BATCH, not
    # occasionally sampled, and come first so a batch cut by BATCH_TIMEOUT still fuzzed them.
    # Rotation (by RUN) walks the whole shape pool across batches instead of repeating one slice.
    KNOWN_DIR=/home/ubuntu/clickhouse/tmp/fuzz_lab/templates/known_bugs
    : "${KNOWN_PER_BATCH:=14}"      # known-bug test files per batch (random from the curated pool)
    : "${SHAPES_PER_BATCH:=300}"    # oracle_shapes statements per batch (rotated window; 1 stmt/line). 80 was 5.4% of seeds -> dilution; shapes reach oracles at ~3%/mutation so volume pays
    {
        [ -f "$CORPUS" ] && { echo "-- $CORPUS"; cat "$CORPUS"; echo; }
        if [ -f "$ORACLE_SHAPES" ]; then
            total=$(grep -vc '^--' "$ORACLE_SHAPES"); [ "$total" -gt 0 ] || total=1
            start=$(( (RUN * SHAPES_PER_BATCH) % total ))
            echo "-- $ORACLE_SHAPES [rotated window start=$start n=$SHAPES_PER_BATCH of $total]"
            grep -v '^--' "$ORACLE_SHAPES" | awk -v s="$start" -v n="$SHAPES_PER_BATCH" -v t="$total" \
                'NR>s && NR<=s+n {print} (s+n>t) && NR<=s+n-t {print}'
            echo
        fi
        if [ -d "$KNOWN_DIR" ]; then
            ls "$KNOWN_DIR"/*.sql 2>/dev/null | sort -R | head -n "$KNOWN_PER_BATCH" | while IFS= read -r f; do
                echo "-- $f"; cat "$f"; echo
            done
        fi
    } >> "$SHARD_FILE"
    # then the random stateless sample (shuffled among themselves)
    find "$STATELESS_DIR" -maxdepth 1 -type f -name '*.sql' 2>/dev/null \
        | sort -R | head -n "$BATCH_FILES" > "$SHARD_LIST"
    while IFS= read -r f; do
        echo "-- $f"
        cat "$f"
        echo
    done < "$SHARD_LIST" >> "$SHARD_FILE"

    # ---- Per-batch client knobs ----------------------------------------
    EXTRA_FLAGS=()
    KNOBS="runs=$AST_FUZZER_RUNS"
    if (( RANDOM % 5 < 2 )); then
        COMPAT=$(rnd_pick 24.3 24.8 24.12 25.3 25.8 26.3)
        EXTRA_FLAGS+=("--compatibility=$COMPAT")
        KNOBS="$KNOBS compat=$COMPAT"
    fi
    # any_query batches fuzz DDL/INSERT/ALTER too. Async side effects
    # (mutations with mutations_sync=0, inserts) can land BETWEEN the
    # oracle's reference and rewritten executions, so result comparison is
    # meaningless there — any_query batches hunt crashes, oracle stays off.
    ORACLE_FLAG="--ast_fuzzer_oracle=1"
    if (( RANDOM % 4 == 0 )); then
        EXTRA_FLAGS+=("--ast_fuzzer_any_query=1")
        ORACLE_FLAG="--ast_fuzzer_oracle=0"
        KNOBS="$KNOBS any_query=1 oracle=0"
    fi
    [ -n "$PRELUDE" ] && KNOBS="$KNOBS prelude=$(echo "$PRELUDE" | grep -c 'SET')"

    timeout -k 10 "$BATCH_TIMEOUT" "$BIN" client --port "$PORT" \
        --max_execution_time=10 \
        --max_memory_usage="$RAM_CAP_BYTES" \
        --stacktrace \
        --ignore-error \
        --ast_fuzzer_runs="$AST_FUZZER_RUNS" \
        "$ORACLE_FLAG" \
        "${EXTRA_FLAGS[@]}" \
        --queries-file "$SHARD_FILE" \
        2>&1 | head -c 209715200 > "$OUT"
    # Cap each batch log at 200 MB: a single pathological fuzzed query (huge
    # result or --ignore-error stacktrace spam) could otherwise balloon one
    # run log to multiple GB, and with ~100 retained logs across 15 instances
    # that fills the disk (ENOSPC kills the whole fleet). head closing the pipe
    # also stops the runaway batch early. Preserve the client's exit code (not
    # head's) for the status line below.
    EC=${PIPESTATUS[0]}
    echo "[$(date +%H:%M:%S)] Run=$RUN exit=$EC $KNOBS files=$(wc -l < "$SHARD_LIST" 2>/dev/null || echo ?)" >> "$STATUS_LOG"

    # ---- Oracle-mismatch detection (grep, NOT exit codes) --------------
    MISM_COUNT=$(grep -ac "oracle mismatch" "$OUT" 2>/dev/null | head -1)
    MISM_COUNT=${MISM_COUNT:-0}
    if [ "$MISM_COUNT" -gt 0 ]; then
        # AST_FUZZER_ORACLE_MISMATCH is error code 906 (was 905 before an error
        # code was inserted ahead of it). Anchor on the stable message text so a
        # future renumbering can never blank out the block again.
        BLOCK=$(grep -aB 2 -A 40 "oracle mismatch!" "$OUT" | head -200)
        # Known-family tagging keeps the persistent log triage-able.
        FAMILY="UNCLASSIFIED"
        # Classify ONLY against the actual oracle query lines, not the whole
        # 200-line block: the block includes ~40 trailing lines of stack trace
        # and the next query's trace, whose stray keywords (FINAL, system.,
        # WITH FILL, ...) otherwise mis-tag an unrelated real mismatch as a
        # "known" family and hide it. These labels bound the compared queries.
        # Older metamorphic oracles label the compared queries (Reference /
        # Partitioned / ...); the newer ones (skip-index-equivalence,
        # setting-flip-sweep) print the query on the "vs ...: SELECT" diff line
        # and the "the actual reproducer" line. Include all of them so every
        # oracle's query text is available for family tagging, but still exclude
        # stack-trace lines.
        QLINES=$(echo "$BLOCK" | grep -aE '(Reference|Partitioned|Wrapped|Optimized|Unoptimized|Metamorphic|Default|With|variant) |the actual reproducer\)?:|vs .*: SELECT')
        echo "$QLINES" | grep -aq "WITH TOTALS" && FAMILY="known-totals-leak (tmp/totals_leak_repro)"
        echo "$QLINES" | grep -aq "remove_redundant_distinct\|WITH CUBE\|WITH ROLLUP\|GROUPING SETS" && FAMILY="known-distinct-cube (tmp/distinct_cube_repro)"
        echo "$QLINES" | grep -aqE "hasToken|hasAnyToken|hasAllToken|hasPhrase|searchAny|searchAll|_r_text|tab_fully|tab_partially" && FAMILY="known-hastoken-textindex (#117077 text-index preprocessor)"
        echo "$QLINES" | grep -aqE "\bnan\b|\binf\b|t_minmax_float|negate_nan|_r_minmax" && FAMILY="known-nan-minmax (tmp/nan_minmax_repro)"
        echo "$QLINES" | grep -aqE "map_test_index|bf_tokenbf_map|mapKeys|mapValues|_r_map\\b" && FAMILY="known-mapbloom (tmp/mapkeys_bloom_repro)"
        echo "$QLINES" | grep -aqE "(RIGHT|LEFT|FULL) JOIN" && echo "$QLINES" | grep -aq "AS y) AS b ON y = x\|SELECT 1, \*" && FAMILY="known-outerjoin-const (tmp/rightjoin_const_repro #106923)"
        echo "$QLINES" | grep -aq "QUALIFY" && echo "$QLINES" | grep -aq "RIGHT JOIN" && FAMILY="known-joinengine-qualify (tmp/joinengine_qualify_repro)"
        echo "$QLINES" | grep -aq "timeSeries" && FAMILY="known-timeseries-aggregate (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aq "WITH FILL" && FAMILY="known-withfill (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aq "REPLACE (" && FAMILY="suspect-replace-transformer (NOT auto-cleared: verify — pattern is only REPLACE ( in projection)"
        echo "$QLINES" | grep -aqE "f32 IN \(SELECT (DISTINCT )?f32 FROM _r_wide" && FAMILY="known-nan-in (#116927 open; f32 has nan for id=0)"
        echo "$QLINES" | grep -aqi "AssumeInjective" && FAMILY="known-assumeinjective (oracle gate, fixed in source 2026-09-06)"
        echo "$QLINES" | grep -aqE "_part_(offset|starting_offset|granule_offset|index|uuid|data_version)|_block_(number|offset)|[ ,]_part[ ,)]" && FAMILY="known-layout-virtual-column (oracle gate, fixed in source 2026-09-10)"
        echo "$QLINES" | grep -aq "DISTINCT-via-GROUP-BY oracle mismatch" && echo "$QLINES" | grep -aqE "(UUIDNumToString|UUIDStringToNum|toFixedString)\([^;]*NULL" && FAMILY="known-finding-2-nullable-nothing-groupby (REAL, unfiled; optimize_injective_functions_in_group_by)"
        echo "$QLINES" | grep -aq "use_query_condition_cache=0 (" && FAMILY="suspect-query-condition-cache (NOT auto-cleared: cache-key family #117308/#117186/#117203; verify)"
        echo "$QLINES" | grep -aqE "array[A-Za-z]*\((generateUUIDv4|generateUUIDv7|generateSnowflakeID|generateULID|rand[A-Za-z0-9]*|now[A-Za-z0-9]*|today)[,)]" && FAMILY="known-nondet-fn-name-arg (oracle gate, fixed in source 2026-09-06)"
        echo "$QLINES" | grep -aqE "OVER \((ROWS|RANGE|PARTITION BY [^)]*\))" && ! echo "$QLINES" | grep -aqE "OVER \([^)]*ORDER BY" && FAMILY="known-window-no-orderby (oracle gate, fixed in source 2026-09-06)"
        echo "$QLINES" | grep -aqE "\(SELECT [^;]* LIMIT -?[0-9]+(, ?[0-9]+)?\)" && FAMILY="known-nested-limit-no-orderby (oracle gate, fixed in source 2026-09-06)"
        echo "$QLINES" | grep -aqE "[a-zA-Z]State(Distinct|If|OrDefault|OrNull|Array|Map|Merge)*\(" && FAMILY="known-state-combinator (oracle gate, fixed in source 2026-09-06)"
        echo "$QLINES" | grep -aqE " FINAL( |$|\))" && FAMILY="known-final-nondistributive (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aqE "mannWhitneyUTest|studentTTest|welchTTest|meanZTest|kolmogorovSmirnovTest|rankCorr|theilsU|cramersV|contingency|categoricalInformationValue" && FAMILY="known-stat-test-aggregate (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aqE "system\.|INFORMATION_SCHEMA\." && FAMILY="known-systemtable-cte (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aq "constraint_test" && FAMILY="known-constraint-assume (oracle gate, fixed in source)"
        echo "$QLINES" | grep -aq "dist_\|Distributed" && FAMILY="known-distributed (oracle gate, fixed in source)"
        # A batch can produce several distinct mismatches; the single FAMILY
        # above is last-match-wins, so a NEW family co-occurring with a known
        # one would be hidden. Guard against that: if a predicate-bearing
        # mismatch query matches NONE of the known family keywords, force
        # UNCLASSIFIED so the batch is always investigated.
        #
        # Check only the predicate-bearing lines (Partitioned / Metamorphic /
        # Wrapped / Optimized / Unoptimized / variant). The bare "Reference
        # query" is the oracle's predicate-STRIPPED form (e.g.
        # `SELECT count() FROM tab`), which by construction never carries the
        # predicate keyword (hasAllTokens / inf / ...), so checking it would
        # false-flag every predicate-based known family as "unrecognized".
        KNOWN_RE='tab_fully|tab_partially|_r_text|_r_map|_r_join|_r_skip_str|WITH TOTALS|remove_redundant_distinct|WITH CUBE|WITH ROLLUP|GROUPING SETS|hasToken|hasAnyToken|hasAllToken|hasPhrase|searchAny|searchAll|nan|t_minmax_float|\binf\b|negate_nan|_r_minmax|map_test_index|bf_tokenbf_map|mapKeys|mapValues|(RIGHT|LEFT|FULL) JOIN|QUALIFY|timeSeries|WITH FILL|REPLACE \(| FINAL|mannWhitneyUTest|studentTTest|welchTTest|meanZTest|kolmogorovSmirnovTest|rankCorr|theilsU|cramersV|contingency|categoricalInformationValue|system\.|INFORMATION_SCHEMA\.|dist_|Distributed|constraint_test'
        if echo "$QLINES" | grep -aE '(Partitioned|Metamorphic|Wrapped|Optimized|Unoptimized|variant) ' | grep -avqE "$KNOWN_RE"; then
            FAMILY="UNCLASSIFIED (mixed: had $FAMILY + an unrecognized mismatch)"
        fi
        {
            echo "=== MISMATCH inst=$(basename "$INST_DIR") run=$RUN time=$(date +%Y-%m-%dT%H:%M:%S) count=$MISM_COUNT family=$FAMILY knobs=[$KNOBS] ==="
            echo "$BLOCK"
            echo ""
        } >> "$INST_DIR/mismatches.log"
        (
            flock -x 200
            {
                echo "=== MISMATCH inst=$(basename "$INST_DIR") run=$RUN time=$(date +%Y-%m-%dT%H:%M:%S) count=$MISM_COUNT family=$FAMILY knobs=[$KNOBS] ==="
                echo "$BLOCK"
                echo ""
            } >> "$FLEET_DIR/state/mismatches.persistent.log"
        ) 200> "$FLEET_DIR/state/mismatches.persistent.log.lock"
        # Preserve the full batch artifacts for any unclassified family.
        if [ "$FAMILY" = "UNCLASSIFIED" ]; then
            KEEP_DIR="$INST_DIR/mismatch_artifacts/run_${RUN}"
            mkdir -p "$KEEP_DIR"
            cp "$OUT" "$SHARD_FILE" "$KEEP_DIR/" 2>/dev/null || true
        fi
    fi

    # Rotate run logs + shard artifacts: keep only the most recent 30/20.
    # (Was 100/50; lowered with the 200 MB per-log cap above to bound total
    # disk use — 30 logs x 200 MB x 15 instances worst case, realistically far
    # less — after the fleet filled the 2 TB root and died with ENOSPC.)
    ls -t "$RUNS_DIR"/run_*.log 2>/dev/null | tail -n +31 | xargs -r rm -f
    ls -t "$SHARDS_DIR"/shard_*.sql 2>/dev/null | tail -n +21 | xargs -r rm -f
    ls -t "$SHARDS_DIR"/shard_*.list 2>/dev/null | tail -n +21 | xargs -r rm -f

    # Cap the unbounded sibling logs. The server's own logger rotates
    # server.log/error.log (size/count in config.xml), but stdout.log,
    # stderr.log and this loop's fuzzer_loop.log are raw fds opened by the
    # harness and NEVER rotate — a debug/sanitizer build firehoses stderr
    # (asserts, *Sanitizer reports, stacktraces) and one instance reached
    # 186 GB, filling the 2 TB root and killing the whole fleet with ENOSPC.
    # Truncate in place when > 300 MB (frees space even with the writer's fd
    # still open). server.log is excluded — the server manages its rotation.
    for L in "$INST_DIR/logs/stderr.log" "$INST_DIR/logs/stdout.log" "$INST_DIR/logs/fuzzer_loop.log"; do
        [ -f "$L" ] && [ "$(stat -c %s "$L" 2>/dev/null || echo 0)" -gt 314572800 ] && : > "$L"
    done

    # Every BATCHES_PER_RESTART batches, recycle the *server* (not this
    # fuzzer loop — that would suicide). Exercises the server-start path and
    # clears accumulated server-side state.
    if (( BATCHES_PER_RESTART > 0 )) && (( RUN % BATCHES_PER_RESTART == 0 )); then
        echo "[$(date +%H:%M:%S)] rotation-restart: drain + recycle server" >> "$STATUS_LOG"

        "$BIN" client --port "$PORT" \
            --connect_timeout 2 --receive_timeout 5 \
            -q "KILL QUERY WHERE 1 SYNC" >/dev/null 2>&1 || true

        SRV_PID=$(cat "$INST_DIR/server.pid" 2>/dev/null || echo "")
        if [ -n "$SRV_PID" ] && kill -0 "$SRV_PID" 2>/dev/null; then
            kill -TERM "$SRV_PID" 2>/dev/null || true
            for i in $(seq 1 30); do
                kill -0 "$SRV_PID" 2>/dev/null || break
                sleep 1
            done
            if kill -0 "$SRV_PID" 2>/dev/null; then
                kill -KILL "$SRV_PID" 2>/dev/null || true
                echo "[$(date +%H:%M:%S)] rotation-restart: SIGKILL (drain+SIGTERM did not exit in 30s)" >> "$STATUS_LOG"
            fi
        fi

        if [ -n "${HARNESS_PY:-}" ] && [ -n "${INST_N:-}" ]; then
            if [ -n "${RUN_ID:-}" ]; then
                python3 "$HARNESS_PY" cycle start --inst "$INST_N" --run "$RUN_ID" >> "$STATUS_LOG" 2>&1 || true
            else
                python3 "$HARNESS_PY" start --inst "$INST_N" >> "$STATUS_LOG" 2>&1 || true
            fi
            echo "[$(date +%H:%M:%S)] rotation-restart: done" >> "$STATUS_LOG"
        else
            echo "[$(date +%H:%M:%S)] rotation-restart: server killed but no HARNESS_PY/INST_N to restart — relying on watchdog" >> "$STATUS_LOG"
        fi
    fi
done
