#!/bin/sh
# Tests for deploy/entry/ssx3-deploy-entry: grammar and
# exit-code passthrough, with a stub deploy command.
#   sh deploy/tests/test_entry.sh
set -u
cd "$(dirname "$0")/../.." || exit 1

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
ENTRY=deploy/entry/ssx3-deploy-entry
SHA=0123456789abcdef0123456789abcdef01234567

cat > "$TMP/deploy-stub.sh" <<'STUBEOF'
#!/bin/sh
echo "stub deploy: $1 at ${EXPECTED_COMMIT:-none}"
# The entry runs the deploy under env -i, so failure is keyed on the
# tag argument, not an inherited control variable.
[ "$1" = v9.9.9 ] && exit 41
# Simulate the busy lock living in deploy.sh: the entry no longer locks.
exit 0
STUBEOF
chmod +x "$TMP/deploy-stub.sh"

# The installed entry has fixed paths. For the test, run a copy with
# only its deploy target swapped to the stub (and lock via deploy.sh).
ENTRY_TEST="$TMP/entry-under-test"
sed -e "s|^ADVERTISE_IP=.*|ADVERTISE_IP=|" \
    -e "s|/opt/ssx3-lobby-deploy/deploy/deploy.sh|$TMP/deploy-stub.sh|" \
    "$ENTRY" > "$ENTRY_TEST"
# $TMP/entry-under-test still calls it with tag only; the stub does not
# care about EXPECTED_COMMIT beyond recording it.
run_entry() {
  if [ "$1" = __UNSET__ ]; then
    env -u SSH_ORIGINAL_COMMAND sh "$ENTRY_TEST"
  else
    SSH_ORIGINAL_COMMAND="$1" sh "$ENTRY_TEST"
  fi
}

pass=0 fail_count=0
check() { # name expected_rc actual_rc
  if [ "$2" -eq "$3" ]; then
    echo "ok: $1"
    pass=$((pass + 1))
  else
    echo "FAIL: $1 (want rc=$2 got rc=$3)" >&2
    fail_count=$((fail_count + 1))
  fi
}

run_entry "deploy v1.2.3 $SHA" >/dev/null 2>&1; check "good grammar deploys" 0 $?
run_entry "deploy v1.2 $SHA" >/dev/null 2>&1; check "two-component tag refused" 64 $?
run_entry "deploy v1234.2.3 $SHA" >/dev/null 2>&1; check "over-long component refused" 64 $?
run_entry "deploy 1.2.3 $SHA" >/dev/null 2>&1; check "missing v refused" 64 $?
run_entry "deploy v1.2.3 $SHA extra" >/dev/null 2>&1; check "extra field refused" 64 $?
run_entry "deploy v1.2.3 ${SHA}0" >/dev/null 2>&1; check "long commit refused" 64 $?
SHORT=$(printf '%s' "$SHA" | cut -c1-39)
run_entry "deploy v1.2.3 $SHORT" >/dev/null 2>&1; check "short commit refused" 64 $?
run_entry "deploy v1.2.3 ABCDEF6789abcdef0123456789abcdef01234567" >/dev/null 2>&1; check "uppercase commit refused" 64 $?
run_entry "deploy v1.2.3 $SHA; rm -rf /" >/dev/null 2>&1; check "shell tail refused" 64 $?
run_entry " deploy v1.2.3 $SHA" >/dev/null 2>&1; check "leading space refused" 64 $?
run_entry "deploy v1.2.3 $SHA " >/dev/null 2>&1; check "trailing space refused" 64 $?
run_entry "deploy	v1.2.3	$SHA" >/dev/null 2>&1; check "tabs refused" 64 $?
run_entry "deploy  v1.2.3 $SHA" >/dev/null 2>&1; check "double space refused" 64 $?
NLCMD=$(printf 'deploy v1.2.3 %s\nx' "$SHA")
SSH_ORIGINAL_COMMAND="$NLCMD" sh "$ENTRY_TEST" >/dev/null 2>&1; check "embedded newline refused" 64 $?
run_entry "shell" >/dev/null 2>&1; check "bare shell word refused" 64 $?
run_entry "__UNSET__" >/dev/null 2>&1; check "no command refused" 64 $?
SSH_ORIGINAL_COMMAND="deploy v9.9.9 $SHA" sh "$ENTRY_TEST" >/dev/null 2>&1; check "deploy exit code passes through" 41 $?

# (Busy/lock serialization lives in deploy.sh and is exercised on
# the orb host; the entry itself only validates and calls it.)

echo "entry tests: $pass passed, $fail_count failed"
[ "$fail_count" -eq 0 ]
