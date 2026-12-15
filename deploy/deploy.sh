#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Deploy the lobby to a host over SSH (direct, or through an OCI
# Bastion session the caller has already opened): copy the static
# binary, unit and production config, keep the previous binary,
# restart, attest the running binary hash, and health-check the TCP
# listeners on the host. Any failure after the install step rolls back
# to the previous binary automatically.
#
# Ported from the lab's deploy-lobby-rust.sh (the direct-SSH deploy
# this replaces); the flow and the hash attestation are the same.
#
# Required environment:
#   TARGET            user@host to deploy to (e.g. ubuntu@203.0.113.10,
#                     or the Bastion session address)
# Optional environment:
#   BINARY            lobby binary (default target/deploy/ssx3-lobby)
#   CONFIG            config file (default deploy/lobby.production.toml)
#   UNIT              systemd unit (default deploy/systemd/ssx3-lobby.service)
#   SSH_KEY           SSH private key file; also used for scp
#   PROXY_COMMAND     ssh ProxyCommand (e.g. the Bastion session proxy
#                     extracted by the deploy workflow)
#   SSH_PORT          ssh/scp port (e.g. 2222 for a local test sshd)
#   SUDO              remote root prefix (default sudo; empty for root)
#   SYSTEMD_MODE      systemd (default) or none. none is for local
#                     test containers without systemd: the binary is
#                     started directly and tracked by a pid file.
#   DRY_RUN           1 prints the steps and touches nothing
set -eu

TARGET="${TARGET:?set TARGET to user@host}"
BINARY="${BINARY:-target/deploy/ssx3-lobby}"
CONFIG="${CONFIG:-deploy/lobby.production.toml}"
UNIT="${UNIT:-deploy/systemd/ssx3-lobby.service}"
SUDO="${SUDO-sudo}"
SYSTEMD_MODE="${SYSTEMD_MODE:-systemd}"
DRY_RUN="${DRY_RUN:-0}"
SERVICE="ssx3-lobby.service"
APP_USER="ssx3-lobby"
PORTS_CSV="${PORTS_CSV:-11000,10901,13505}"

SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
if [ -n "${SSH_KEY:-}" ]; then
  SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
fi
if [ -n "${PROXY_COMMAND:-}" ]; then
  SSH_OPTS+=(-o "ProxyCommand=$PROXY_COMMAND")
fi
SCP_OPTS=("${SSH_OPTS[@]}")
if [ -n "${SSH_PORT:-}" ]; then
  SSH_OPTS+=(-p "$SSH_PORT")
  SCP_OPTS+=(-P "$SSH_PORT")
fi

for f in "$BINARY" "$UNIT" "$CONFIG"; do
  if [ ! -f "$f" ]; then echo "missing: $f" >&2; exit 2; fi
done
EXPECTED_HASH="$(shasum -a 256 "$BINARY" | awk '{print $1}')"
INSTALLED=0

step() { printf '%s\n' "$*"; }

ssh_sudo() {
  if [ "$DRY_RUN" -eq 1 ]; then
    step "would run (ssh $TARGET, $SUDO): $*"
  else
    step "run (ssh $TARGET, $SUDO): $*"
    # shellcheck disable=SC2086
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$TARGET" $SUDO "$@"
  fi
}

