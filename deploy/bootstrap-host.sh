#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# One-time host bootstrap for the tunnel deploy, run by the operator
# from a checkout over the existing direct SSH (home-IP allowlisted).
# CI never uses this path.
#
#   TARGET=ubuntu@<host> DEPLOY_SSH_PUBLIC_KEY='ssh-ed25519 AAAA...' \
#   ADVERTISE_IP=<host public address> deploy/bootstrap-host.sh [--dry-run]
#
# Only the explicit file list below crosses SSH, staged in a fresh
# private directory on both sides. The remote half
# (deploy/bootstrap-remote.sh, printed in full by --dry-run) keeps
# the prior install until the new one validates.
#
# Order: create the Cloudflare Access application and its restrictive
# service-token policy FIRST, then run this bootstrap, set the GitHub
# secrets and the known-hosts variable, and add the tunnel route LAST.
set -eu
cd "$(dirname "$0")/.."

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

TARGET="${TARGET:?set TARGET to user@host}"
DEPLOY_SSH_PUBLIC_KEY="${DEPLOY_SSH_PUBLIC_KEY:-}"
ADVERTISE_IP="${ADVERTISE_IP:-}"
SSH_KEY="${SSH_KEY:-}"
# The operator connects over their already-trusted connection: strict
# checking against their existing known_hosts, never accept-new here.
SSH_OPTS=(-o ConnectTimeout=10 -o StrictHostKeyChecking=yes)
if [ -n "$SSH_KEY" ]; then
  SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
fi

FILES="
deploy/deploy.sh
deploy/bootstrap-remote.sh
deploy/entry/ssx3-deploy-entry
deploy/entry/verify_provenance.py
deploy/sudoers/ssx3-deploy-entry
deploy/lobby.production.toml
deploy/systemd/ssx3-lobby.service
"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/ssx3-bootstrap"
# shellcheck disable=SC2086
for f in $FILES; do
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    echo "bootstrap input missing or not a regular file: $f" >&2
    exit 1
  fi
  mkdir -p "$stage/ssx3-bootstrap/$(dirname "$f")"
  cp "$f" "$stage/ssx3-bootstrap/$f"
done
# One validated key record, or keep the existing slot untouched.
# Removal is explicit (REMOVE_DEPLOY_KEY=1); there is no silent
# replacement with a comment.
KEY_MODE_FILE="$stage/ssx3-bootstrap/key-mode"
if [ "${REMOVE_DEPLOY_KEY:-0}" = 1 ]; then
  echo remove > "$KEY_MODE_FILE"
  : > "$stage/ssx3-bootstrap/deploy-authorized_keys"
elif [ -n "$DEPLOY_SSH_PUBLIC_KEY" ]; then
  python3 - "$DEPLOY_SSH_PUBLIC_KEY" <<'PYEOF'
import base64, sys
key = sys.argv[1]
if "\n" in key or "\r" in key:
    sys.exit("DEPLOY_SSH_PUBLIC_KEY must be one single line")
parts = key.split()
if len(parts) not in (2, 3) or parts[0] != "ssh-ed25519":
    sys.exit("DEPLOY_SSH_PUBLIC_KEY must be one ssh-ed25519 key line")
try:
    blob = base64.b64decode(parts[1], validate=True)
except Exception:
    sys.exit("DEPLOY_SSH_PUBLIC_KEY blob is not valid base64")
# Parse the SSH wire format (RFC 8709 section 4): a length-prefixed
# "ssh-ed25519" string and a 32-byte key, nothing else.
import struct
if len(blob) < 4:
    sys.exit("DEPLOY_SSH_PUBLIC_KEY blob is truncated")
(name_len,) = struct.unpack(">I", blob[:4])
name = blob[4:4 + name_len]
rest = blob[4 + name_len:]
if name != b"ssh-ed25519" or len(rest) < 4:
    sys.exit("DEPLOY_SSH_PUBLIC_KEY is not an Ed25519 key blob")
