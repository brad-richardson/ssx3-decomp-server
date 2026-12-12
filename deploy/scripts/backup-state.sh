#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copy the OpenTofu state to a dated folder in STATE_BACKUP_DIR. Without the
# state, OpenTofu no longer knows which cloud resources are yours. It can hold
# sensitive values, so the copy is readable by you only.
# usage: backup-state.sh
set -euo pipefail
. "$(dirname "$0")/common.sh"
[ $# = 0 ] || die "backup-state.sh takes no arguments"

load_settings
[ -n "${STATE_BACKUP_DIR:-}" ] || die "set STATE_BACKUP_DIR"
state=$DEPLOY_DIR/oci/terraform.tfstate
[ -f "$state" ] || die "no state file yet: $state"

umask 077
dest=$STATE_BACKUP_DIR/$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$dest"
cp "$state" "$dest/"
echo "copied the state to $dest"
