#!/bin/bash
# Reversible pause of the fuzz fleet for a coordinated benchmark window.
# Order matters: drop the pause flag BEFORE stopping so the mem_watchdog (every
# 2 min) sees the flag and will not respawn the fleet during/after the stop.
# Resume with benchmark_resume.sh. Safety: the flag auto-expires after 3h in the
# watchdog, so a forgotten resume cannot strand the fleet down.
set -u
# Pin the system interpreter: harness.py is Python-3.10-only; invoking it from a
# benchmark venv (3.12) fails with a `fleet[instances]` KeyError and the stop
# silently no-ops (seen 2026-11-07). Hard-code the path so any caller/env works.
PY=/usr/bin/python3
LAB=/home/ubuntu/clickhouse/tmp/fuzz_lab
FLAG="$LAB/state/benchmark_pause.flag"
LOG="$LAB/state/benchmark_pause.log"
RUN=$(ls -1dt "$LAB"/runs/complete* 2>/dev/null | head -1 | xargs -r basename)
[ -z "$RUN" ] && { echo "no run dir"; exit 1; }

echo "[$(date -u +%FT%TZ)] PAUSE requested, run=$RUN" | tee -a "$LOG"
: > "$FLAG"   # flag first: watchdog now skips respawns
echo "[$(date -u +%FT%TZ)] pause flag set: $FLAG" | tee -a "$LOG"
timeout 240 "$PY" "$LAB/harness.py" cycle stop --run "$RUN" >>"$LOG" 2>&1
rc=$?
# confirm the fleet is down
up=0; for f in "$LAB"/runs/"$RUN"/inst/*/server.pid; do p=$(cat "$f" 2>/dev/null); kill -0 "$p" 2>/dev/null && up=$((up+1)); done
echo "[$(date -u +%FT%TZ)] cycle stop rc=$rc; live servers now=$up (expect 0)" | tee -a "$LOG"
