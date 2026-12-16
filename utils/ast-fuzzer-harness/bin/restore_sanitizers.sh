#!/bin/bash
# One-off: rebuild the 3 sanitizer variants freed during the 2026-12-10 disk emergency
# (debug/asan/ubsan were deleted + repointed to release to survive ENOSPC). Clean builds
# (object trees were reclaimed). build_variant.sh auto-repoints bin/<v> -> build_<v> on success,
# so the next cycle restart picks up the sanitizer binary. Reduced -j; stop if disk gets tight.
set -u
FL=/home/ubuntu/clickhouse/tmp/fuzz_lab
export REPO=/home/ubuntu/clickhouse-fuzz HARNESS_REPO=/home/ubuntu/clickhouse NINJA_JOBS=6
L="$FL/restore_sanitizers.log"; : > "$L"
log(){ echo "[$(date -u +%FT%TZ)] $*" >> "$L"; }
for v in asan ubsan debug; do
  free=$(df --output=avail -BG / | tail -1 | tr -cd '0-9')
  log "disk ${free}G before $v"
  if [ "${free:-0}" -lt 60 ]; then log "STOP: disk ${free}G<60G, abort remaining"; break; fi
  log "=== build $v start ==="
  bash "$FL/bin/build_variant.sh" "$v" >> "$L" 2>&1 </dev/null
  log "=== build $v rc=$? ==="
done
log "RESTORE DONE"
