#!/bin/bash
# Rebuild all 7 fleet variants, max 3 concurrent to bound memory.
set -u
REPO="/home/ubuntu/clickhouse"
FL="$REPO/tmp/fuzz_lab"
LOG="$FL/state/rebuild_all.log"
: > "$LOG"
echo "[$(date '+%F %T')] REBUILD_ALL_START head=$(cd $REPO && git rev-parse --short HEAD)" >> "$LOG"

# --- rebuild-time memory relief ------------------------------------------------
# A full rebuild runs clang (user.slice, cap 40G) WHILE the fleet runs (cron.service,
# cap 78G). Even with -j12 (build ~18G), park the heaviest sanitizer instances for the
# duration so build+fleet can't oversubscribe RAM and OOM-reboot the box (seen 2026-08-17).
# The fleet keeps fuzzing on the remaining instances; these are restored when the build
# finishes (trap fires even on failure/kill). The watchdog respects .stopped (EXPECTED=11-held),
# so it won't respawn them mid-build. Per user (2026-08-19): run ALL sanitizers normally,
# only stop some DURING rebuild.
RUN=$(ls -dt "$FL"/runs/merged* 2>/dev/null | head -1 | xargs -n1 basename 2>/dev/null)
PARK_INSTS=(07 09 10)   # asan_ubsan, tsan, msan — the heaviest
unpark(){ for pi in "${PARK_INSTS[@]}"; do rm -f "$FL/runs/$RUN/inst/$pi/.stopped" 2>/dev/null; done; echo "[$(date '+%F %T')] rebuild unpark: restored ${PARK_INSTS[*]} (run=$RUN)" >> "$LOG"; }
trap unpark EXIT
if [ -n "$RUN" ]; then
  for pi in "${PARK_INSTS[@]}"; do
    p=$(cat "$FL/runs/$RUN/inst/$pi/server.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
    printf 'parked during rebuild %s\n' "$(date '+%F %T')" > "$FL/runs/$RUN/inst/$pi/.stopped"
  done
  echo "[$(date '+%F %T')] rebuild park: stopped ${PARK_INSTS[*]} for the build (run=$RUN)" >> "$LOG"
fi

VARIANTS=(release debug asan asan_ubsan ubsan tsan msan)
MAX=1
declare -A rc
run_one(){ "$FL/bin/build_variant.sh" "$1" >>"$LOG" 2>&1; echo "[$(date '+%F %T')] $1 rc=$?" >> "$LOG"; }
i=0
for v in "${VARIANTS[@]}"; do
  run_one "$v" &
  i=$((i+1))
  if (( i % MAX == 0 )); then wait -n 2>/dev/null || wait; fi
done
wait
echo "[$(date '+%F %T')] REBUILD_ALL_DONE" >> "$LOG"
