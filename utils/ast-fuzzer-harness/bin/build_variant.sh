#!/bin/bash
# Build a ClickHouse variant for the fuzz_lab fleet.
# Usage: build_variant.sh <variant>
# Where variant ∈ {release, debug, asan, asan_ubsan, ubsan, tsan, msan}.
#
# Behaviour:
#   - Configures /home/ubuntu/clickhouse/build_<variant> if CMakeCache.txt is missing.
#     `release` keeps using the project's default `build/`.
#   - Always re-runs ninja (incremental).
#   - On success, creates the symlink tmp/fuzz_lab/bin/<variant> -> build_<variant>/programs/clickhouse.
#   - Writes the full ninja log to <build dir>/build.log so subagents can summarise.

set -u

VARIANT="${1:?usage: build_variant.sh <variant>}"
# REPO = source + build-dir root (override to build from a worktree, e.g. an oracle-suite
# worktree while the main tree is checked out to another branch). HARNESS_REPO = where the
# fleet harness (tmp/fuzz_lab) lives, so the bin/<variant> symlink lands where cycle init looks.
# Both default to the main checkout, so the normal single-tree path is unchanged.
REPO="${REPO:-/home/ubuntu/clickhouse}"
LINK="${HARNESS_REPO:-/home/ubuntu/clickhouse}/tmp/fuzz_lab/bin/${VARIANT}"

case "$VARIANT" in
    release)
        BUILD_DIR="$REPO/build"
        CMAKE_FLAGS=(-DCMAKE_BUILD_TYPE=RelWithDebInfo)
        ;;
    debug)      BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DCMAKE_BUILD_TYPE=Debug) ;;
    asan)       BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DSANITIZE=address) ;;
    asan_ubsan) BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DSANITIZE=address,undefined) ;;
    ubsan)      BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DSANITIZE=undefined) ;;
    tsan)       BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DSANITIZE=thread) ;;
    msan)       BUILD_DIR="$REPO/build_${VARIANT}"; CMAKE_FLAGS=(-DSANITIZE=memory) ;;
    *) echo "unknown variant: $VARIANT" >&2; exit 2 ;;
esac

BIN="$BUILD_DIR/programs/clickhouse"
LOG="$BUILD_DIR/build.log"

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

# Compiler: default to clang-22 (master requires >=22 since 2026-12-08); override via CC/CXX.
CC_BIN="${CC:-/usr/bin/clang-22}"
CXX_BIN="${CXX:-/usr/bin/clang++-22}"
# CMake cannot change the compiler on an existing cache; if the cached C++ compiler
# differs from the one we want (e.g. a stale clang-21 cache), wipe the cache + CMakeFiles
# to force a clean reconfigure. programs/clickhouse (the live binary) is left intact until relink.
if [ -f CMakeCache.txt ] && ! grep -q "CMAKE_CXX_COMPILER:.*=${CXX_BIN}\$" CMakeCache.txt; then
    echo "[$(date +%H:%M:%S)] compiler changed -> wiping stale cache for $VARIANT (clean reconfigure)" | tee -a "$LOG"
    rm -rf CMakeCache.txt CMakeFiles
fi
# If the cache exists but CMakeFiles was removed (e.g. a disk reclaim stripped the object
# tree), ninja fails on the missing CMakeFiles/rules.ninja include. Force a clean
# reconfigure in that case too. programs/clickhouse is left intact until relink.
if [ -f CMakeCache.txt ] && [ ! -d CMakeFiles ]; then
    echo "[$(date +%H:%M:%S)] CMakeFiles missing -> wiping stale cache for $VARIANT (clean reconfigure)" | tee -a "$LOG"
    rm -f CMakeCache.txt build.ninja
fi
if [ ! -f CMakeCache.txt ]; then
    echo "[$(date +%H:%M:%S)] configuring $VARIANT with $CXX_BIN" | tee -a "$LOG"
    cmake \
        -DCMAKE_C_COMPILER="$CC_BIN" \
        -DCMAKE_CXX_COMPILER="$CXX_BIN" \
        -DENABLE_TESTS=OFF \
        "${CMAKE_FLAGS[@]}" \
        "$REPO" >> "$LOG" 2>&1
    rc=$?
    if [ "$rc" != 0 ]; then
        echo "[$(date +%H:%M:%S)] cmake failed (rc=$rc) — see $LOG" >&2
        exit "$rc"
    fi
fi

echo "[$(date +%H:%M:%S)] building $VARIANT clickhouse (log: $LOG)" | tee -a "$LOG"
# Bound parallelism: the fleet (cron.service, cap 78G) runs concurrently with this build
# (user.slice, cap 40G). ninja's default all-core (~30 clang) can fill user.slice while the
# fleet fills cron.service → 118G committed on a 123G box → global "OOM, no killable processes"
# panic/reboot (seen 2026-08-17). -j12 keeps build peak ~18G so fleet+build stay well under RAM.
ninja -j "${NINJA_JOBS:-12}" clickhouse >> "$LOG" 2>&1
rc=$?
if [ "$rc" != 0 ]; then
    echo "[$(date +%H:%M:%S)] ninja failed (rc=$rc) — see $LOG" >&2
    exit "$rc"
fi

if [ ! -x "$BIN" ]; then
    echo "[$(date +%H:%M:%S)] ninja exited 0 but $BIN is missing/not-executable" >&2
    exit 1
fi

ln -sfn "$BIN" "$LINK"
echo "[$(date +%H:%M:%S)] done: $LINK -> $BIN"