(key_len,) = struct.unpack(">I", rest[:4])
if key_len != 32 or len(rest) != 4 + 32:
    sys.exit("DEPLOY_SSH_PUBLIC_KEY key must be exactly 32 bytes")
PYEOF
  echo replace > "$KEY_MODE_FILE"
  printf 'restrict,command="sudo -n /usr/local/sbin/ssx3-deploy-entry" %s\n' "$DEPLOY_SSH_PUBLIC_KEY" > "$stage/ssx3-bootstrap/deploy-authorized_keys"
else
  echo keep > "$KEY_MODE_FILE"
  : > "$stage/ssx3-bootstrap/deploy-authorized_keys"
fi
if [ -n "$ADVERTISE_IP" ]; then
  python3 - "$ADVERTISE_IP" <<'PYEOF'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
except Exception:
    sys.exit("ADVERTISE_IP must be one valid IPv4 address")
if ip.is_unspecified or "\n" in sys.argv[1]:
    sys.exit("ADVERTISE_IP must be one valid IPv4 address")
PYEOF
  printf 'ADVERTISE_IP=%s\n' "$ADVERTISE_IP" > "$stage/ssx3-bootstrap/deploy.env"
else
  : > "$stage/ssx3-bootstrap/deploy.env"
fi
chmod 0700 "$stage"

echo "bootstrap ssx3-lobby tunnel deploy on $TARGET"
echo "files crossing SSH (explicit list):"
# shellcheck disable=SC2086
printf '%s\n' $FILES "deploy-authorized_keys + deploy.env + key-mode (generated)"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "--- authorized_keys slot that would be installed (key body elided in this copy; shape shown) ---"
  sed 's/ AAAA[^ ]*/ AAAA.../' "$stage/ssx3-bootstrap/deploy-authorized_keys"
  echo "--- operator env ---"
  cat "$stage/ssx3-bootstrap/deploy.env"
  echo "--- remote script that would run as root ---"
  cat deploy/bootstrap-remote.sh
  echo "--- end of dry run; nothing was sent ---"
  exit 0
fi

tarball="$stage/files.tar"
tar -C "$stage/ssx3-bootstrap" -cf "$tarball" .
remote_stage=$(ssh "${SSH_OPTS[@]}" "$TARGET" "mktemp -d /tmp/ssx3-bootstrap.XXXXXXXX")
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$TARGET" "cat > $remote_stage/files.tar" < "$tarball"
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "$TARGET" "tar -C $remote_stage -xf $remote_stage/files.tar && sudo bash $remote_stage/deploy/bootstrap-remote.sh $remote_stage; rc=\$?; sudo rm -rf $remote_stage; exit \$rc"

cat <<'STEPS'

Host bootstrap done. Remaining one-time steps for the operator:

1. (First, per the setup order: create the Cloudflare Access
   application for ssx-ssh.bradr.dev with one Service Auth policy
   including only the CI service token; keep its Client ID and
   Secret for GitHub.)
2. GitHub: "production" environment secrets CF_ACCESS_CLIENT_ID,
   CF_ACCESS_CLIENT_SECRET and DEPLOY_SSH_KEY (the private half of
   the key whose public half bootstrap installed); repository
   variables DEPLOY_SSH_KNOWN_HOSTS (the host key line bootstrap
   printed above, host name ssx-ssh.bradr.dev) and
   DEPLOY_SSH_HOST_FINGERPRINT (the printed fingerprint, verified
   against that key line independently before it is set).
3. LAST, add the tunnel route: Zero Trust -> Networks -> Tunnels ->
   the existing tunnel the host's cloudflared-ssx3-health unit
   serves -> Public Hostnames -> Add: subdomain "ssx-ssh", domain
   "bradr.dev", service SSH ssh://localhost:22.
4. Tag v* and watch the deploy job stream the host deploy log.

Port 22 stays home-IP-only in the security list throughout; the
tunnel reaches sshd on localhost, and the deploy key can do exactly
one thing (see deploy/README.md).
STEPS
