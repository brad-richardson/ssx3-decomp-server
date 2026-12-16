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
BACKUP="/var/lib/ssx3-deploy/bootstrap-backup"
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
import configparser, ipaddress, json, tomllib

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
if mode == "replace":
    lines = open("deploy-authorized_keys").read().splitlines()
    assert len(lines) == 1, "exactly one key record"
    line = lines[0]
    prefix = 'restrict,command="sudo -n /usr/local/sbin/ssx3-deploy-entry" ssh-ed25519 '
    assert line.startswith(prefix), "key record shape"
    import base64
    base64.b64decode(line[len(prefix):].split()[0], validate=True)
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
rm -rf "$BACKUP"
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
if [ -d /opt/ssx3-lobby-deploy ]; then touch "$BACKUP/opt.present"; fi

restore_access() {
  echo "bootstrap failed; restoring entry, grant, key, env and tree together" >&2
  for pair in \
    "entry /usr/local/sbin/ssx3-deploy-entry 0755" \
    "sudoers /etc/sudoers.d/ssx3-deploy-entry 0440" \
    "keys $DEPLOY_HOME/.ssh/authorized_keys 0644" \
    "env /etc/ssx3-lobby/deploy.env 0600"; do
    # shellcheck disable=SC2086
    set -- $pair
    if [ -f "$BACKUP/$1" ]; then
      install -m "$3" "$BACKUP/$1" "$2"
    else
      rm -f "$2"
    fi
  done
  rm -rf /opt/ssx3-lobby-deploy
  if [ -f "$BACKUP/opt.present" ] && [ -d /opt/ssx3-lobby-deploy.prev ]; then
    mv /opt/ssx3-lobby-deploy.prev /opt/ssx3-lobby-deploy
  fi
  systemctl daemon-reload || true
  exit 1
}

rm -rf /opt/ssx3-lobby-deploy.new
mkdir -p /opt/ssx3-lobby-deploy.new
cp -R deploy /opt/ssx3-lobby-deploy.new/
chown -R root:root /opt/ssx3-lobby-deploy.new
chmod 0755 /opt/ssx3-lobby-deploy.new/deploy/deploy.sh \
  /opt/ssx3-lobby-deploy.new/deploy/entry/ssx3-deploy-entry
if [ -d /opt/ssx3-lobby-deploy ]; then
  rm -rf /opt/ssx3-lobby-deploy.prev
  mv /opt/ssx3-lobby-deploy /opt/ssx3-lobby-deploy.prev
fi
mv /opt/ssx3-lobby-deploy.new /opt/ssx3-lobby-deploy

mkdir -p /etc/ssx3-lobby /usr/local/sbin
install -m 0755 /opt/ssx3-lobby-deploy/deploy/entry/ssx3-deploy-entry /usr/local/sbin/ssx3-deploy-entry || restore_access
install -m 0440 /opt/ssx3-lobby-deploy/deploy/sudoers/ssx3-deploy-entry /etc/sudoers.d/ssx3-deploy-entry || restore_access
visudo -c /etc/sudoers.d/ssx3-deploy-entry || restore_access
case "$KEY_MODE" in
  replace) install -m 0644 -o root -g root deploy-authorized_keys "$DEPLOY_HOME/.ssh/authorized_keys" || restore_access ;;
  remove) rm -f "$DEPLOY_HOME/.ssh/authorized_keys" ;;
  keep) : ;;
esac
if [ -s deploy.env ]; then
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
out = subprocess.run(["sudo", "-l", "-U", "ssx3-deploy"],
                     capture_output=True, text=True).stdout
grants = [ln.strip() for ln in out.splitlines() if "NOPASSWD:" in ln]
expected = "(root) NOPASSWD: /usr/local/sbin/ssx3-deploy-entry \"\""
if grants != [expected]:
    print(f"effective sudo grant is {grants}, expected exactly [{expected}]", file=sys.stderr)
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
echo "host bootstrap complete (versions recorded above)"
