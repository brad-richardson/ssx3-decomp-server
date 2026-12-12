#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Install or update the lobby on a host: binary, unit and config, firewall
# ports, restart, then check that it runs the new binary and answers. The
# replaced binary and config are kept for rollback-lobby.sh.
#
# A restart drops everyone who is logged in or racing. --when-idle waits up to
# 30 minutes for the server to empty first.
#
# usage: deploy-lobby.sh [--dry-run] [--when-idle]
set -euo pipefail
. "$(dirname "$0")/common.sh"

dry_run=0 when_idle=0
for arg in "$@"; do
  case $arg in
    --dry-run) dry_run=1 ;;
    --when-idle) when_idle=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

load_settings
binary=${LOBBY_BINARY:-target/deploy/ssx3-lobby}
config=${LOBBY_CONFIG:-lobby.toml}
unit=$DEPLOY_DIR/systemd/ssx3-lobby.service
for f in "$binary" "$config" "$unit"; do
  [ -f "$f" ] || die "missing file: $f"
done

# Ports come from the config, so the firewall always matches it.
ports=$(python3 - "$config" <<'PY'
import ipaddress, sys
try:
    import tomllib
except ImportError:
    sys.exit("error: needs python3 3.11 or newer")
with open(sys.argv[1], "rb") as f:
    cfg = tomllib.load(f)
lobby, ports = cfg.get("lobby", {}), cfg.get("ports", {})
relay, sync = cfg.get("relay", {}), cfg.get("state_sync", {})
if lobby.get("bind", "127.0.0.1") == "127.0.0.1":
    sys.exit('error: the config only listens on this machine; set lobby.bind to "0.0.0.0"')
ip = ipaddress.ip_address(lobby.get("advertise_ip") or "0.0.0.0")
if ip.is_loopback or ip.is_unspecified:
    sys.exit("error: set lobby.advertise_ip to the address players reach")
udp = []
if relay.get("mode", "always") != "off":
    udp.append("%d:%d" % (relay.get("port_start", 3658), relay.get("port_end", 4657)))
if sync.get("enable"):
    udp += [str(int(p)) for p in [sync.get("port", 3657), *sync.get("legacy_ports", [])]]
print(int(ports.get("lobby", 11000)), int(ports.get("game", 10901)), int(ports.get("buddy", 13505)),
      int(cfg.get("health", {}).get("port", 8080)), ",".join(udp) or "none")
PY
)
read -r login_port game_port buddy_port health_port udp_ports <<<"$ports"

if command -v sha256sum >/dev/null; then
  hash=$(sha256sum "$binary")
else
  hash=$(shasum -a 256 "$binary")
fi
hash=${hash%% *}

find_host
echo "host:    $TARGET"
echo "binary:  $binary ($hash)"
echo "config:  $config"
echo "opens:   TCP $login_port $game_port $buddy_port, UDP $udp_ports"
if [ "$dry_run" = 1 ]; then
  echo "dry run: nothing was sent"
  exit 0
fi

if [ "$when_idle" = 1 ]; then
  [ "$health_port" != 0 ] || die "--when-idle needs the health port; it is 0 in $config"
  echo "waiting for the server to be idle"
  remote_root "$health_port" <<'REMOTE'
for _ in $(seq 360); do
  status=$(curl -s -m 5 "http://127.0.0.1:$1/statusz")
  case $status in *'"idle":true'*) exit 0 ;; esac
  sleep 5
done
echo "still not idle after 30 minutes: ${status:-no answer}" >&2
exit 1
REMOTE
fi

upload=$(ssh "${SSH_OPTS[@]}" "$TARGET" mktemp -d /tmp/ssx3-lobby.XXXXXXXX)
scp "${SSH_OPTS[@]}" "$binary" "$TARGET:$upload/ssx3-lobby"
scp "${SSH_OPTS[@]}" "$config" "$TARGET:$upload/lobby.toml"
scp "${SSH_OPTS[@]}" "$unit" "$TARGET:$upload/ssx3-lobby.service"

remote_root "$upload" "$hash" "$login_port,$game_port,$buddy_port" "$udp_ports" <<'REMOTE'
set -euo pipefail
upload=$1 hash=$2 tcp=$3 udp=$4
bin=/usr/local/bin/ssx3-lobby etc=/etc/ssx3-lobby

id ssx3-lobby >/dev/null 2>&1 ||
  useradd --system --user-group --no-create-home --shell /usr/sbin/nologin ssx3-lobby
mkdir -p "$etc"

# Keep what is running now, unless this is the same deploy again.
if [ -e "$bin" ] && [ -e "$etc/lobby.toml" ]; then
  if [ "$(readlink -f "$bin")" != "$bin.$hash" ] || ! cmp -s "$upload/lobby.toml" "$etc/lobby.toml"; then
    ln -sfn "$(readlink -f "$bin")" "$bin.previous"
    cp -p "$etc/lobby.toml" "$etc/lobby.toml.previous"
  fi
fi

install -m 0755 "$upload/ssx3-lobby" "$bin.$hash"
ln -sfn "$bin.$hash" "$bin"
# The config can hold a fixed server key, so only the service may read it.
install -m 0640 -o root -g ssx3-lobby "$upload/lobby.toml" "$etc/lobby.toml"
install -m 0644 "$upload/ssx3-lobby.service" /etc/systemd/system/ssx3-lobby.service
rm "$upload/ssx3-lobby" "$upload/lobby.toml" "$upload/ssx3-lobby.service"
rmdir "$upload"

for port in ${tcp//,/ }; do ufw allow "$port/tcp"; done
if [ "$udp" != none ]; then
  for port in ${udp//,/ }; do ufw allow "$port/udp"; done
fi

systemctl daemon-reload
systemctl enable ssx3-lobby.service
systemctl restart ssx3-lobby.service
sleep 3
pid=$(systemctl show ssx3-lobby.service --property=MainPID --value)
running=$(sha256sum "/proc/$pid/exe") || {
  echo "the server is not running:" >&2
  journalctl -u ssx3-lobby.service -n 20 --no-pager >&2
  exit 1
}
[ "${running%% *}" = "$hash" ] || { echo "the running binary is not the new one" >&2; exit 1; }
echo "running the new binary"
REMOTE

check_lobby "$HOST" "$login_port" "$game_port" "$buddy_port"
