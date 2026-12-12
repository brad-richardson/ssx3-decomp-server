#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Key-only ssh, no root login, and automatic security updates with a 03:00
# reboot when one is needed. deploy/oci/cloud-init.yaml does the same on first
# boot; this is for a host that was made some other way. Ubuntu or Debian.
# usage: harden-host.sh
set -euo pipefail
. "$(dirname "$0")/common.sh"
[ $# = 0 ] || die "harden-host.sh takes no arguments"

load_settings
[ "$SSH_USER" != root ] || die "this turns root login off; log in as another user with sudo first"
find_host
# Only a key login may do this, or it could lock you out.
SSH_OPTS+=(-o PasswordAuthentication=no -o KbdInteractiveAuthentication=no)

echo "hardening $TARGET"
remote_root <<'REMOTE'
set -euo pipefail
# sshd keeps the first value it reads, so this must sort before the image's own files.
printf '%s\n' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'PermitRootLogin no' \
  >/etc/ssh/sshd_config.d/00-ssx3-lobby.conf
mkdir -p /run/sshd
settings=$(sshd -T)
for want in 'passwordauthentication no' 'kbdinteractiveauthentication no' 'permitrootlogin no'; do
  grep -qx "$want" <<<"$settings" || { echo "sshd does not say: $want" >&2; exit 1; }
done
systemctl restart ssh

DEBIAN_FRONTEND=noninteractive apt-get install -y unattended-upgrades
cat >/etc/apt/apt.conf.d/99ssx3-lobby <<'APT'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "03:00";
APT
systemctl enable unattended-upgrades
echo "done"
REMOTE
