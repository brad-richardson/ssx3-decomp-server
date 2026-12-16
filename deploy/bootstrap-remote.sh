#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Remote half of bootstrap-host.sh: runs as root on the host.
# Serialized with deploys on the shared lock. The whole candidate —
# scripts, sudo policy, key record, TOML, unit — is validated before
# anything is promoted, and a failure anywhere restores the entry,
# the sudo grant, the key slot, the operator env and the /opt tree
# together.
set -eu

STAGE="${1:?staging dir}"
COSIGN_VERSION="v3.1.6"
COSIGN_SHA256_ARM64="bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334"
COSIGN_PATH="/usr/local/bin/cosign"
DEPLOY_USER="ssx3-deploy"
DEPLOY_HOME="/var/lib/ssx3-deploy-ssh"
BACKUP="/var/lib/ssx3-deploy/bootstrap-backup/run-$(date +%Y%m%dT%H%M%S)-$$"

tree_manifest() {
  (cd "$1" && find . -type f -exec sha256sum {} + | LC_ALL=C sort -k2)
}

# What this run has actually moved, per path. Restore touches only
# these; an untouched live path is never deleted or rewritten.
MOVED_ENTRY=0 MOVED_SUDOERS=0 MOVED_KEYS=0 MOVED_ENV=0
LIVE_DISPLACED=0 TREE_INSTALLED=0 PREV_DISPLACED=0
FILES="
deploy/deploy.sh
deploy/bootstrap-remote.sh
deploy/entry/ssx3-deploy-entry
deploy/entry/verify_provenance.py
deploy/sudoers/ssx3-deploy-entry
deploy/lobby.production.toml
deploy/systemd/ssx3-lobby.service
"

mkdir -p /var/lib/ssx3-deploy
exec 9>/var/lib/ssx3-deploy/deploy.lock
flock -w 120 9 || { echo "could not take the deploy lock" >&2; exit 1; }

