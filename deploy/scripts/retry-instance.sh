#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Keep trying to create the instance until the cloud has room for it. Free Arm
# instances are often "Out of host capacity". Run `tofu apply` once first: it
# makes the network even when the instance fails.
#
# This applies without asking, but only to the instance. It goes through the
# region's availability domains in turn and writes the one that worked to
# terraform.tfvars, because a later apply with another value would replace the
# instance.
#
# usage: retry-instance.sh [hours=12] [seconds between tries=100]
set -euo pipefail
. "$(dirname "$0")/common.sh"
hours=${1:-12} pause=${2:-100}

cd "$DEPLOY_DIR/oci"
[ -f terraform.tfvars ] || die "no deploy/oci/terraform.tfvars"
prefix=$(sed -nE 's/^availability_domain *= *"([^"]+-AD-)[0-9]+".*/\1/p' terraform.tfvars)
[ -n "$prefix" ] || die "availability_domain in terraform.tfvars must end in -AD-<number>"

end=$(($(date +%s) + hours * 3600))
while [ "$(date +%s)" -lt "$end" ]; do
  for ad in 1 2 3; do
    if out=$(tofu apply -no-color -auto-approve -target=oci_core_instance.lobby \
      -var "availability_domain=$prefix$ad" 2>&1); then
      sed -i.bak -E "s#^(availability_domain *= *\")[^\"]+#\1$prefix$ad#" terraform.tfvars
      echo "created in $prefix$ad"
      tofu output -no-color
      exit 0
    fi
    case $out in
      *"Out of host capacity"* | *TooManyRequests*) echo "$(date +%T) $prefix$ad: no room" ;;
      *) die "$(tail -n 25 <<<"$out")" ;;
    esac
    sleep "$pause"
  done
done
die "no room after $hours hours"
