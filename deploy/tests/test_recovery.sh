#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Unit tests for deploy.sh's recovery state machine. The real
# restore_and_verify and check_recovery_markers are extracted from
# deploy.sh; disk, process and systemctl are mocked, so nothing on
# the host is touched.
# The extracted functions are eval'd, so shellcheck cannot see them
# use the variables and mocks below.
# shellcheck disable=SC2034,SC2329
set -u
here=$(cd "$(dirname "$0")" && pwd)
src="$here/../deploy.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

extract() {
  awk -v name="$1" '$0 ~ "^" name "\\(\\) \\{" {p=1} p {print} p && /^\}/ {exit}' "$src"
}
for fn in restore_and_verify check_recovery_markers; do
  body=$(extract "$fn")
  if [ -z "$body" ]; then
    echo "FAIL: cannot extract $fn from deploy.sh"
    exit 1
  fi
  eval "$body"
done

STAGING_DIR="$work/staging"
SNAP_DIR="$STAGING_DIR/snapshot"
PENDING_MARKER="$STAGING_DIR/pending-recovery"
RELOAD_MARKER="$STAGING_DIR/reload-required"
SYSTEMD_MODE=systemd
SERVICE=ssx3-lobby.service
CALLS="$work/calls"
mkdir -p "$SNAP_DIR"
printf 'snapshot-binary' > "$SNAP_DIR/binary"

# Mock state: disk matches the snapshot (0/1), the snapshot binary is
# running healthily (0/1), daemon-reload failures still to inject.
DISK_MATCH=0
RUNNING_OK=1
RELOAD_FAILS=0
step() { printf '%s\n' "$*"; }
sleep() { :; }
verify_files_match_snapshot() { [ "$DISK_MATCH" -eq 1 ]; }
restore_files_only() { DISK_MATCH=1; }
verify_running() { [ "$RUNNING_OK" -eq 1 ]; }
systemctl() {
  echo "systemctl $*" >> "$CALLS"
  if [ "$1" = daemon-reload ] && [ "$RELOAD_FAILS" -gt 0 ]; then
    RELOAD_FAILS=$((RELOAD_FAILS - 1))
    return 1
  fi
  return 0
}

pass=0
fail=0
check() {
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $1: got '$2' want '$3'"
  fi
}
calls() { if [ -f "$CALLS" ]; then tr '\n' ';' < "$CALLS"; fi; }
reset_calls() { : > "$CALLS"; }
marker() { if [ -e "$RELOAD_MARKER" ]; then echo set; else echo clear; fi; }

# 1. Disk differs, restore rewrites it, daemon-reload fails once.
reset_calls; DISK_MATCH=0; RELOAD_FAILS=1; touch "$PENDING_MARKER"
restore_and_verify > /dev/null 2>&1; rc=$?
check "reload fails: restore fails" "$rc" 1
check "reload fails: flag set" "$(marker)" set
check "reload fails: no restart after failed reload" "$(calls)" "systemctl daemon-reload;"
check "reload fails: disk now matches" "$DISK_MATCH" 1

# 2. Ordinary deploy refuses while the flag is set, even though disk
# matches and the process looks healthy (stale-marker path would
# otherwise clear the pending marker without a reload).
reset_calls
check_recovery_markers > /dev/null 2>&1; rc=$?
check "flag set: ordinary refuses" "$rc" 1
check "flag set: ordinary leaves pending marker" "$([ -f "$PENDING_MARKER" ] && echo kept)" kept
check "flag set: ordinary touches no systemd" "$(calls)" ""

# 3. Explicit recovery retry: disk already matches and the process
# looks healthy, but the flag forces reload + restart.
reset_calls
out=$(restore_and_verify 2>/dev/null); rc=$?
check "retry: succeeds" "$rc" 0
check "retry: reloads and restarts" "$(calls)" "systemctl daemon-reload;systemctl restart ssx3-lobby.service;"
check "retry: flag cleared" "$(marker)" clear
check "retry: prints restored hash" "$out" "$(printf 'snapshot-binary' | sha256sum | awk '{print $1}')"

# 4. Restart fails after a good reload: the flag stays.
reset_calls; DISK_MATCH=0
systemctl() {
  echo "systemctl $*" >> "$CALLS"
  [ "$1" != restart ]
}
restore_and_verify > /dev/null 2>&1; rc=$?
check "restart fails: restore fails" "$rc" 1
check "restart fails: flag set" "$(marker)" set

# 5. Verification fails after reload + restart: the flag stays.
systemctl() { echo "systemctl $*" >> "$CALLS"; return 0; }
reset_calls; RUNNING_OK=0
restore_and_verify > /dev/null 2>&1; rc=$?
check "verify fails: restore fails" "$rc" 1
check "verify fails: flag set" "$(marker)" set
RUNNING_OK=1
restore_and_verify > /dev/null 2>&1
check "verify fails then retry: flag cleared" "$(marker)" clear

# 6. No flag, disk matches, healthy: no reload, no restart (the
# genuinely-stale case is unchanged).
reset_calls; DISK_MATCH=1
restore_and_verify > /dev/null 2>&1; rc=$?
check "clean: succeeds" "$rc" 0
check "clean: no systemd calls" "$(calls)" ""

# 7. Ordinary invocation with no flag and a stale pending marker
# clears the marker without a restart.
reset_calls; touch "$PENDING_MARKER"
check_recovery_markers > /dev/null 2>&1; rc=$?
check "stale pending: proceeds" "$rc" 0
check "stale pending: marker cleared" "$([ -f "$PENDING_MARKER" ] && echo kept || echo gone)" gone
check "stale pending: no systemd calls" "$(calls)" ""

# 8. Flag alone (pending marker already gone) still refuses.
touch "$RELOAD_MARKER"
check_recovery_markers > /dev/null 2>&1; rc=$?
check "flag without pending: ordinary refuses" "$rc" 1
rm -f "$RELOAD_MARKER"

echo "recovery tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