# sshd and sudo must already exist and be the host's chosen builds
# (production is documented as sudo-rs on Ubuntu 26.04). Bootstrap
# requires them; it never installs, upgrades or enables them.
[ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1 || { echo "sshd is not installed; bootstrap will not install it" >&2; exit 1; }
command -v sudo >/dev/null 2>&1 || { echo "sudo is not installed; bootstrap will not install it" >&2; exit 1; }
systemctl is-active --quiet ssh.service || systemctl is-active --quiet sshd.service || {
  echo "sshd is not active; bootstrap will not change its startup policy" >&2
  exit 1
}
sudo --version | head -n 1

apt-get update
apt-get install -y --no-install-recommends python3 curl ca-certificates
echo "recorded package versions:"
dpkg-query -W -f='${Package} ${Version}\n' python3 openssh-server
sudo --version | head -n 1

verify_cosign() {
  [ -x "$COSIGN_PATH" ] || return 1
  [ "$(sha256sum "$COSIGN_PATH" | awk '{print $1}')" = "$COSIGN_SHA256_ARM64" ]
}
if ! verify_cosign; then
  echo "installing cosign $COSIGN_VERSION (pinned digest)"
  tmp=$(mktemp -d)
  curl -fsSL --max-time 300 -o "$tmp/cosign-linux-arm64" \
    "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-arm64"
  echo "$COSIGN_SHA256_ARM64  $tmp/cosign-linux-arm64" | sha256sum -c -
  install -m 0755 "$tmp/cosign-linux-arm64" "$COSIGN_PATH"
  rm -rf "$tmp"
  verify_cosign
fi
"$COSIGN_PATH" version

cd "$STAGE"
# shellcheck disable=SC2086
for f in $FILES deploy-authorized_keys deploy.env key-mode; do
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    echo "staged input missing or not a regular file: $f" >&2
    exit 1
  fi
done
KEY_MODE=$(cat key-mode)
bash -n deploy/deploy.sh
bash -n deploy/bootstrap-remote.sh
sh -n deploy/entry/ssx3-deploy-entry
python3 - <<'PYEOF'
import configparser, ipaddress, json, os, tomllib

compile(open("deploy/entry/verify_provenance.py", "rb").read(),
        "verify_provenance.py", "exec")

parser = configparser.ConfigParser(interpolation=None, strict=False)
parser.optionxform = str
parser.read("deploy/systemd/ssx3-lobby.service")
assert parser.sections()
assert parser["Service"]["ExecStart"].startswith("/usr/local/bin/ssx3-lobby")

with open("deploy/lobby.production.toml", "rb") as f:
    config = tomllib.load(f)
assert config["ports"]["lobby"] == 11000
assert config["relay"]["port_start"] == 3658

env_text = open("deploy.env").read()
if env_text.strip():
    lines = env_text.strip().splitlines()
    assert len(lines) == 1 and lines[0].startswith("ADVERTISE_IP=")
    ipaddress.IPv4Address(lines[0].split("=", 1)[1])

mode = open("key-mode").read().strip()
assert mode in ("replace", "keep", "remove"), mode
def check_key_record(line):
    import base64, struct
    prefix = 'restrict,command="sudo -n /usr/local/sbin/ssx3-deploy-entry" ssh-ed25519 '
    assert line.startswith(prefix), "key record shape"
    blob = base64.b64decode(line[len(prefix):].split()[0], validate=True)
    (name_len,) = struct.unpack(">I", blob[:4])
    assert blob[4:4 + name_len] == b"ssh-ed25519", "not an Ed25519 blob"
    rest = blob[4 + name_len:]
    (key_len,) = struct.unpack(">I", rest[:4])
    assert key_len == 32 and len(rest) == 36, "Ed25519 key must be 32 bytes"

if mode == "replace":
    lines = open("deploy-authorized_keys").read().splitlines()
    assert len(lines) == 1, "exactly one key record"
    check_key_record(lines[0])
elif mode == "keep":
    path = "/var/lib/ssx3-deploy-ssh/.ssh/authorized_keys"
    try:
        current = open(path).read().splitlines()
    except FileNotFoundError:
        raise SystemExit("key-mode keep but no installed key slot exists")
    assert len(current) == 1, "retained slot must hold exactly one key"
    check_key_record(current[0])
    assert os.stat(path).st_uid == 0, "retained slot must be root-owned"
print("candidate policy, key, TOML, unit and env ok")
PYEOF
visudo -cf deploy/sudoers/ssx3-deploy-entry
echo "candidate validation ok"

# Account identity, verified before any grant is (re)installed.
if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
  useradd --system --home-dir "$DEPLOY_HOME" --no-create-home \
    --shell /bin/bash "$DEPLOY_USER"
else
  usermod --shell /bin/bash --home "$DEPLOY_HOME" "$DEPLOY_USER"
fi
passwd -l "$DEPLOY_USER" >/dev/null
[ "$(getent passwd "$DEPLOY_USER" | cut -d: -f6)" = "$DEPLOY_HOME" ]
[ "$(getent passwd "$DEPLOY_USER" | cut -d: -f7)" = "/bin/bash" ]
passwd -S "$DEPLOY_USER" | awk '{exit !($2 == "L")}' || {
  echo "deploy user password is not locked" >&2
  exit 1
}
[ "$(id -Gn "$DEPLOY_USER")" = "$DEPLOY_USER" ] || {
  echo "deploy user must be in its own group only" >&2
  exit 1
}
[ ! -e "$DEPLOY_HOME/.ssh/authorized_keys2" ] || {
  echo "alternate authorized_keys2 present for the deploy user" >&2
  exit 1
}
[ ! -e "/etc/ssh/authorized_keys/$DEPLOY_USER" ] || {
  echo "alternate /etc/ssh key source present for the deploy user" >&2
  exit 1
}
install -d -m 0755 -o root -g root "$DEPLOY_HOME" "$DEPLOY_HOME/.ssh"
install -d -m 0755 -o root -g root /var/lib/ssx3-deploy
install -d -m 0700 -o root -g root /var/lib/ssx3-deploy/staging /var/lib/ssx3-deploy/tuf

# Snapshot the whole access state; failure restores it together.
# Each run keeps its own backup directory; earlier backups and the
# previous tree generation (.prev) are never deleted by a new run.
mkdir -p "$BACKUP"
chmod 0700 "$BACKUP"
for pair in \
  "/usr/local/sbin/ssx3-deploy-entry entry" \
  "/etc/sudoers.d/ssx3-deploy-entry sudoers" \
  "$DEPLOY_HOME/.ssh/authorized_keys keys" \
  "/etc/ssx3-lobby/deploy.env env"; do
  # shellcheck disable=SC2086
  set -- $pair
  if [ -f "$1" ]; then cp -p "$1" "$BACKUP/$2"; else echo absent > "$BACKUP/$2.absent"; fi
done
if [ -d /opt/ssx3-lobby-deploy ]; then
  touch "$BACKUP/opt.present"
  tree_manifest /opt/ssx3-lobby-deploy > "$BACKUP/tree.manifest"
fi
if [ -d /opt/ssx3-lobby-deploy.prev ]; then
  touch "$BACKUP/prev.present"
  tree_manifest /opt/ssx3-lobby-deploy.prev > "$BACKUP/prev.manifest"
fi

restore_access() {
  trap - ERR
  echo "bootstrap failed; restoring only what this run moved" >&2
  local failures=0
  verify_tree() {
    # $1 = live dir, $2 = recorded manifest, $3 = label
    if [ ! -f "$2" ]; then return 0; fi
    if [ ! -d "$1" ]; then
      echo "restore mismatch: $3 tree absent" >&2
      failures=$((failures + 1))
      return 0
    fi
    tree_manifest "$1" > "$BACKUP/verify.tmp"
    if cmp -s "$BACKUP/verify.tmp" "$2"; then
      echo "restored $3 tree verified (manifest $(sha256sum "$2" | awk '{print $1}'))"
    else
      echo "restore mismatch: $3 tree" >&2
      failures=$((failures + 1))
    fi
  }
  restore_one() {
    # $1 = backup name, $2 = destination, $3 = mode, $4 = moved flag
    if [ "$4" -ne 1 ]; then return 0; fi
    # Every restore is attempted even if an earlier one fails.
    if [ -f "$BACKUP/$1" ]; then
      install -m "$3" "$BACKUP/$1" "$2" || failures=$((failures + 1))
      sha256sum "$2" || failures=$((failures + 1))
      cmp -s "$BACKUP/$1" "$2" || { echo "restore mismatch: $2" >&2; failures=$((failures + 1)); }
    else
      rm -f "$2" || failures=$((failures + 1))
      if [ -e "$2" ]; then
        echo "restore mismatch: $2 should be absent" >&2
        failures=$((failures + 1))
      else
        echo "restored absent: $2"
      fi
    fi
  }
  restore_one entry /usr/local/sbin/ssx3-deploy-entry 0755 "$MOVED_ENTRY"
  restore_one sudoers /etc/sudoers.d/ssx3-deploy-entry 0440 "$MOVED_SUDOERS"
  restore_one keys "$DEPLOY_HOME/.ssh/authorized_keys" 0644 "$MOVED_KEYS"
  restore_one env /etc/ssx3-lobby/deploy.env 0600 "$MOVED_ENV"
  # Tree: undo only this run's renames, in reverse order.
  if [ "$TREE_INSTALLED" -eq 1 ]; then
    rm -rf /opt/ssx3-lobby-deploy || failures=$((failures + 1))
  fi
  if [ "$LIVE_DISPLACED" -eq 1 ]; then
    mv /opt/ssx3-lobby-deploy.prev /opt/ssx3-lobby-deploy || failures=$((failures + 1))
  fi
  if [ "$PREV_DISPLACED" -eq 1 ]; then
    mv "$BACKUP/tree-prev-displaced" /opt/ssx3-lobby-deploy.prev || failures=$((failures + 1))
  fi
  if [ "$TREE_INSTALLED" -eq 1 ] || [ "$LIVE_DISPLACED" -eq 1 ]; then
    verify_tree /opt/ssx3-lobby-deploy "$BACKUP/tree.manifest" live
  else
    verify_tree /opt/ssx3-lobby-deploy "$BACKUP/tree.manifest" untouched-live
  fi
  if [ "$PREV_DISPLACED" -eq 1 ]; then
    verify_tree /opt/ssx3-lobby-deploy.prev "$BACKUP/prev.manifest" prev
  fi
  systemctl daemon-reload || true
  echo "bootstrap backup retained at $BACKUP (restore failures: $failures)" >&2
  exit 1
}

# Reject unexpected destination types before anything changes: a
# directory where a file belongs must stop the promotion here, not
# halfway through it (round 3's sabotage receipt).
for dest in /usr/local/sbin/ssx3-deploy-entry /etc/sudoers.d/ssx3-deploy-entry \
  "$DEPLOY_HOME/.ssh/authorized_keys" /etc/ssx3-lobby/deploy.env; do
  if [ -e "$dest" ] && [ ! -f "$dest" ]; then
    echo "destination $dest exists and is not a regular file; refusing to promote" >&2
    exit 1
  fi
done
if [ -e /opt/ssx3-lobby-deploy ] && [ ! -d /opt/ssx3-lobby-deploy ]; then
  echo "/opt/ssx3-lobby-deploy exists and is not a directory; refusing" >&2
  exit 1
fi
# Rollback is armed before the first swap from here on.
trap 'restore_access' ERR

rm -rf /opt/ssx3-lobby-deploy.new
mkdir -p /opt/ssx3-lobby-deploy.new
cp -R deploy /opt/ssx3-lobby-deploy.new/
chown -R root:root /opt/ssx3-lobby-deploy.new
chmod 0755 /opt/ssx3-lobby-deploy.new/deploy/deploy.sh \
  /opt/ssx3-lobby-deploy.new/deploy/entry/ssx3-deploy-entry
# Renames, tracked so restore undoes exactly these and nothing else.
# A pre-existing .prev is this host's previous generation: it is
# displaced into the backup, never deleted by this run.
if [ -d /opt/ssx3-lobby-deploy.prev ]; then
  mv /opt/ssx3-lobby-deploy.prev "$BACKUP/tree-prev-displaced"
  PREV_DISPLACED=1
fi
if [ -d /opt/ssx3-lobby-deploy ]; then
  mv /opt/ssx3-lobby-deploy /opt/ssx3-lobby-deploy.prev
  LIVE_DISPLACED=1
fi
mv /opt/ssx3-lobby-deploy.new /opt/ssx3-lobby-deploy
TREE_INSTALLED=1

mkdir -p /etc/ssx3-lobby /usr/local/sbin
MOVED_ENTRY=1
install -m 0755 /opt/ssx3-lobby-deploy/deploy/entry/ssx3-deploy-entry /usr/local/sbin/ssx3-deploy-entry || restore_access
MOVED_SUDOERS=1
install -m 0440 /opt/ssx3-lobby-deploy/deploy/sudoers/ssx3-deploy-entry /etc/sudoers.d/ssx3-deploy-entry || restore_access
visudo -c /etc/sudoers.d/ssx3-deploy-entry || restore_access
case "$KEY_MODE" in
  replace) MOVED_KEYS=1; install -m 0644 -o root -g root deploy-authorized_keys "$DEPLOY_HOME/.ssh/authorized_keys" || restore_access ;;
  remove) MOVED_KEYS=1; rm -f "$DEPLOY_HOME/.ssh/authorized_keys" ;;
  keep) : ;;
