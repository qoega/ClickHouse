#!/bin/bash
# Resume the fuzz fleet after a benchmark window (reverses benchmark_pause.sh).
# Remove the pause flag first so the watchdog is free to help, then start the
# fleet and confirm.
set -u
# harness.py is Python-3.10-only; pin the system interpreter so a caller's venv
# (e.g. a benchmark 3.12 venv) cannot break start/status with a KeyError.
PY=/usr/bin/python3
LAB=/home/ubuntu/clickhouse/tmp/fuzz_lab
FLAG="$LAB/state/benchmark_pause.flag"
LOG="$LAB/state/benchmark_pause.log"
RUN=$(ls -1dt "$LAB"/runs/complete* 2>/dev/null | head -1 | xargs -r basename)
[ -z "$RUN" ] && { echo "no run dir"; exit 1; }

echo "[$(date -u +%FT%TZ)] RESUME requested, run=$RUN" | tee -a "$LOG"
rm -f "$FLAG"
timeout 300 "$PY" "$LAB/harness.py" cycle start  --run "$RUN" >>"$LOG" 2>&1
timeout 400 "$PY" "$LAB/harness.py" cycle status --run "$RUN" >>"$LOG" 2>&1
up=0; for f in "$LAB"/runs/"$RUN"/inst/*/server.pid; do p=$(cat "$f" 2>/dev/null); kill -0 "$p" 2>/dev/null && up=$((up+1)); done
echo "[$(date -u +%FT%TZ)] resumed; live servers now=$up (expect 11)" | tee -a "$LOG"
