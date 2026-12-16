#!/bin/bash
# Rebuild #24 (2026-12-11): full 7-variant rebuild of clickhouse-fuzz to CURRENT master,
# then swap the live fleet from complete66-m1209 to a fresh run complete67-m1211.
# Requested by mac tick (inbox 2026-12-11 11:47Z).
#
# Safety model:
#  - Build at -j6 (build_variant.sh) with the 3 heaviest sanitizers of the OLD run parked
#    (.stopped) so build(user.slice)+fleet can't oversubscribe RAM. mem_watchdog respects .stopped.
#  - Fail-fast: if `release` (the fallback for every instance) won't build, keep OLD fleet, abort swap.
#  - Disk guard: inbox rule — if free disk < 60G mid-build, PAUSE THE BUILD (stop building more
#    variants), NOT the fleet. The loop just breaks; already-built variants are kept, fleet untouched.
#  - Orphan reaping (harness gap fixed here): after cycle stop OLD, kill any clickhouse pid whose
#    cwd is under runs/$OLD/ so the swap doesn't leave orphans holding deleted inodes (the recurring
#    disk-crisis cause found 2026-12-10).
#  - Swap at the very end only, stop-old BEFORE start-new (avoid half-swap port clash).
set -u
FL=/home/ubuntu/clickhouse/tmp/fuzz_lab
FUZZ=/home/ubuntu/clickhouse-fuzz
export REPO="$FUZZ" HARNESS_REPO=/home/ubuntu/clickhouse NINJA_JOBS=6
L="$FL/rebuild24_chain.log"; : > "$L"
OLD=complete66-m1209
NEW=complete67-m1211
PARK=(07 09 10)   # asan_ubsan, tsan, msan slots — the heaviest
DISK_MIN=60       # inbox rule: pause build below 60G free
log(){ echo "[$(date -u +%FT%TZ)] $*" >> "$L"; }

unpark(){ for pi in "${PARK[@]}"; do rm -f "$FL/runs/$OLD/inst/$pi/.stopped" 2>/dev/null; done; log "unpark: restored ${PARK[*]} on $OLD"; }

# --- Step 0: update clickhouse-fuzz to current master ---
log "=== git update $FUZZ -> origin/master ==="
cd "$FUZZ" || { log "FATAL: cd $FUZZ"; exit 1; }
git fetch origin master >> "$L" 2>&1; log "git fetch rc=$?"
git reset --hard origin/master >> "$L" 2>&1; log "git reset --hard rc=$? -> $(git rev-parse --short HEAD)"
git submodule sync >> "$L" 2>&1; log "submodule sync rc=$?"
git submodule update --init --recursive >> "$L" 2>&1; log "submodule update rc=$?"
NEWSHA=$(git rev-parse --short HEAD)
log "clickhouse-fuzz now at $NEWSHA"

# --- park the heaviest sanitizers of the OLD run during the build ---
for pi in "${PARK[@]}"; do
  p=$(cat "$FL/runs/$OLD/inst/$pi/server.pid" 2>/dev/null); [ -n "$p" ] && kill "$p" 2>/dev/null
  printf 'parked during rebuild24 %s\n' "$(date -u +%FT%TZ)" > "$FL/runs/$OLD/inst/$pi/.stopped"
done
log "parked ${PARK[*]} on $OLD for the build"
trap unpark EXIT

# --- Step 1a: build release first (fail-fast: it is the fallback for every instance) ---
free=$(df --output=avail -BG / | tail -1 | tr -cd '0-9'); log "disk ${free}G before release"
log "=== build release start ==="
bash "$FL/bin/build_variant.sh" release >> "$L" 2>&1 </dev/null; REL_RC=$?
log "=== build release rc=$REL_RC ==="
if [ "$REL_RC" != 0 ]; then
  log "ABORT SWAP: release build failed (rc=$REL_RC) — keeping $OLD fleet. (EXIT trap unparks.)"
  exit 1
fi

# --- Step 1b: build the remaining variants (continue past a sanitizer failure: missing -> release fallback) ---
for v in debug asan ubsan asan_ubsan tsan msan; do
  free=$(df --output=avail -BG / | tail -1 | tr -cd '0-9'); log "disk ${free}G before $v"
  if [ "${free:-0}" -lt "$DISK_MIN" ]; then log "PAUSE BUILD: disk ${free}G<${DISK_MIN}G — keep fleet, skip remaining variants (missing -> release fallback)"; break; fi
  log "=== build $v start ==="
  bash "$FL/bin/build_variant.sh" "$v" >> "$L" 2>&1 </dev/null
  log "=== build $v rc=$? ==="
done

# --- Step 2: swap runs (stop OLD, reap OLD orphans, then start NEW) ---
cd "$FL"
trap - EXIT   # OLD run is about to be torn down; do not unpark it
log "=== swap: cycle stop $OLD ==="
python3 harness.py cycle stop --run "$OLD" >> "$L" 2>&1; log "cycle stop rc=$?"
# Orphan reaping: kill any clickhouse still cwd'd in the OLD run (harness gap, 2026-12-10).
sleep 3
reaped=0
for pid in $(pgrep -x clickhouse 2>/dev/null); do
  cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null)
  case "$cwd" in
    *"/runs/$OLD/"*) kill "$pid" 2>/dev/null && { reaped=$((reaped+1)); log "reaped OLD-run orphan pid=$pid cwd=$cwd"; } ;;
  esac
done
log "orphan reap: killed $reaped OLD-run server pid(s)"
log "=== swap: cycle init $NEW ==="
python3 harness.py cycle init --name "$NEW" >> "$L" 2>&1; log "cycle init rc=$?"
log "=== swap: cycle start $NEW ==="
python3 harness.py cycle start --run "$NEW" >> "$L" 2>&1; log "cycle start rc=$?"
log "REBUILD24 DONE (master $NEWSHA -> run $NEW)"