esac
if [ -s deploy.env ]; then
  MOVED_ENV=1
  install -m 0600 -o root -g root deploy.env /etc/ssx3-lobby/deploy.env || restore_access
fi

systemctl disable --now ssx3-lobby-deploy-listener.service ssx3-lobby-deploy.path 2>/dev/null || true
rm -f /etc/systemd/system/ssx3-lobby-deploy-listener.service \
  /etc/systemd/system/ssx3-lobby-deploy.path \
  /etc/systemd/system/ssx3-lobby-deploy.service
if pgrep -f ssx3_deploy_listener >/dev/null 2>&1; then
  echo "an old deploy listener process is still running after retirement" >&2
  restore_access
fi
systemctl daemon-reload || restore_access

systemctl is-active --quiet ssh.service || systemctl is-active --quiet sshd.service || restore_access
echo "sshd: active (startup policy untouched)"
test -x /usr/local/sbin/ssx3-deploy-entry || restore_access
echo "entry: installed"
# The complete effective grant must be exactly the one entry command.
python3 - <<'PYEOF' || restore_access
import subprocess, sys
proc = subprocess.run(["sudo", "-l", "-U", "ssx3-deploy"],
                      capture_output=True, text=True)
if proc.returncode != 0:
    print(f"sudo -l failed (rc={proc.returncode})", file=sys.stderr)
    sys.exit(1)