rollback() {
  status=$?
  if [ "$status" -ne 0 ] && [ "$INSTALLED" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
    step "FAIL (exit $status): rolling back to the previous binary"
    # shellcheck disable=SC2086
    ssh "${SSH_OPTS[@]}" "$TARGET" $SUDO bash -s -- "$SYSTEMD_MODE" <<'REMOTE' || step "ROLLBACK FAILED: host needs manual recovery (see deploy/README.md)"
set -eu
mode=$1
if [ ! -f /usr/local/bin/ssx3-lobby.previous ]; then
  echo "no previous binary to roll back to" >&2
  exit 1
fi
prev_hash=$(sha256sum /usr/local/bin/ssx3-lobby.previous | awk '{print $1}')
install -m 0755 /usr/local/bin/ssx3-lobby.previous "/usr/local/bin/ssx3-lobby.$prev_hash"
ln -sfn "/usr/local/bin/ssx3-lobby.$prev_hash" /usr/local/bin/ssx3-lobby
if [ "$mode" = "none" ]; then
  if [ -f /tmp/ssx3-lobby.pid ]; then kill "$(cat /tmp/ssx3-lobby.pid)" 2>/dev/null || true; sleep 1; fi
  nohup /usr/local/bin/ssx3-lobby /etc/ssx3-lobby/lobby.toml >/tmp/ssx3-lobby.log 2>&1 &
  echo $! > /tmp/ssx3-lobby.pid
else
  systemctl restart ssx3-lobby.service
fi
sleep 3
if [ "$mode" = "none" ]; then
  pid=$(cat /tmp/ssx3-lobby.pid)
else
  pid=$(systemctl show ssx3-lobby.service --property=MainPID --value)
fi
running=$(sha256sum "/proc/$pid/exe" | awk '{print $1}')
[ "$running" = "$prev_hash" ] || { echo "rollback attestation failed" >&2; exit 1; }
echo "rolled back: running $prev_hash"
REMOTE
  fi
  exit "$status"
}
trap rollback EXIT

step "deploy ssx3-lobby to $TARGET (binary: $BINARY)"
step "1. create dedicated user $APP_USER (idempotent)"
if [ "$DRY_RUN" -eq 1 ]; then
  step "would run (ssh $TARGET, $SUDO): id $APP_USER || useradd --system --no-create-home --shell /usr/sbin/nologin $APP_USER"
else
  # shellcheck disable=SC2086
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO sh -c 'id $APP_USER || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin $APP_USER'"
fi

step "2. ship binary + unit + config to host"
if [ "$DRY_RUN" -eq 1 ]; then
  step "would run: scp $BINARY $UNIT $CONFIG to $TARGET:/tmp/"
else
  # shellcheck disable=SC2086
  scp "${SCP_OPTS[@]}" "$BINARY" "$TARGET:/tmp/ssx3-lobby.new"
  # shellcheck disable=SC2086
  scp "${SCP_OPTS[@]}" "$UNIT" "$TARGET:/tmp/ssx3-lobby.service.new"
  # shellcheck disable=SC2086
  scp "${SCP_OPTS[@]}" "$CONFIG" "$TARGET:/tmp/lobby.toml.new"
fi

step "3. install binary, unit and production config (previous binary kept)"
if [ "$DRY_RUN" -eq 1 ]; then
  step "would run (ssh $TARGET, $SUDO): preserve current lobby binary when present"
else
  # shellcheck disable=SC2086
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO sh -c 'if [ -x /usr/local/bin/ssx3-lobby ]; then cp -p \"\$(readlink -f /usr/local/bin/ssx3-lobby)\" /usr/local/bin/ssx3-lobby.previous; fi'"
fi
ssh_sudo install -m 0755 /tmp/ssx3-lobby.new "/usr/local/bin/ssx3-lobby.$EXPECTED_HASH"
ssh_sudo ln -sfn "/usr/local/bin/ssx3-lobby.$EXPECTED_HASH" /usr/local/bin/ssx3-lobby
ssh_sudo mkdir -p /etc/systemd/system
ssh_sudo install -m 0644 /tmp/ssx3-lobby.service.new /etc/systemd/system/ssx3-lobby.service
ssh_sudo mkdir -p /etc/ssx3-lobby
ssh_sudo install -m 0640 -o root -g "$APP_USER" /tmp/lobby.toml.new /etc/ssx3-lobby/lobby.toml
INSTALLED=1
if [ "$DRY_RUN" -eq 0 ]; then
  # shellcheck disable=SC2086
  ssh "${SSH_OPTS[@]}" "$TARGET" "rm -f /tmp/ssx3-lobby.new /tmp/ssx3-lobby.service.new /tmp/lobby.toml.new"
fi

step "4. restart the lobby ($SYSTEMD_MODE mode)"
if [ "$SYSTEMD_MODE" = "none" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    step "would run: stop pid in /tmp/ssx3-lobby.pid if any, start the binary directly"
  else
    # shellcheck disable=SC2086
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO sh -c 'if [ -f /tmp/ssx3-lobby.pid ]; then kill \"\$(cat /tmp/ssx3-lobby.pid)\" 2>/dev/null || true; sleep 1; fi; nohup /usr/local/bin/ssx3-lobby /etc/ssx3-lobby/lobby.toml >/tmp/ssx3-lobby.log 2>&1 & echo \$! > /tmp/ssx3-lobby.pid'"
  fi
else
  ssh_sudo systemctl daemon-reload
  ssh_sudo systemctl enable "$SERVICE"
  ssh_sudo systemctl restart "$SERVICE"
fi

step "5. attest the running binary hash"
if [ "$DRY_RUN" -eq 0 ]; then
  sleep 3
  if [ "$SYSTEMD_MODE" = "none" ]; then
    # shellcheck disable=SC2016
    PID_EXPR='pid=$(cat /tmp/ssx3-lobby.pid)'
  else
    # shellcheck disable=SC2016
    PID_EXPR='pid=$(systemctl show ssx3-lobby.service --property=MainPID --value); test "$pid" -gt 0'
  fi
  # shellcheck disable=SC2086
  # shellcheck disable=SC2029
  RUNNING_HASH="$(ssh "${SSH_OPTS[@]}" "$TARGET" "$SUDO sh -c '$PID_EXPR && sha256sum \"/proc/\$pid/exe\"'" | awk '{print $1}')"
  if [ "$RUNNING_HASH" != "$EXPECTED_HASH" ]; then
    step "FAIL: running binary hash differs from deployed binary"
    exit 1
  fi
  step "running binary SHA-256: $RUNNING_HASH"
else
  step "would attest /proc/<pid>/exe SHA-256 against $EXPECTED_HASH"
fi

step "6. health check TCP listeners on the host (retry up to 60 s each)"
if [ "$DRY_RUN" -eq 1 ]; then
  step "would run (ssh $TARGET): python3 TCP connect 127.0.0.1 ports $PORTS_CSV plus @dir probe"
else
  # shellcheck disable=SC2086
  ssh "${SSH_OPTS[@]}" "$TARGET" python3 - "$PORTS_CSV" <<'PY'
import socket, sys, time
ports = [int(p) for p in sys.argv[1].split(",")]
def wait_for(port):
    err = None
    for _ in range(12):
        try:
            return socket.create_connection(("127.0.0.1", port), timeout=5)
        except OSError as e:
            err = e
            time.sleep(5)
    sys.exit(f"FAIL: TCP {port}: {err}")
for port in ports[1:]:
    wait_for(port).close()
s = wait_for(ports[0])
body = b"PROD=SSX-PS2-2004\nLANG=en\nSLUS=SLUS_20772\n\x00"
s.sendall(b"@dir" + b"\x00\x00\x00\x00" + (12 + len(body)).to_bytes(4, "big") + body)
d = s.recv(512)
ok = d[:4] == b"@dir" and b"PORT=%d" % ports[1] in d
print("healthy" if ok else "UNHEALTHY: " + repr(d[:60]))
sys.exit(0 if ok else 1)
PY
fi

trap - EXIT
step "done."
