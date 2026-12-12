#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Swap the lobby's binary and config with the ones the last deploy replaced.
# Running it again swaps back. The firewall and the unit stay as they are.
# usage: rollback-lobby.sh
set -euo pipefail
. "$(dirname "$0")/common.sh"
[ $# = 0 ] || die "rollback-lobby.sh takes no arguments"

load_settings
find_host
echo "rolling back $TARGET"
remote_root <<'REMOTE'
set -euo pipefail
bin=/usr/local/bin/ssx3-lobby config=/etc/ssx3-lobby/lobby.toml
[ -e "$bin.previous" ] && [ -e "$config.previous" ] ||
  { echo "there is no earlier deploy to go back to" >&2; exit 1; }

current=$(readlink -f "$bin") previous=$(readlink -f "$bin.previous")
ln -sfn "$previous" "$bin"
ln -sfn "$current" "$bin.previous"
mv "$config" "$config.swap"
mv "$config.previous" "$config"
mv "$config.swap" "$config.previous"

systemctl restart ssx3-lobby.service
sleep 3
pid=$(systemctl show ssx3-lobby.service --property=MainPID --value)
[ "$(readlink -f "/proc/$pid/exe")" = "$previous" ] ||
  { echo "the server is not running the earlier binary" >&2; exit 1; }
echo "running $previous"
REMOTE
