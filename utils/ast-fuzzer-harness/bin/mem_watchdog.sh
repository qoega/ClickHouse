#!/bin/bash
# Session-independent fuzz_lab memory/liveness watchdog.
#
# Why: the rich periodic checks run inside a Claude Code session (CronCreate).
# When tmux/the session dies, those checks stop, nothing bounces the fleet, the
# fleet memory creeps (or a single debug server balloons untracked), and the box
# eventually hits a global OOM and REBOOTS (seen 2026-06-29, twice). This plain
# crontab watchdog runs regardless of any Claude session and keeps the fleet
# alive + memory headroom high, turning a reboot into at worst a bounce.
#
# It does NOT triage crashes (that still needs the Claude session) — it only
# keeps the fleet UP and bounces it before memory pressure causes an OOM.
#
# Safety:
#  - Respects the daily-rebuild guard: if a rebuild is running (or status's last
#    line is "building ..." with no later ALL_DONE) the fleet is intentionally
#    stopped for the build, so do NOTHING (a restart here would OOM the box).
#  - flock -n so runs never overlap (a bounce takes ~1 min; cron fires every 5).
#  - Never uses `pkill -f` (it would match its own command line); the harness
#    cycle stop/start works off pid files.
set -u

LAB=/home/ubuntu/clickhouse/tmp/fuzz_lab
BUILD=/home/ubuntu/clickhouse/build
STATUS=/home/ubuntu/clickhouse/tmp/buildlogs/rebuild_daily.status
LOG=$LAB/state/mem_watchdog.log
LOCK=$LAB/state/mem_watchdog.lock
MEM_FLOOR_GB=33          # bounce when MemAvailable drops below this

exec 9>"$LOCK" || exit 0
flock -n 9 || exit 0     # another watchdog run is in progress

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >>"$LOG"; }

# --- rebuild guard -----------------------------------------------------------
if pgrep -f 'rebuild_'$'daily.sh' >/dev/null 2>&1; then
    log "rebuild in progress (proc) — skipping"
    exit 0
fi
if [ -f "$STATUS" ] && ! grep -q ALL_DONE "$STATUS" 2>/dev/null \
   && tail -1 "$STATUS" 2>/dev/null | grep -q building; then
    log "rebuild in progress (status) — skipping"
    exit 0
fi

