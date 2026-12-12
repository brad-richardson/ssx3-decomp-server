#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Keep trying to create the instance until the cloud has room for it. Free Arm
# instances are often "Out of host capacity". Run `tofu apply` once first: it
# makes the network even when the instance fails.
#
# This applies without asking, but only a saved plan that creates the instance
# and changes nothing else. It stops if there is an instance already, or if it
# can't tell. It goes through the region's availability domains in turn and
# writes the one that worked to terraform.tfvars.
#
# usage: retry-instance.sh [hours=12] [seconds between tries=100]
set -euo pipefail
. "$(dirname "$0")/common.sh"
hours=${1:-12} pause=${2:-100}
instance=oci_core_instance.lobby
# Kept when a try ends without a clear answer, so that the next run stops too.
plan=retry.tfplan

# Reads a plan as JSON. Fails unless all it does is create the instance in the
# given availability domain.
only_creates_instance() {
  python3 -c '
import json, sys
address, domain = sys.argv[1:]
plan = json.load(sys.stdin)
changes = [c for c in plan["resource_changes"] if c["change"]["actions"] != ["no-op"]]
for c in changes:
    print("  planned:", "+".join(c["change"]["actions"]), c["address"], file=sys.stderr)
ok = (
    not plan.get("errored")
    and [(c["address"], c["change"]["actions"]) for c in changes] == [(address, ["create"])]
    and changes[0]["change"]["after"]["availability_domain"] == domain
)
sys.exit(not ok)
' "$instance" "$1"
}

no_room() {
  case $1 in *"Out of host capacity"* | *TooManyRequests*) ;; *) return 1 ;; esac
}

cd "$DEPLOY_DIR/oci"
[ -f terraform.tfvars ] || die "no deploy/oci/terraform.tfvars"
prefix=$(sed -nE 's/^availability_domain *= *"([^"]+-AD-)[0-9]+".*/\1/p' terraform.tfvars)
[ -n "$prefix" ] || die "availability_domain in terraform.tfvars must end in -AD-<number>"
[ ! -e "$plan" ] || die "an earlier try was cut off or failed in an unexpected way, so there may be an instance" \
  "that OpenTofu doesn't know about. Look in the cloud console, then delete deploy/oci/$plan"

end=$(($(date +%s) + hours * 3600))
while [ "$(date +%s)" -lt "$end" ]; do
  for ad in 1 2 3; do
    # Every time: a failed try can still leave an instance behind.
    resources=$(tofu state list -no-color 2>&1) ||
      die "can't read the OpenTofu state. Run tofu apply once first. $resources"
    if grep -qxF "$instance" <<<"$resources"; then
      die "the state already has an instance. Nothing was changed"
    fi
    if out=$(tofu plan -no-color -input=false -target="$instance" \
      -var "availability_domain=$prefix$ad" -out="$plan" 2>&1); then
      if ! tofu show -json "$plan" | only_creates_instance "$prefix$ad"; then
        rm -f "$plan"
        die "the plan has to create the instance and do nothing else. Nothing was changed. Run tofu plan to see why"
      fi
      if out=$(tofu apply -no-color -input=false "$plan" 2>&1); then
        sed -i.bak -E "s#^(availability_domain *= *\")[^\"]+#\1$prefix$ad#" terraform.tfvars
        rm -f "$plan"
        echo "created in $prefix$ad"
        tofu output -no-color
        exit 0
      fi
      no_room "$out" || die "$(tail -n 25 <<<"$out")"
    fi
    rm -f "$plan"
    no_room "$out" || die "$(tail -n 25 <<<"$out")"
    echo "$(date +%T) $prefix$ad: no room"
    sleep "$pause"
  done
done
die "no room after $hours hours"