if "may run the following commands" not in proc.stdout:
    print("sudo -l has no command list for the deploy user", file=sys.stderr)
    sys.exit(1)
# Effective grants are the indented "(runas) ..." lines that follow
# the header; anything else in the listing fails the exact compare.
grants = [ln.strip() for ln in proc.stdout.splitlines()
          if ln[:1].isspace() and ln.strip().startswith("(")]
expected = "(root) NOPASSWD: /usr/local/sbin/ssx3-deploy-entry \"\""
if grants != [expected]:
    print(f"effective sudo grants are {grants}, expected exactly [{expected}]", file=sys.stderr)
    sys.exit(1)
print("sudoers: exactly the one argument-less entry grant")
PYEOF

echo "host SSH public key (pin as DEPLOY_SSH_KNOWN_HOSTS, host ssx-ssh.bradr.dev):"
scanned=$(ssh-keyscan -t ed25519 127.0.0.1 2>/dev/null | sed 's/^[^ ]*/ssx-ssh.bradr.dev/')
[ -n "$scanned" ] || { echo "ssh-keyscan returned nothing" >&2; restore_access; }
printf '%s\n' "$scanned"
scan_fp=$(printf '%s\n' "$scanned" | ssh-keygen -lf - | awk '{print $2}')
local_fp=$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')
if [ "$scan_fp" != "$local_fp" ]; then
  echo "host key scan does not match the local host key fingerprint" >&2
  restore_access
fi
echo "host key scan matches the local fingerprint: $local_fp"
echo "installed files after bootstrap (after-hashes):"
sha256sum /usr/local/sbin/ssx3-deploy-entry /etc/sudoers.d/ssx3-deploy-entry
# Absence is an expected end state here, not a hash failure: the key
# is gone after an explicit revocation, and the env exists only when
# the operator supplied ADVERTISE_IP.
if [ "$KEY_MODE" = "remove" ]; then
  if [ -e "$DEPLOY_HOME/.ssh/authorized_keys" ]; then
    echo "deploy key still present after explicit revocation" >&2
    restore_access
  fi
  echo "deploy key: absent (revoked)"
else
  sha256sum "$DEPLOY_HOME/.ssh/authorized_keys"
fi
if [ -f /etc/ssx3-lobby/deploy.env ]; then
  sha256sum /etc/ssx3-lobby/deploy.env
else
  echo "deploy env: absent (no ADVERTISE_IP supplied)"
fi
echo "host bootstrap complete (versions recorded above)"
