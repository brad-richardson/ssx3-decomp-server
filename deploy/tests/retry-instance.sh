#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Runs scripts/retry-instance.sh against a stand-in for `tofu`, in a copy under
# target/. No cloud.
# usage: retry-instance.sh
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(dirname "$here")/target/retry-instance-test
export FAKE=$tmp/fake PATH=$tmp/bin:$PATH
mkdir -p "$tmp/bin" "$tmp/deploy/oci" "$FAKE"
cp -R "$here/scripts" "$tmp/deploy/"

# $FAKE/state lists what exists, $FAKE/plan is what `plan` writes, and each
# line of $FAKE/results is how one `apply` ends.
cat >"$tmp/bin/tofu" <<'TOFU'
#!/usr/bin/env bash
set -euo pipefail
case $1 in
  state) cat "$FAKE/state" ;;
  plan)
    for arg; do case $arg in
      availability_domain=*) domain=${arg#*=} ;;
      -out=*) out=${arg#-out=} ;;
    esac done
    sed "s/DOMAIN/$domain/g" "$FAKE/plan" >"$out"
    ;;
  show) cat "$3" ;;
  apply)
    [ -f "${!#}" ] # a saved plan
    echo apply >>"$FAKE/applies"
    result=$(head -n 1 "$FAKE/results")
    sed -i.bak 1d "$FAKE/results"
    case $result in
      made) ;;
      full) echo "Error: 500-InternalError, Out of host capacity." && exit 1 ;;
      full-but-made) echo oci_core_instance.lobby >>"$FAKE/state" && echo "Out of host capacity." && exit 1 ;;
      lost) echo "Error: connection reset" && exit 1 ;;
    esac
    ;;
  output) echo "lobby_address = 192.0.2.10" ;;
esac
TOFU
chmod +x "$tmp/bin/tofu"

change() { # <address> <actions>
  echo "{\"address\": \"$1\", \"change\": {\"actions\": [$2], \"after\": {\"availability_domain\": \"DOMAIN\"}}}"
}
plan() { # <change>...
  local IFS=,
  echo "{\"resource_changes\": [$*]}" >"$FAKE/plan"
}
subnet=$(change oci_core_subnet.lobby '"no-op"')
create=$(change oci_core_instance.lobby '"create"')

reset() {
  echo 'availability_domain = "X:R-AD-1"' >"$tmp/deploy/oci/terraform.tfvars"
  rm -f "$tmp/deploy/oci/retry.tfplan" "$FAKE/applies"
  echo oci_core_subnet.lobby >"$FAKE/state"
  echo made >"$FAKE/results"
  plan "$subnet" "$create"
}
failed=0
expect() { # <name> <exit status> <applies> <text in the output>
  local status=0 out applies=0
  out=$("$tmp/deploy/scripts/retry-instance.sh" 1 0 2>&1) || status=$?
  [ ! -f "$FAKE/applies" ] || applies=$(grep -c . "$FAKE/applies")
  if [ "$status" = "$2" ] && [ "$applies" = "$3" ] && grep -qF -- "$4" <<<"$out"; then
    echo "ok: $1"
  else
    echo "FAIL: $1: exit $status, $applies applies"
    echo "$out"
    failed=1
  fi
}

reset
printf 'full\nmade\n' >"$FAKE/results"
expect "no room, then created" 0 2 "created in X:R-AD-2"
grep -q 'X:R-AD-2' "$tmp/deploy/oci/terraform.tfvars" || { echo "FAIL: tfvars not updated" && failed=1; }

reset
echo oci_core_instance.lobby >>"$FAKE/state"
expect "an instance in the state" 1 0 "already has an instance"

reset
rm "$FAKE/state"
expect "no readable state" 1 0 "can't read the OpenTofu state"

for actions in '"delete", "create"' '"create", "delete"' '"update"' '"delete"' '"no-op"'; do
  reset
  plan "$subnet" "$(change oci_core_instance.lobby "$actions")"
  expect "a plan to $actions the instance" 1 0 "Nothing was changed"
done

for actions in '"create"' '"update"' '"delete"'; do
  reset
  plan "$(change oci_core_subnet.lobby "$actions")" "$create"
  expect "a plan that also has to $actions the subnet" 1 0 "Nothing was changed"
done

reset
plan "$subnet" "${create/DOMAIN/elsewhere}"
expect "a plan for another availability domain" 1 0 "Nothing was changed"

reset
echo 'not json' >"$FAKE/plan"
expect "an unreadable plan" 1 0 "Nothing was changed"

reset
printf 'full-but-made\nmade\n' >"$FAKE/results"
expect "a failed try that left an instance" 1 1 "already has an instance"
expect "the run after it" 1 1 "already has an instance"

reset
printf 'lost\nmade\n' >"$FAKE/results"
expect "a try with no clear answer" 1 1 "connection reset"
expect "the run after it" 1 1 "Look in the cloud console"

exit "$failed"
