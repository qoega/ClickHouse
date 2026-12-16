#!/bin/bash
# lldb_crash_monitor.sh <server_pid> <outdir> [lldb_bin]
#
# Attaches lldb to a running ClickHouse server (Option A, sidecar model) and runs
# the Python driver (lldb_crash_driver.py), which:
#   - passes the query-profiler / stack-trace / lifecycle signals through untouched
#     (SIGUSR1 real profiler, SIGUSR2 CPU profiler, SIGRTMIN system.stack_trace),
#   - stops only on genuinely fatal signals,
#   - on the first fatal stop writes a full forensic dump next to the server logs
#     (so the harness snapshot captures it) and kills the server so the harness'
#     existing death detection fires.
#
# On a normal recycle/exit nothing is written and the monitor just returns.
set -u

PID="${1:?usage: lldb_crash_monitor.sh <server_pid> <outdir> [lldb_bin]}"
OUTDIR="${2:?outdir required}"
LLDB="${3:-/usr/bin/lldb-22}"
HERE="$(cd "$(dirname "$0")" && pwd)"
DRIVER="$HERE/lldb_crash_driver.py"

mkdir -p "$OUTDIR"

# Lazy symbols: an idle attached lldb must NOT preload the (multi-GB) ClickHouse
# DWARF, or 16 attached debuggers OOM the box. Symbols are loaded on demand only
# when we actually symbolize at crash time. Also disable the GDB-JIT loader
# (ClickHouse registers JIT symbols) to keep the idle footprint minimal.
exec "$LLDB" --batch \
    -O "settings set target.preload-symbols false" \
    -O "settings set symbols.load-on-demand true" \
    -O "settings set plugin.jit-loader.gdb.enable off" \
    -o "process handle -p true -s false -n false SIGUSR1 SIGUSR2 SIGRTMIN SIGPROF SIGVTALRM SIGALRM SIGTERM SIGINT SIGQUIT SIGHUP SIGTSTP SIGCONT SIGCHLD SIGPIPE SIGWINCH SIGURG" \
    -o "process handle -p true -s true  -n false SIGSEGV SIGABRT SIGBUS SIGILL SIGFPE SIGSYS" \
    -o "command script import ${DRIVER}" \
    -o "fuzzlab_monitor ${OUTDIR}" \
    -p "$PID"
