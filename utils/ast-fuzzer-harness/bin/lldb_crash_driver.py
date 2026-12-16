# lldb crash driver (Option A). Imported inside lldb:
#   lldb-22 --batch -p <PID> -o "command script import lldb_crash_driver.py" -o "fuzzlab_monitor <outdir>"
#
# Robust model: configure EVERY signal to pass through to the app without stopping,
# then flip only the genuinely fatal signals to "stop". A single synchronous
# Continue() therefore returns either on process exit (a normal fuzzer recycle ->
# nothing to do) or on a fatal-signal stop (-> capture a full forensic dump and
# kill the process so the harness' death detection fires and snapshots the dump).
#
# This keeps the query-profiler (SIGUSR1/SIGUSR2), system.stack_trace (SIGRTMIN)
# and every lifecycle/timer signal transparent to ClickHouse.
import lldb
import datetime

_FATAL = ["SIGSEGV", "SIGABRT", "SIGBUS", "SIGILL", "SIGFPE", "SIGSYS"]
_DUMP_CMDS = [
    "process status",
    "thread info",
    "thread backtrace all",
    "register read",
    "frame variable",
    "disassemble -c 24 -p",
    "memory read -c 48 -f x -s 8 $sp",
    "image list -o -f",
]


def fuzzlab_monitor(debugger, command, result, internal_dict):
    # Signal disposition is configured by the caller via `-o "process handle ..."`
    # flags (that path reliably applies; the SB/HandleCommand path from inside a
    # script command does not). Here we only wait for the crash and capture it.
    outdir = command.strip()
    debugger.SetAsync(False)
    process = debugger.GetSelectedTarget().GetProcess()
    us = process.GetUnixSignals()
    ci = debugger.GetCommandInterpreter()

    # Use the `continue` command (respects the -o-configured stop disposition;
    # the SB Process.Continue() API did not) under synchronous mode so it blocks
    # until a fatal-signal stop or process exit.
    ci.HandleCommand("continue", lldb.SBCommandReturnObject())

    if process.GetState() != lldb.eStateStopped:
        return  # exited / detached — normal recycle, nothing to capture

    ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    path = "%s/lldb_crash_%s_pid%d.txt" % (outdir, ts, process.GetProcessID())
    ci = debugger.GetCommandInterpreter()
    with open(path, "w") as f:
        f.write("==== LLDB-22 FORENSIC CAPTURE (fatal signal) %s ====\n" % ts)
        # Which thread/signal fired.
        for th in process:
            if th.GetStopReason() == lldb.eStopReasonSignal:
                signo = th.GetStopReasonDataAtIndex(0)
                f.write("fatal signal: %s (%d) on thread #%d tid=%d\n"
                        % (us.GetSignalAsCString(signo) or "?", signo,
                           th.GetIndexID(), th.GetThreadID()))
        for cmd in _DUMP_CMDS:
            res = lldb.SBCommandReturnObject()
            ci.HandleCommand(cmd, res)
            f.write("\n----- (lldb) %s -----\n" % cmd)
            f.write(res.GetOutput() or "")
            if res.GetError():
                f.write(res.GetError())
    print("CRASH_CAPTURED -> %s" % path)
    process.Kill()


def __lldb_init_module(debugger, internal_dict):
    debugger.HandleCommand("command script add -f lldb_crash_driver.fuzzlab_monitor fuzzlab_monitor")
