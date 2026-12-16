# AST Fuzzer Fleet Harness — Handover

This directory is the **fleet harness** that runs ClickHouse's AST-fuzzer **query oracles**
at scale: many ClickHouse servers, each driven by a fuzzing loop, with a memory/liveness
watchdog, crash snapshotting, daily rebuilds to master, and oracle-mismatch triage.

It was developed and operated out of a **gitignored** working directory
(`<repo>/tmp/fuzz_lab/`, where `tmp/` is in `.gitignore`), so until this commit it lived on
one machine only and was in **no branch**. This directory is that harness, extracted for
handover. The *oracle code itself* is separate and already in the repo (see
[Oracle code & branches](#oracle-code--branches)).

> **Author's note:** paths are currently **hardcoded** to `/home/ubuntu/clickhouse/tmp/fuzz_lab`
> throughout the scripts (`LAB=...`, `REPO=...`). At a new location you must update those (see
> [Porting](#porting-to-a-new-location)). Nothing here is wired into CI; it is an operator toolkit.

---

## What the harness is vs. what's already in the repo {#oracle-code--branches}

There are **two distinct oracle codebases** — do not confuse them:

**(A) The ORIGINAL oracle — MERGED to `master`, and what the live fleet fuzzes:**
- `src/Interpreters/QueryOracleChecker.{cpp,h}` — monolithic in-server oracle checker.
- `src/Interpreters/executeQuery.cpp` — AST-fuzzer oracle hooks (`executeASTFuzzerQueries`,
  `ast_fuzzer_oracle` setting, the `AST_FUZZER_ORACLE_MISMATCH` / code 906 path).
- `src/Client/BuzzHouse/Generator/QueryOracle.*` — BuzzHouse-side oracles.
- Introduced by **PR #99980** (`Merge … ast-fuzzer-oracle`) and extended by ~80 follow-up
  commits (2026-07 → 2026-12), authored mostly by Groene AI and Alexey Milovidov (plus
  Ilya Yatsishin, Pedro Ferreira, Raúl Marín). This is the merged, maintained-on-master lineage.

**(B) The `QueryOracles/` REFACTOR — NOT merged (4-PR stack, in review):**
- Extracts a modular subsystem `src/Interpreters/QueryOracles/{IOracle,OracleExec,OracleCompare,
  OracleFixture,OracleGate,OracleRegistry,OracleSettings}.*` and rewrites `QueryOracleChecker.cpp`
  (±2169/−704). **This subsystem is confirmed ABSENT from master.**
- Lives on **`oracle-pinned-settings` = PR #117187**, with the stacked **#117473 / #117474 /
  #117475** (the "4 PRs"). Maintainer-/mac-side owned and **hands-off** as of handover —
  coordinate before touching. Related local branches: `oracle-suite-{1-framework,2-identities,
  3-mutations,4-complete}`, `oracle-dispatch-refactor`, `oracle-registry`,
  `oracle-nondeterminism-gates`, and the original `ast-fuzzer-oracle` (+ dated backups).
- **If you are "taking over the oracle", (B) is almost certainly the work meant — it is unmerged.**

**json_ast parser fuzzer (a different fuzzer, structure-aware protobuf→JSON-AST→SQL):**
- `programs/local/fuzzers/json_ast_sql_execution_fuzzer.cpp` on branches
  `json-ast-sql-parser-fuzzer`, `json-ast-fuzzers-ci`, `json-ast-sql-parser-fuzzer-campaign`.
  Wired into the existing NightlyFuzzers CI. Not run by this fleet harness.

**This harness** only *drives* servers built from the above and triages what the oracle reports.

---

## Layout

```
harness.py              Fleet controller: cycle {init --name|start --run|stop --run|status --run}.
                        Creates runs/<name>/inst/NN/, renders per-instance config, launches
                        fuzzer_loop.sh per instance, tracks server.pid / fuzzer.pid.
fleet.toml              Fleet definition: 11 instances, variant mix
                        (5 release / 3 debug / 1 asan / 1 ubsan / 1 asan_ubsan / 1 tsan / 1 msan),
                        per-instance RAM caps. Keep N_INSTANCES in harness.py in sync.
lab                     Thin launcher.
bin/
  fuzzer_loop.sh        Per-instance driver: starts its server, runs the AST fuzzer with a
                        randomized ~74-setting prelude, invokes the oracle, writes
                        inst/NN/mismatches.log, snapshots crashes. Owns its server's lifecycle.
  build_variant.sh      Build one variant into <repo>/build[_<variant>]; symlinks bin/<variant>.
                        Clang-22+ required by master; auto-wipes a stale cache on compiler change
                        or when CMakeFiles was stripped.
  corpus_builder.py     Builds the fuzz corpus (shapes / mine / coverage) incl. known_bugs seeds.
  mem_watchdog.sh       Session-independent crontab watchdog (every 2 min). Keeps the fleet up and
                        memory-safe; see "Operational gotchas". THE most important ops script.
  restore_sanitizers.sh Rebuild sanitizer variants after a disk-reclaim stripped them.
  rebuild24_driver.sh   Representative daily full-rebuild driver (git update → build 7 variants at
                        reduced -j → fail-safe run swap with old-run orphan reaping). Older
                        rebuildN_* drivers were near-identical and are omitted.
  rebuild_all.sh        Build all variants in one go.
  benchmark_pause.sh    Reversible fleet pause (sets state/benchmark_pause.flag, then cycle stop).
  benchmark_resume.sh   Resume (remove flag, cycle start). Flag auto-expires in 3h in the watchdog.
  lldb_*.{sh,py}        Always-on lldb crash-forensics sidecar (symbolized crash dumps).
templates/
  server.xml.tmpl       Per-instance server config template.
  populate.sql, populate_rich.sql   Seed tables the oracles query (17-table rich schema).
  oracle_shapes.sql     Query shapes fed to the oracle.
  known_bugs/*.sql      178 regression-test seeds (known-bug queries) for the corpus.
state/
  triaged_mismatches.txt  The running triage ledger (every mismatch/crash + verdict). READ THIS.
```

**Deliberately not shipped** (ephemeral/local/regenerable): `runs/` (fleet data + crash
snapshots), `logs/`, `state/*.log`, `__pycache__/`, `*.bak*`, the `bin/<variant>` symlinks,
and `templates/known_bugs_corpus.sql` (787K, regenerate with `corpus_builder.py`).

---

## How to run (bootstrap at a new location) {#porting-to-a-new-location}

1. **Toolchain:** master needs **clang-22** (`clang-22`, `clang++-22`, `lld-22`). `build_variant.sh`
   defaults to it (override with `CC`/`CXX`).
2. **Fix paths:** every script hardcodes `LAB=/home/ubuntu/clickhouse/tmp/fuzz_lab` and
   `REPO=/home/ubuntu/clickhouse`. Point them at your checkout + harness location. (A build worktree
   `clickhouse-fuzz` was used as `REPO` so the main tree could stay on another branch.)
3. **Server config dependency:** the rendered per-instance config references a users XML
   (`ch_users_fuzz.xml` historically) that was **not in git**. Ensure `templates/server.xml.tmpl`
   and any referenced users/config file exist, else servers fail with `CANNOT_LOAD_CONFIG`.
   It also needs a `<macros>` block (shard/replica) or Replicated-table fuzzing wedges on restart.
4. **Build:** `REPO=<checkout> HARNESS_REPO=<harness-parent> bash bin/build_variant.sh release`
   (then `debug asan ubsan asan_ubsan tsan msan` as desired).
5. **Start a run:** `python3 harness.py cycle init --name run1` then
   `python3 harness.py cycle start --run run1`. Use **Python 3.10** (harness.py is 3.10-only;
   a 3.12 venv throws a `fleet[instances]` KeyError and silently no-ops).
6. **Install the watchdog** (crontab, session-independent):
   `*/2 * * * * <harness>/bin/mem_watchdog.sh`. Without it, a memory spike OOM-reboots the box.
7. **Check status:** `python3 harness.py cycle status --run run1`; mismatches land in
   `runs/run1/inst/NN/mismatches.log`, crash snapshots in `runs/run1/crashes/`.

Instance NN listens on TCP `19200 + NN*10` (inst 00→19200, 01→19210, …, 10→19300).

---

## Operational gotchas (hard-won; the box is memory/disk constrained)

- **Memory:** the fleet runs under a capped cgroup (`cron.service`). The watchdog reaps
  root-owned orphans, self-heals cgroup escapees, bounces on low `MemAvailable` / cgroup-anon
  pressure. Do **not** re-tune `max_server_memory_usage_to_ram_ratio` (it reads the shared
  cgroup). A foreign benchmark shares `user-1000.slice` (40G cap); session-launched
  `cycle start`s land fuzzer loops there and get OOM-killed — the watchdog now moves fuzzer-loop
  pids into `cron.service` and `cycle start`s dead loops. Never `cycle start` as root (servers
  refuse root against ubuntu-owned data).
- **Disk:** the box fills from external workloads. Fast reclaim without disrupting the fleet:
  strip build **object trees** (`src contrib cargo base external CMakeFiles`) while KEEPING
  `programs/clickhouse` — frees ~100G, next rebuild just becomes clean. Deleting old `runs/*`
  frees ~0 until you **kill orphaned old-run servers holding deleted inodes**
  (`ls -l /proc/*/exe | grep deleted`) — that was the real recurring disk trap.
- **Crash triage:** replay the **real** mutated query (`server.log` `executeQuery: (internal)`
  under the fatal `query_id`), not `repro_hint.sql` (the seed). **Replay with the run's knobs** —
  the mismatch header's `compat=<ver>` and prelude settings — before concluding "no repro"; some
  bugs only fire under e.g. `SETTINGS compatibility='24.12'`. After a rebuild, `bin/<variant>`
  points at the NEW binary, so "doesn't reproduce" can mean "already fixed" — check the crashing
  binary. Never wipe an un-triaged crash snapshot; reduce on a throwaway, never a live instance.

---

## Triage: known false-positive families (note-only)

The oracle produces structural false positives the operator classifies and skips. Current list
(see `state/triaged_mismatches.txt` for instances):
`2-query-race / table-mutation`, `assumeNotNull-on-NULL`, `NaN-in` (e.g. `0/x`→NaN in DISTINCT),
`state-combinator`, `window-ORDER-BY-ties` (lead/lag over non-total-order ORDER BY),
`nested-limit-no-orderby`, `layout-virtual-column`, `distinct-cube`, `outerjoin-const` (#106923),
`hasToken` (#117077), GROUPING-SETS over a distributed/cluster subquery (#136072, fix #136150),
FULL-JOIN-USING `r.lc` LowCardinality leak (#118986), and UBSan **unsigned-integer-overflow in
hash mixing** (`0x9e3779b9…`; benign — the fuzz ubsan build lacks CI's suppressions).

## Real bugs this campaign found (sample)

Silent wrong-results / aborts confirmed on master and written up (not auto-filed; campaign rule
was no PRs): `toString(x,tz)` wrongly injective in GROUP BY; `=` over `CAST(... AS String)` PK in
wrong timezone dropping rows; GROUP BY not collapsing a `Nullable(Nothing)` key; `optimize_rewrite
_aggregate_function_with_if` defeating short-circuit → Division by zero; correlated-subplan +
`query_plan_convert_join_to_in` LOGICAL_ERROR; `* APPLY (lambda)` over JOIN USING wrong column;
DISTINCT not dedup'ing NULL `multiIf`; RIGHT JOIN + `assumeNotNull` WHERE row loss;
`linearizeActions` `front()` on empty args abort; `bloom_filter`/`has(FixedString)` false-negative;
`match(LowCardinality)` prune SIGSEGV; GROUPING SETS + cluster IN-subquery LOGICAL_ERROR (#136072);
WindowTransform block-structure mismatch under old `compatibility` (#130694). Known-open
rediscoveries: `IN(nan)` (#116927), partition-prune `IS NULL` (fixed #127755/#121154).

---

## Operator knowledge base

Deep operational state lived in the operator's agent memory (not in this repo). If continuing the
campaign, carry over the equivalents of these notes: fleet mem/cgroup caps & watchdog behavior,
the disk-reclaim and orphan-inode procedures, the daily-rebuild/run-swap flow, the per-family FP
rationales, and the confirmed-bug write-ups (each had a minimal repro). `state/triaged_mismatches.txt`
is the on-disk ledger and is the best starting point.
