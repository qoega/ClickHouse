#!/bin/bash
# lldb_supervisor.sh <inst_dir> [lldb_bin]
#
# One per fuzz-lab instance. Watches <inst_dir>/server.pid and (re)attaches
# lldb_crash_monitor.sh to each new server pid, so an lldb debugger is attached
# across every server recycle. The monitor returns when the server dies (crash
# or recycle); the supervisor then waits for the next server pid and re-attaches.
#
# Runs as the same uid as the server (requires kernel.yama.ptrace_scope=0, set in
# /etc/sysctl.d/10-ptrace-fuzzlab.conf). Cheap: a 3s poll plus one attached lldb.
set -u

INST_DIR="${1:?usage: lldb_supervisor.sh <inst_dir> [lldb_bin]}"
LLDB="${2:-/usr/bin/lldb-22}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MON="$HERE/lldb_crash_monitor.sh"
PIDFILE="$INST_DIR/server.pid"
LOGDIR="$INST_DIR/logs"
mkdir -p "$LOGDIR"

echo "$(date -u +%FT%TZ) lldb_supervisor start inst_dir=$INST_DIR lldb=$LLDB" >> "$LOGDIR/lldb_supervisor.log"

child=""
cleanup() { [ -n "$child" ] && kill "$child" 2>/dev/null; exit 0; }
trap cleanup TERM INT EXIT

while true; do
    pid="$(cat "$PIDFILE" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
        # Attach whenever a server is alive and we are not already attached (the
        # monitor blocks for the whole life of the attachment, so reaching here
        # means nothing is attached). Re-attaches after a recycle (new pid) or if
        # a previous lldb died while the server kept running. Background + wait so
        # a TERM to the supervisor tears the attached lldb down cleanly (the
        # monitor execs into lldb, so $child is the lldb pid).
        "$MON" "$pid" "$LOGDIR" "$LLDB" >> "$LOGDIR/lldb_supervisor.log" 2>&1 &
        child=$!
        wait "$child"
        child=""
    fi
    sleep 3
done