# --- benchmark pause guard ---------------------------------------------------
# A coordinated benchmark window (another agent needs a quiet box) stops the
# fleet and drops this flag; while it is FRESH the watchdog must not respawn the
# fleet. SAFETY: the flag auto-expires after PAUSE_MAX_SECS so a session that
# forgets to resume cannot leave the fleet down indefinitely (see the swap-gap
# outage lesson) — once stale, the watchdog ignores it and recovers the fleet.
PAUSE_FLAG="$LAB/state/benchmark_pause.flag"
PAUSE_MAX_SECS=10800   # 3h
if [ -f "$PAUSE_FLAG" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$PAUSE_FLAG" 2>/dev/null || echo 0) ))
    if [ "$age" -lt "$PAUSE_MAX_SECS" ]; then
        log "benchmark pause active (${age}s < ${PAUSE_MAX_SECS}s) — skipping"
        exit 0
    fi
    log "benchmark pause flag STALE (${age}s) — ignoring and resuming normal watchdog"
fi

# --- live run ----------------------------------------------------------------
# The live run is the most-recently-modified run dir that has instance server.pid
# files. Do NOT hard-code a name prefix: the naming has changed over time
# (`merged*` -> `complete*`), and a stale prefix silently disabled this watchdog
# (2026-09-14: logged "no run dir found — skipping" every tick while `complete54*`
# was live and under memory pressure with no bounce). Match any run dir with an
# inst/*/server.pid, newest first — cycle init/start touch the active run dir, so
# it sorts ahead of the stopped older runs.
RUN=""
for d in $(ls -dt "$LAB"/runs/*/ 2>/dev/null); do
    if ls "$d"inst/*/server.pid >/dev/null 2>&1; then RUN=$(basename "$d"); break; fi
done
[ -z "$RUN" ] && { log "no run dir found — skipping"; exit 0; }

# Enumerate the LIVE fleet server main pids from each instance's server.pid file.
# NOTE: do NOT use `pgrep -x clickhouse` — each server's comm is its build-variant
# name (asan/tsan/msan/release/debug/ubsan/asan_ubsan) or a thread name, NOT the
# literal "clickhouse", so pgrep undercounts wildly and fluctuates tick-to-tick
# (seen 2026-07-09: pgrep=10 while the fleet was a healthy 16). The server.pid
# files are the harness's own source of truth and are rewritten on every start.
fleet_pids() {
    local f pid
    for f in "$LAB"/runs/"$RUN"/inst/*/server.pid; do
        [ -f "$f" ] || continue
        pid=$(cat "$f" 2>/dev/null)
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid"
    done
}
PROCS=$(fleet_pids | wc -l); PROCS=${PROCS:-0}
MEM=$(awk '/MemAvailable/{printf "%d", $2/1024/1024}' /proc/meminfo)

# --- reap root-owned fuzz orphans --------------------------------------------
# EVERY legitimate fleet process runs as ubuntu (the harness, fuzzer_loop.sh and
# all servers are launched by ubuntu). So ANY uid=0 process referencing the
# fuzz_lab tree is an orphan from a mistaken root launch (e.g. the broken
# `sudo bash -c 'exec python3 harness.py cycle start'` trick — see
# project_fuzz_lab_git_push / mem_watchdog notes). Such root orphans are
# INVISIBLE to `cycle stop` and every bounce (ubuntu cannot signal uid=0), so they
# survive run swaps as unkillable, uncapped memory leaks. Confirmed 2026-07-14: a
# root `fuzzer_loop.sh` (ppid=1) kept respawning root `merged12` servers that grew
# to 75G+ anon, filled the cgroup to the 90G cap, and triggered a 56-kill OOM storm
# that hung `cycle status`. The ubuntu harness could not touch them. Reap them here
# with sudo BEFORE anything else. Match uid==0 AND cmdline referencing the fuzz_lab
# tree (servers OR fuzzer_loop.sh) — nothing legitimate is ever root.
if sudo -n true 2>/dev/null; then
    reaped=0
    for pid in $(ls -1 /proc 2>/dev/null | grep -E '^[0-9]+$'); do
        [ "$(awk '/^Uid:/{print $2; exit}' /proc/$pid/status 2>/dev/null)" = "0" ] || continue
        cl=$(tr '\0' ' ' </proc/$pid/cmdline 2>/dev/null)
        case "$cl" in
            *clickhouse/tmp/fuzz_lab/*server*|*clickhouse/tmp/fuzz_lab/bin/fuzzer_loop.sh*)
                sudo -n kill -9 "$pid" 2>/dev/null && reaped=$((reaped+1)) ;;
        esac
    done
    [ "$reaped" -gt 0 ] && log "reaped $reaped root-owned fuzz orphan(s) (uid=0, unkillable by ubuntu harness)"
fi

# --- cgroup self-heal --------------------------------------------------------
# The MemoryMax=90G cap lives on system.slice/cron.service (where this watchdog
# runs, so servers IT starts inherit the cap). But a server started outside that
# cgroup (a manual `cycle start`, or a respawn race) is UNCAPPED and can balloon
# to ~100G untracked and OOM-reboot the box (seen 2026-07-07). Any start/respawn
# launched from a Claude *session* (cycle start/status) lands the servers in that
# session's scope (user-1000.slice/session-N.scope), UNCAPPED — confirmed
# 2026-07-09: 7 sanitizer servers holding ~80G were all in a session scope, not
# cron.service. Move any escaped fleet server back into the capped cgroup every
# tick. Enumerate by server.pid (see fleet_pids) — the old `pgrep -x clickhouse`
# matched almost none of the real servers (their comm is the build-variant name).
# Also move fuzzer_loop.sh driver pids (from inst/*/fuzzer.pid): a loop started by a
# Claude-session `cycle start` lands in that session's scope under user-1000.slice
# (MemoryMax=40G, SHARED with the foreign benchmark), so when the slice tops its cap
# the kernel OOM-kills the fuzzer loops there — the recurring 2026-12-12..14 loop
# deaths (user_slice seen at 55-56G/40). Moving the loops into cron.service caps them
# away from the user-slice/foreign-benchmark pressure so they stop being collateral.
fleet_loop_pids() {
    local f pid
    for f in "$LAB"/runs/"$RUN"/inst/*/fuzzer.pid; do
        [ -f "$f" ] || continue
        pid=$(cat "$f" 2>/dev/null)
        [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && echo "$pid"
    done
}
CRON_CG=/sys/fs/cgroup/system.slice/cron.service/cgroup.procs
if [ -w "$CRON_CG" ] || sudo -n true 2>/dev/null; then
    escaped=0
    for pid in $(fleet_pids) $(fleet_loop_pids); do
        if [ "$(grep -o '0::.*' /proc/$pid/cgroup 2>/dev/null)" != "0::/system.slice/cron.service" ]; then
            echo "$pid" | sudo -n tee "$CRON_CG" >/dev/null 2>&1 && escaped=$((escaped+1))
        fi
    done
    [ "$escaped" -gt 0 ] && log "cgroup self-heal: moved $escaped uncapped server/loop(s) into cron.service"
fi

# --- down -> start -----------------------------------------------------------
if [ "$PROCS" -eq 0 ]; then
    log "fleet DOWN (0 procs) run=$RUN mem=${MEM}G — starting"
    timeout 280 python3 "$LAB/harness.py" cycle start --run "$RUN" >>"$LOG" 2>&1
    p=$(fleet_pids | wc -l); log "start done (procs now ${p:-0})"
    exit 0
fi

# --- cgroup pressure -> bounce (CHECK BEFORE degraded) -----------------------
# The fleet shares ONE cron.service cgroup capped at MemoryMax=90G. Over a long run
# the sanitizer servers creep until the cgroup fills and servers reject queries with
# MEMORY_LIMIT_EXCEEDED even though GLOBAL MemAvailable is fine, so the mem-creep
# branch never fires. This check MUST run before the DEGRADED branch below: a busy
# fuzz fleet almost always has a server momentarily down (respawning), so DEGRADED
# would `exit 0` first and this bounce would never be reached (seen 2026-07-13:
# cgroup 85-89G while DEGRADED kept firing). A bounce here relieves both. Held
# .stopped instances are preserved by cycle stop/start.
#
# Key on ANON, not total memory.current. Confirmed 2026-07-14: at memory.current=82G
# the cgroup was ~half reclaimable page CACHE (anon 39.6G + file 39.7G) and the fleet
# was serving fine (fuzzers passing, no rejections). ClickHouse's server memory
# tracker counts anon malloc, not kernel page cache, and the kernel reclaims cache
# before OOM — so page cache drives neither MEMORY_LIMIT_EXCEEDED nor the 90G-cap
# OOM. Bouncing on total memory.current>=82G therefore fired every ~5-15 min on
# reclaimable cache, costing fuzzing throughput for no safety gain. Trigger instead
# on anon>=72G (the real ~0.8*90 soft-budget pressure point where rejections start),
# with a total>=88G belt-and-braces guard just below the hard cap in case cache ever
# can't be reclaimed fast enough within the 5-min tick.
CGCUR=$(awk '{printf "%d", $1/1024/1024/1024}' /sys/fs/cgroup/system.slice/cron.service/memory.current 2>/dev/null)
CGCUR=${CGCUR:-0}
CGANON=$(awk '/^anon /{printf "%d", $2/1024/1024/1024}' /sys/fs/cgroup/system.slice/cron.service/memory.stat 2>/dev/null)
CGANON=${CGANON:-0}
if [ "$CGANON" -ge 80 ] || [ "$CGCUR" -ge 94 ]; then
    log "cgroup pressure anon=${CGANON}G total=${CGCUR}G (anon>=80 or total>=94(cache-guard), cap 95) run=$RUN procs=$PROCS — BOUNCING"
    timeout 200 python3 "$LAB/harness.py" cycle stop  --run "$RUN" >>"$LOG" 2>&1
    timeout 280 python3 "$LAB/harness.py" cycle start --run "$RUN" >>"$LOG" 2>&1
    p=$(fleet_pids | wc -l); log "cgroup-bounce done (anon now $(awk '/^anon /{printf "%d",$2/1024/1024/1024}' /sys/fs/cgroup/system.slice/cron.service/memory.stat 2>/dev/null)G total $(awk '{printf "%d",$1/1024/1024/1024}' /sys/fs/cgroup/system.slice/cron.service/memory.current 2>/dev/null)G, procs ${p:-0})"
    exit 0
fi

# --- dead fuzzer loops -> cycle start (revives loops, not just servers) -------
# A transient mem dip can kill fuzzer_loop.sh processes (the per-instance fuzzing
# driver that OWNS its server's lifecycle) WITHOUT a crash snapshot or a .stopped
# marker. The DEGRADED branch below runs `cycle status`, which respawns servers
# but NOT dead fuzzer loops, so those instances stay down (the server never comes
# back because its loop is gone) and need a manual `cycle start`. `cycle start`
# restarts the loops. Recurring 2026-12-12..14 on the full 7-variant fleet brushing
# the ~33-37G mem floor (watchdog bounces servers, not loops). Run BEFORE DEGRADED
# so the stronger remedy wins. If mem is below the floor the mem-creep bounce below
# (cycle stop+start) already revives loops, so gate on mem OK here.
DEAD_LOOPS=0
for lf in "$LAB"/runs/"$RUN"/inst/*/fuzzer.pid; do
    [ -f "$lf" ] || continue
    [ -f "$(dirname "$lf")/.stopped" ] && continue   # intentionally held -> not a dead-loop case
    fp=$(cat "$lf" 2>/dev/null)
    if [ -z "$fp" ] || ! kill -0 "$fp" 2>/dev/null; then DEAD_LOOPS=$((DEAD_LOOPS+1)); fi
done
if [ "$DEAD_LOOPS" -gt 0 ] && [ "$MEM" -ge "$MEM_FLOOR_GB" ]; then
    log "fleet has $DEAD_LOOPS dead fuzzer loop(s) (un-.stopped) run=$RUN mem=${MEM}G — cycle start (revive loops)"
    timeout 280 python3 "$LAB/harness.py" cycle start --run "$RUN" >>"$LOG" 2>&1
    p=$(fleet_pids | wc -l); log "loop-revive done (procs now ${p:-0})"
    exit 0
fi

# --- degraded (some servers died) -> cycle status respawns them --------------
# Don't wait for a full outage: if fewer servers are up than SHOULD be, run
# `cycle status` which respawns benign-down instances (OOM victims) and snapshots
# real crashes. Account for legitimately-held `.stopped` instances (assertion
# crashes awaiting triage) so we don't re-fire every tick once the fleet is at its
# achievable max. OOM SIGKILLs leave no crash signature, so they are never
# .stopped — they land here and get respawned, exactly as intended.
HELD=$(ls "$LAB"/runs/"$RUN"/inst/*/.stopped 2>/dev/null | wc -l)
EXPECTED=$((11 - HELD))
if [ "$PROCS" -lt "$EXPECTED" ] && [ "$MEM" -ge "$MEM_FLOOR_GB" ]; then
    log "fleet DEGRADED ($PROCS/$EXPECTED up, $HELD held) run=$RUN mem=${MEM}G — cycle status (respawn)"
    timeout 280 python3 "$LAB/harness.py" cycle status --run "$RUN" >>"$LOG" 2>&1
    p=$(fleet_pids | wc -l); log "respawn done (procs now ${p:-0})"
    exit 0
fi

# --- memory creep -> bounce --------------------------------------------------
if [ "$MEM" -lt "$MEM_FLOOR_GB" ]; then
    log "mem-avail ${MEM}G < ${MEM_FLOOR_GB}G run=$RUN procs=$PROCS — BOUNCING"
    timeout 200 python3 "$LAB/harness.py" cycle stop  --run "$RUN" >>"$LOG" 2>&1
    timeout 280 python3 "$LAB/harness.py" cycle start --run "$RUN" >>"$LOG" 2>&1
    p=$(fleet_pids | wc -l); log "bounce done (mem now $(awk '/MemAvailable/{printf "%d",$2/1024/1024}' /proc/meminfo)G, procs ${p:-0})"
    exit 0
fi

# cgroup OOM visibility: the fleet runs under system.slice/cron.service, capped at
# MemoryMax=90G. When a server balloons, the kernel OOM-kills it WITHIN this cgroup
# (box survives) and the down->respawn / DEGRADED branches above bring it back
# (an OOM SIGKILL leaves no crash signature, so the harness never .stops it — only
# real assertions get held). Surface the running kill count so OOM churn is visible.
OOMK=$(awk '/oom_kill /{print $2}' /sys/fs/cgroup/system.slice/cron.service/memory.events 2>/dev/null)
# user-1000.slice is now capped (MemoryMax=40G) so escapees (fleet servers that land in a
# session scope instead of cron.service) OOM-kill WITHIN the user slice instead of driving a
# GLOBAL OOM that wedges sshd/journald (the 2026-08-11 reboot). Surface its usage + kill count
# so an escapee balloon is visible here, not only in the kernel log.
USCUR=$(awk '{printf "%d", $1/1024/1024/1024}' /sys/fs/cgroup/user.slice/user-1000.slice/memory.current 2>/dev/null)
USOOM=$(awk '/oom_kill /{print $2}' /sys/fs/cgroup/user.slice/user-1000.slice/memory.events 2>/dev/null)
log "ok run=$RUN procs=$PROCS mem=${MEM}G cgroup_oom_kills=${OOMK:-?} user_slice=${USCUR:-?}G/40 user_oom_kills=${USOOM:-0}"
exit 0
