# shellcheck shell=bash
# SPDX-License-Identifier: MIT
# Sourced by the other scripts: settings, ssh and the login-port check.

DEPLOY_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Relative paths in the settings are relative to the repository root.
cd "$DEPLOY_DIR/.." || exit 2

die() {
  echo "error: $*" >&2
  exit 1
}

load_settings() {
  local line key value
  if [ -f "$DEPLOY_DIR/deploy.env" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case $line in '' | '#'*) continue ;; esac
      key=${line%%=*} value=${line#*=}
      case $key in
        LOBBY_HOST | SSH_USER | SSH_KEY | LOBBY_BINARY | LOBBY_CONFIG | STATE_BACKUP_DIR) ;;
        *) die "deploy.env: unknown setting '$key'" ;;
      esac
      [ -n "${!key+set}" ] || printf -v "$key" %s "${value/#\~\//$HOME/}"
    done <"$DEPLOY_DIR/deploy.env"
  fi
  SSH_USER=${SSH_USER:-ubuntu}
}

# Sets HOST, TARGET and SSH_OPTS.
find_host() {
  HOST=${LOBBY_HOST:-}
  if [ -z "$HOST" ]; then
    HOST=$(tofu -chdir="$DEPLOY_DIR/oci" output -raw lobby_address) ||
      die "set LOBBY_HOST, or create the host with deploy/oci first"
  fi
  TARGET=$SSH_USER@$HOST
  SSH_OPTS=(-o ConnectTimeout=10)
  if [ -n "${SSH_KEY:-}" ]; then
    SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
  fi
}

# Runs the script on stdin as root on the host, with the given arguments.
# ssh joins arguments with spaces, so none of them may contain any.
remote_root() {
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$TARGET" sudo bash -s -- "$@"
}

# Asks the login port for the game server's address, as the game does first.
# usage: check_lobby <host> <login port> <game port> <buddy port>
check_lobby() {
  python3 - "$@" <<'PY'
import socket, sys, time
host, login, game, buddy = sys.argv[1], *map(int, sys.argv[2:])
def wait_for(port):
    for _ in range(12):
        try:
            return socket.create_connection((host, port), timeout=5)
        except OSError as e:
            error = e
            time.sleep(5)
    sys.exit(f"FAIL: TCP {port}: {error}. Is this machine in player_cidrs?")
for port in (game, buddy):
    wait_for(port).close()
s = wait_for(login)
body = b"PROD=SSX-PS2-2004\nLANG=en\n\0"
s.sendall(b"@dir" + bytes(4) + (12 + len(body)).to_bytes(4, "big") + body)
reply = s.recv(512)
if reply[:4] != b"@dir" or b"PORT=%d" % game not in reply:
    sys.exit(f"FAIL: unexpected login reply {reply[:60]!r}")
print(f"ok: TCP {login}, {game} and {buddy} answer")
PY
}
