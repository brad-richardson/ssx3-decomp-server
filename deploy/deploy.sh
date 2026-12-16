#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Root deploy for one release tag, run synchronously by the SSH
# forced-command entry (deploy/entry/ssx3-deploy-entry) or by hand:
#
#   deploy/deploy.sh v1.2.3
#
# Order of operations, chosen so nothing live changes until every
# check has passed:
#   1. (the entry has already validated the tag and commit grammar);
#   2. recover a leftover pending snapshot, if a previous run was
#      killed before it could restore (durable marker, below);
#   3. download the release binary, its sha256 sidecar and its
#      provenance bundle; compute the digest locally; verify the
#      bundle with cosign pinned to this repo's deploy workflow at
#      the exact tag, then check the signed predicate's structured
#      fields (SLSA v1, workflow repository/ref/path, push event,
#      subject digest, and the expected source commit);
#   4. if WHEN_IDLE is set, wait for an idle lobby — before any live
#      file is touched, failing closed on an unknown status and
#      without restarting anything on a timeout;
#   5. snapshot the healthy installed binary/unit/config with modes
#      (preflight: the snapshot must be the version now running),
#      recheck idleness, arm the durable pending-recovery marker,
#      install, restart, attest and health-check; any failure
#      restores all three files and re-verifies, and only then
#      reports rolled-back.
#
# Environment:
#   CONFIG/UNIT       repo files (defaults under deploy/)
#   ADVERTISE_IP      operator value rendered into the staged config
#   EXPECTED_COMMIT   source commit the predicate must name (required
#                     unless ALLOW_LOCAL_TEST replaces verification)
#   REPO_SLUG         default brad-richardson/ssx3-decomp-server
#   RELEASE_BASE      release download base URL (test override)
#   COSIGN            default /usr/local/bin/cosign (absolute)
#   TUF_ROOT          cosign trust cache (unit sets a root-only dir)
#   STAGING_DIR       root-only staging (default /var/lib/ssx3-deploy/staging)
#   STATUS_FILE       default /var/lib/ssx3-deploy/status.json
#   WHEN_IDLE         1 waits for an idle lobby before installing
#   IDLE_WAIT_SECS    default 1200
#   SUDO              root prefix (default sudo; empty when root)
#   SYSTEMD_MODE      systemd (default) or none (test containers)
#   ALLOW_LOCAL_TEST  1 allows ATTEST_VERIFY_CMD (tests only)
#   DRY_RUN           1 prints the steps and mutates nothing at all
set -eu
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-deploy/lobby.production.toml}"
UNIT="${UNIT:-deploy/systemd/ssx3-lobby.service}"
REPO_SLUG="${REPO_SLUG:-brad-richardson/ssx3-decomp-server}"
RELEASE_BASE="${RELEASE_BASE:-https://github.com/$REPO_SLUG/releases/download}"
COSIGN="${COSIGN:-/usr/local/bin/cosign}"
STAGING_DIR="${STAGING_DIR:-/var/lib/ssx3-deploy/staging}"
STATUS_FILE="${STATUS_FILE:-/var/lib/ssx3-deploy/status.json}"
SUDO="${SUDO-sudo}"
SYSTEMD_MODE="${SYSTEMD_MODE:-systemd}"
DRY_RUN="${DRY_RUN:-0}"
SERVICE="ssx3-lobby.service"
APP_USER="ssx3-lobby"
BINARY_NAME="ssx3-lobby"
PORTS_CSV="${PORTS_CSV:-11000,10901,13505}"
TAG_RE='^v[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'
TAG=""
REQUEST_ID="manual"
DIGEST=""
COMMIT=""
MUTATED=0

step() { printf '%s\n' "$*"; }

# A dry run mutates nothing: no downloads, staging or status writes.
if [ "$DRY_RUN" -eq 1 ]; then
  step "dry run: would deploy tag ${1:-<none given>} for $REPO_SLUG"
  step "would download the three release assets, verify sha256 and provenance, snapshot the install, install, restart, attest and health-check; a failure would restore the snapshot"
  exit 0
fi

# One lock for every writer (SSH entry and manual runs alike),
# taken before anything mutates and held for the whole deploy.
mkdir -p "$(dirname "${DEPLOY_LOCK:-/var/lib/ssx3-deploy/deploy.lock}")"
exec 9>"${DEPLOY_LOCK:-/var/lib/ssx3-deploy/deploy.lock}"
if ! flock -n 9; then
  echo "deploy.sh: another deploy is already running" >&2
  exit 75
fi

write_status() {
  local state="$1"
  mkdir -p "$(dirname "$STATUS_FILE")"
  python3 - "$STATUS_FILE.tmp" "$REQUEST_ID" "$TAG" "$state" "$DIGEST" "$COMMIT" <<'PY'
import json, sys, time
path, req, tag, state, digest, commit = sys.argv[1:7]
with open(path, "w") as f:
    json.dump({"request_id": req, "tag": tag, "state": state,
               "digest": digest or None, "commit": commit or None,
               "updated_at": int(time.time())}, f)
    f.write("\n")
PY
  mv "$STATUS_FILE.tmp" "$STATUS_FILE"
  chmod 0644 "$STATUS_FILE"
}

DEPLOY_MODE="deploy"
case "${1:-}" in
  --fresh-install) DEPLOY_MODE="fresh"; shift ;;
  --recover-only) DEPLOY_MODE="recover" ;;
esac
TAG="${1:-}"
REQUEST_ID="${EXPECTED_COMMIT:-manual}"
if [ "$DEPLOY_MODE" = "fresh" ] && [ -z "$TAG" ]; then
  echo "usage: deploy.sh --fresh-install <tag>" >&2
  exit 2
fi
if [ "$DEPLOY_MODE" != "recover" ] && ! [[ "$TAG" =~ $TAG_RE ]]; then
  echo "usage: deploy.sh <tag matching ^v[0-9]{1,3}.[0-9]{1,3}.[0-9]{1,3}$>" >&2
  exit 2
fi

for f in "$CONFIG" "$UNIT"; do
  if [ ! -f "$f" ] || [ -L "$f" ]; then
    echo "missing or linked input: $f" >&2
    exit 2
  fi
done

download() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --max-time 300 --max-filesize 67108864 -o "$2" "$1"
  else
    wget -q -O "$2" "$1"
  fi
}

sudo_run() {
  step "run ($SUDO): $*"
  # shellcheck disable=SC2086
  $SUDO "$@"
}

verify_running() {
  # $1 = expected binary sha256. Checks pid and running hash, config
  # readable as the service user, TCP listeners, one complete framed
  # @dir reply whose ADDR and PORT exactly match the installed
  # config, /healthz, the state-sync UDP listeners owned by the
  # lobby, and then pid and hash once more after the probes.
  local expected="$1"
  python3 - "$expected" "$SYSTEMD_MODE" "$PORTS_CSV" <<'PY'
import hashlib, socket, subprocess, sys, time, urllib.request
expected, mode, ports_csv = sys.argv[1], sys.argv[2], sys.argv[3]
ports = [int(p) for p in ports_csv.split(",")]

def pid_and_hash():
    if mode == "none":
        pid = int(open("/tmp/ssx3-lobby.pid").read().strip())
    else:
        out = subprocess.run(["systemctl", "show", "ssx3-lobby.service",
                              "--property=MainPID", "--value"],
                             capture_output=True, text=True).stdout.strip()
        pid = int(out)
    if pid <= 0:
        raise RuntimeError("no main pid")
    with open(f"/proc/{pid}/exe", "rb") as f:
        return pid, hashlib.file_digest(f, "sha256").hexdigest()

def recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("short frame")
        buf += chunk
    return buf

def fail(msg):
    raise RuntimeError(msg)

last = None
for _ in range(12):
    try:
        pid, digest = pid_and_hash()
        if digest != expected:
            fail(f"running hash {digest} != {expected}")
        if mode != "none":
            active = subprocess.run(["systemctl", "is-active", "--quiet",
                                     "ssx3-lobby.service"])
            if active.returncode != 0:
                fail("unit not active")
        readable = subprocess.run(["sudo", "-u", "ssx3-lobby", "test", "-r",
                                   "/etc/ssx3-lobby/lobby.toml"])
        if readable.returncode != 0:
            fail("config not readable as ssx3-lobby")
        config = open("/etc/ssx3-lobby/lobby.toml").read()
        advertise = None
        for line in config.splitlines():
            if line.startswith("advertise_ip"):
                advertise = line.split("=", 1)[1].strip().strip('"')
        if not advertise or advertise == "0.0.0.0":
            fail("advertise_ip not set in the installed config")
        socks = [socket.create_connection(("127.0.0.1", p), timeout=5)
                 for p in ports]
        s = socks[0]
        body = b"PROD=SSX-PS2-2004\nLANG=en\nSLUS=SLUS_20772\n\x00"
        s.sendall(b"@dir" + bytes(4) + (12 + len(body)).to_bytes(4, "big") + body)
        header = recv_exact(s, 12)
        total = int.from_bytes(header[8:12], "big")
        if not 12 < total <= 65536:
            fail(f"bad frame length {total}")
        reply = header + recv_exact(s, total - 12)
        if reply[:4] != b"@dir":
            fail(f"bad frame type {reply[:4]!r}")
        fields = {}
        for line in reply[12:].decode("utf-8", "replace").replace("\x00", "").splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                fields[k.strip()] = v.strip()
        if fields.get("ADDR") != advertise:
            fail("@dir ADDR does not match the installed advertise address")
        if fields.get("PORT") != str(ports[1]):
            fail("@dir PORT does not match the game port")
        for sock in socks:
            sock.close()
        with urllib.request.urlopen("http://127.0.0.1:8080/healthz", timeout=5) as r:
            if r.status != 200:
                fail("healthz not 200")
        udp = subprocess.run(["ss", "-ulnp"], capture_output=True, text=True).stdout
        for port in (3657, 3757):
            lines = [ln for ln in udp.splitlines() if f":{port} " in ln]
            if not lines:
                fail(f"no UDP listener on {port}")
            if not any(f"pid={pid}," in ln or f"pid={pid})" in ln for ln in lines):
                fail(f"UDP {port} is not owned by the verified lobby pid")
        pid2, digest2 = pid_and_hash()
        if (pid2, digest2) != (pid, digest):
            fail("pid or hash changed during the probes")
        print(f"verified: pid {pid} running {digest}")
        sys.exit(0)
    except Exception as e:
        last = e
        time.sleep(5)
sys.exit(f"FAIL: {last}")
PY
}

SNAP_DIR="$STAGING_DIR/snapshot"
PENDING_MARKER="$STAGING_DIR/pending-recovery"
# Set before a restore rewrites any live file and cleared only after a
# successful daemon-reload + restart + verification. Disk matching the
# snapshot does not prove the process loaded those files (a same-binary
# config change is invisible to the probes), so while this exists every
# retry must reload and restart, and ordinary deploys refuse.
RELOAD_MARKER="$STAGING_DIR/reload-required"

snapshot_install() {
  if [ "$DEPLOY_MODE" = "fresh" ]; then
    # Fresh means confirmed absent: every destination (any type,
    # dangling links included) and the unit itself must be provably
    # not there. Anything else is not a fresh host, and overwriting
    # it would have no snapshot.
    local dest
    for dest in /usr/local/bin/ssx3-lobby "/usr/local/bin/ssx3-lobby.$DIGEST" \
      /etc/systemd/system/ssx3-lobby.service /etc/ssx3-lobby/lobby.toml; do
      if [ -e "$dest" ] || [ -L "$dest" ]; then
        echo "--fresh-install refuses: $dest already exists" >&2
        return 1
      fi
    done
    if [ "$SYSTEMD_MODE" != "none" ]; then
      if systemctl cat ssx3-lobby.service >/dev/null 2>&1; then
        echo "--fresh-install refuses: ssx3-lobby.service already exists" >&2
        return 1
      fi
      local load_state
      load_state=$(systemctl show ssx3-lobby.service --property=LoadState --value 2>/dev/null || echo unknown)
      if [ "$load_state" != "not-found" ]; then
        echo "--fresh-install refuses: unit load state is $load_state, not confirmed absent" >&2
        return 1
      fi
    fi
    step "fresh installation: all destinations confirmed absent, no baseline to snapshot"
    return 0
  fi
  # A production deploy requires a complete baseline; a partial one
  # is an operator problem, not something to snapshot over.
  local missing=""
  [ -e /usr/local/bin/ssx3-lobby ] || missing="$missing binary"
  [ -f /etc/systemd/system/ssx3-lobby.service ] || missing="$missing unit"
  [ -f /etc/ssx3-lobby/lobby.toml ] || missing="$missing config"
  if [ -n "$missing" ]; then
    echo "incomplete production baseline (missing:$missing); an operator must restore the missing files, or clear every destination before --fresh-install (which requires confirmed absence)" >&2
    return 1
  fi
  # Preflight: the snapshot must be the version that is running
  # healthily right now, not whatever happens to be on disk.
  local running_hash=""
  if [ "$SYSTEMD_MODE" = "none" ]; then
    if [ -f /tmp/ssx3-lobby.pid ]; then
      running_hash=$(sha256sum "/proc/$(cat /tmp/ssx3-lobby.pid)/exe" | awk '{print $1}')
    fi
  else
    local pid
    pid=$(systemctl show "$SERVICE" --property=MainPID --value 2>/dev/null || echo 0)
    if [ "${pid:-0}" -gt 0 ] && [ -e "/proc/$pid/exe" ]; then
      running_hash=$(sha256sum "/proc/$pid/exe" | awk '{print $1}')
    fi
  fi
  local new_dir="$STAGING_DIR/snapshot.new"
  rm -rf "$new_dir"
  mkdir -p "$new_dir"
  chmod 0700 "$new_dir"
  : > "$new_dir/manifest"
  if [ -e /usr/local/bin/ssx3-lobby ]; then
    cp -p "$(readlink -f /usr/local/bin/ssx3-lobby)" "$new_dir/binary"
    stat -c 'binary %a' "$(readlink -f /usr/local/bin/ssx3-lobby)" >> "$new_dir/manifest"
  else
    echo "binary absent" >> "$new_dir/manifest"
  fi
  if [ -f /etc/systemd/system/ssx3-lobby.service ]; then
    cp -p /etc/systemd/system/ssx3-lobby.service "$new_dir/unit"
    stat -c 'unit %a' /etc/systemd/system/ssx3-lobby.service >> "$new_dir/manifest"
  else
    echo "unit absent" >> "$new_dir/manifest"
  fi
  if [ -f /etc/ssx3-lobby/lobby.toml ]; then
    cp -p /etc/ssx3-lobby/lobby.toml "$new_dir/config"
    stat -c 'config %a' /etc/ssx3-lobby/lobby.toml >> "$new_dir/manifest"
  else
    echo "config absent" >> "$new_dir/manifest"
  fi
  if [ -z "$running_hash" ]; then
    echo "preflight: no running lobby pid to snapshot against; refusing to deploy (a stopped or absent lobby is a fresh-install or operator case)" >&2
    return 1
  fi
  local snap_hash=""
  snap_hash=$(sha256sum "$new_dir/binary" | awk '{print $1}')
  if [ "$snap_hash" != "$running_hash" ]; then
    echo "preflight: snapshot binary is not the running healthy binary; refusing to deploy" >&2
    return 1
  fi
  verify_running "$running_hash" >/dev/null || {
    echo "preflight: the running version is not healthy; refusing to deploy" >&2
    return 1
  }
  rm -rf "$STAGING_DIR/snapshot.prev"
  if [ -d "$SNAP_DIR" ]; then mv "$SNAP_DIR" "$STAGING_DIR/snapshot.prev"; fi
  mv "$new_dir" "$SNAP_DIR"
  # The pending marker is armed by the caller, after the final idle
  # recheck: recovery state must not exist for a deploy that has not
  # yet passed its last pre-mutation check.
}

verify_files_match_snapshot() {
  # Every restored file must equal the snapshot, mode included.
  local bin_hash snap_bin
  snap_bin=$(sha256sum "$SNAP_DIR/binary" | awk '{print $1}')
  bin_hash=$(sha256sum "$(readlink -f /usr/local/bin/ssx3-lobby)" | awk '{print $1}')
  [ "$bin_hash" = "$snap_bin" ] || { echo "binary does not match the snapshot" >&2; return 1; }
  cmp -s /etc/systemd/system/ssx3-lobby.service "$SNAP_DIR/unit" || { echo "unit does not match the snapshot" >&2; return 1; }
  cmp -s /etc/ssx3-lobby/lobby.toml "$SNAP_DIR/config" || { echo "config does not match the snapshot" >&2; return 1; }
  [ "$(stat -c %a "$(readlink -f /usr/local/bin/ssx3-lobby)")" = "$(awk '/^binary /{print $2}' "$SNAP_DIR/manifest")" ] || { echo "binary mode differs" >&2; return 1; }
  [ "$(stat -c %a /etc/systemd/system/ssx3-lobby.service)" = "$(awk '/^unit /{print $2}' "$SNAP_DIR/manifest")" ] || { echo "unit mode differs" >&2; return 1; }
  [ "$(stat -c %a /etc/ssx3-lobby/lobby.toml)" = "$(awk '/^config /{print $2}' "$SNAP_DIR/manifest")" ] || { echo "config mode differs" >&2; return 1; }
}

restore_files_only() {
  # Files + modes from the snapshot, no daemon reload, no restart.
  grep -q '^binary ' "$SNAP_DIR/manifest" || return 1
  grep -q '^unit ' "$SNAP_DIR/manifest" || return 1
  grep -q '^config ' "$SNAP_DIR/manifest" || return 1
  local bin_mode unit_mode cfg_mode prev_hash
  bin_mode=$(awk '/^binary /{print $2}' "$SNAP_DIR/manifest")
  unit_mode=$(awk '/^unit /{print $2}' "$SNAP_DIR/manifest")
  cfg_mode=$(awk '/^config /{print $2}' "$SNAP_DIR/manifest")
  prev_hash=$(sha256sum "$SNAP_DIR/binary" | awk '{print $1}')
  install -m "$bin_mode" "$SNAP_DIR/binary" "/usr/local/bin/ssx3-lobby.$prev_hash" || return 1
  ln -sfn "/usr/local/bin/ssx3-lobby.$prev_hash" /usr/local/bin/ssx3-lobby || return 1
  install -m "$unit_mode" "$SNAP_DIR/unit" /etc/systemd/system/ssx3-lobby.service || return 1
  install -m "$cfg_mode" -o root -g "$APP_USER" "$SNAP_DIR/config" /etc/ssx3-lobby/lobby.toml || return 1
  verify_files_match_snapshot || return 1
}

restore_and_verify() {
  # Restores all three snapshot files, checking every single step.
  # Prints the restored binary hash on success; fails otherwise.
  local prev_hash matched_before=0
  prev_hash=$(sha256sum "$SNAP_DIR/binary" | awk '{print $1}')
  # Restart may be skipped only when disk already matched the
  # snapshot before we touched it AND no earlier attempt left a
  # reload owed: a process can be running the right binary with a
  # unit or config that differs from disk, and only a reload and
  # restart reconcile the loaded state with the files.
  if verify_files_match_snapshot >/dev/null 2>&1; then matched_before=1; fi
  if [ "$matched_before" -ne 1 ]; then
    # Durable before the first live file changes, so a failed reload
    # or restart (or a kill) leaves the debt recorded for the retry.
    printf 'reload required since %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RELOAD_MARKER" || return 1
    chmod 0600 "$RELOAD_MARKER" || return 1
    sync "$RELOAD_MARKER" 2>/dev/null || sync
  fi
  restore_files_only || return 1
  if [ "$matched_before" -eq 1 ] && [ ! -e "$RELOAD_MARKER" ] \
    && verify_running "$prev_hash" >/dev/null 2>&1; then
    printf '%s\n' "$prev_hash"
    return 0
  fi
  if [ "$SYSTEMD_MODE" = "none" ]; then
    if [ -f /tmp/ssx3-lobby.pid ]; then kill "$(cat /tmp/ssx3-lobby.pid)" 2>/dev/null || true; sleep 1; fi
    nohup /usr/local/bin/ssx3-lobby /etc/ssx3-lobby/lobby.toml >/tmp/ssx3-lobby.log 2>&1 &
    echo $! > /tmp/ssx3-lobby.pid
  else
    systemctl daemon-reload || return 1
    systemctl restart ssx3-lobby.service || return 1
  fi
  sleep 3
  verify_running "$prev_hash" || return 1
  rm -f "$RELOAD_MARKER" || return 1
  printf '%s\n' "$prev_hash"
}

remove_fresh_install() {
  # Every path below was confirmed absent before this run installed
  # anything (snapshot_install, fresh mode, under the deploy lock), so
  # whatever is there now is this run's partial install. Stops and
  # disables the unit first, checks every step, and proves absence.
  local rc=0 dest
  if [ "$SYSTEMD_MODE" = "none" ]; then
    if [ -f /tmp/ssx3-lobby.pid ]; then kill "$(cat /tmp/ssx3-lobby.pid)" 2>/dev/null || true; fi
  elif [ -e /etc/systemd/system/ssx3-lobby.service ]; then
    systemctl stop "$SERVICE" || { echo "fresh cleanup: stop failed" >&2; rc=1; }
    systemctl disable "$SERVICE" || { echo "fresh cleanup: disable failed" >&2; rc=1; }
  fi
  for dest in /usr/local/bin/ssx3-lobby "/usr/local/bin/ssx3-lobby.$DIGEST" \
    /etc/systemd/system/ssx3-lobby.service /etc/ssx3-lobby/lobby.toml; do
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      rm -f "$dest" || { echo "fresh cleanup: cannot remove $dest" >&2; rc=1; }
    fi
    if [ -e "$dest" ] || [ -L "$dest" ]; then
      echo "fresh cleanup: $dest still present" >&2
      rc=1
    fi
  done
  if [ "$SYSTEMD_MODE" != "none" ]; then
    systemctl daemon-reload || { echo "fresh cleanup: daemon-reload failed" >&2; rc=1; }
    if [ -e /etc/systemd/system/multi-user.target.wants/ssx3-lobby.service ] \
      || [ -L /etc/systemd/system/multi-user.target.wants/ssx3-lobby.service ]; then
      echo "fresh cleanup: unit still enabled" >&2
      rc=1
    fi
    if systemctl is-active --quiet "$SERVICE"; then
      echo "fresh cleanup: unit still active" >&2
      rc=1
    fi
  fi
  return "$rc"
}

check_recovery_markers() {
  # Ordinary invocations only. Returns 0 to proceed; otherwise prints
  # why and returns 1 (the caller records failed-recovery and stops).
  # A marker without its snapshot stops deployment outright.
  if [ -e "$RELOAD_MARKER" ]; then
    echo "a previous restore still owes a daemon-reload and restart; refusing on an ordinary invocation - run deploy.sh --recover-only" >&2
    return 1
  fi
  if [ -f "$PENDING_MARKER" ] && [ ! -d "$SNAP_DIR" ]; then
    echo "pending-recovery marker has no snapshot; refusing to deploy" >&2
    return 1
  fi
  if [ -f "$PENDING_MARKER" ] && [ -d "$SNAP_DIR" ]; then
    # Ordinary invocations never restart because of a marker, and the
    # marker is cleared only when disk and process agree with the
    # snapshot: all three files match it AND the snapshot binary is
    # running healthily. A healthy old process can hide a half-swapped
    # disk (new binary linked, old binary running); that is recovery,
    # not stale bookkeeping.
    local snap_hash
    snap_hash=$(sha256sum "$SNAP_DIR/binary" | awk '{print $1}')
    if ! verify_files_match_snapshot >/dev/null 2>&1; then
      echo "pending recovery: installed files differ from the snapshot; refusing on an ordinary invocation - run deploy.sh --recover-only" >&2
      return 1
    elif verify_running "$snap_hash" >/dev/null 2>&1; then
      rm -f "$PENDING_MARKER" || return 1
      step "pending marker was stale: files match the snapshot and it is running healthily (no restart)"
    else
      echo "a pending recovery needs a restart; refusing on an ordinary invocation - run deploy.sh --recover-only" >&2
      return 1
    fi
  fi
  return 0
}

recover() {
  local status=$?
  trap - EXIT INT TERM
  if [ "$status" -ne 0 ] && [ "$MUTATED" -eq 1 ] && [ "$DEPLOY_MODE" = "fresh" ]; then
    # Fresh destinations were confirmed absent at the start, so
    # anything now at those paths is this run's partial install:
    # remove it rather than leaving a partial baseline behind.
    if remove_fresh_install; then
      write_status failed
      step "FAIL (exit $status): fresh installation failed; partial install removed and absence verified"
    else
      write_status failed-recovery
      step "FAIL (exit $status): fresh installation failed AND its cleanup failed; host needs manual cleanup (see deploy/README.md)"
    fi
  elif [ "$status" -ne 0 ] && [ "$MUTATED" -eq 1 ]; then
    step "FAIL (exit $status): restoring the snapshot"
    if restore_and_verify > "$STAGING_DIR/restored-hash.txt" 2>"$STAGING_DIR/restore.log"; then
      rm -f "$PENDING_MARKER"
      write_status rolled-back
      step "rolled back and verified: $(cat "$STAGING_DIR/restored-hash.txt")"
    else
      cat "$STAGING_DIR/restore.log" >&2 || true
      write_status failed-recovery
      step "RECOVERY FAILED (pending marker kept): host needs manual recovery (see deploy/README.md)"
    fi
  elif [ "$status" -ne 0 ]; then
    write_status failed
  fi
  exit "$status"
}
trap recover EXIT INT TERM

# Recovery-only mode: restore a pending snapshot and stop, without
# any new release.
if [ "$DEPLOY_MODE" = "recover" ]; then
  TAG="recovery"
  if [ ! -f "$PENDING_MARKER" ] && [ ! -e "$RELOAD_MARKER" ]; then
    echo "no pending recovery"
    trap - EXIT INT TERM
    exit 0
  fi
  if [ ! -d "$SNAP_DIR" ]; then
    echo "recovery state has no snapshot; host needs manual recovery" >&2
    write_status failed-recovery
    trap - EXIT INT TERM
    exit 1
  fi
  if restore_and_verify > "$STAGING_DIR/restored-hash.txt" 2>"$STAGING_DIR/restore.log"; then
    rm -f "$PENDING_MARKER"
    write_status rolled-back
    step "recovered: $(cat "$STAGING_DIR/restored-hash.txt")"
    trap - EXIT INT TERM
    exit 0
  fi
  cat "$STAGING_DIR/restore.log" >&2 || true
  write_status failed-recovery
  trap - EXIT INT TERM
  exit 1
fi

# A previous run killed mid-deploy leaves the durable markers behind.
if ! check_recovery_markers; then
  write_status failed-recovery
  trap - EXIT INT TERM
  exit 1
fi

write_status deploying
step "deploy ssx3-lobby $TAG (request $REQUEST_ID)"

step "1. download release $TAG and verify it in root-only staging"
mkdir -p "$STAGING_DIR/work"
chmod 0700 "$STAGING_DIR" "$STAGING_DIR/work"
BINARY="$STAGING_DIR/work/ssx3-lobby"
download "$RELEASE_BASE/$TAG/$BINARY_NAME" "$BINARY"
download "$RELEASE_BASE/$TAG/$BINARY_NAME.sha256" "$STAGING_DIR/work/$BINARY_NAME.sha256"
download "$RELEASE_BASE/$TAG/$BINARY_NAME.sigstore.json" "$STAGING_DIR/work/bundle.json"
[ -f "$BINARY" ] && [ ! -L "$BINARY" ] || { echo "binary is not a regular file" >&2; exit 1; }
DIGEST=$(sha256sum "$BINARY" | awk '{print $1}')
python3 - "$STAGING_DIR/work/$BINARY_NAME.sha256" "$DIGEST" <<'PY'
import sys
sidecar = open(sys.argv[1]).read()
if sidecar != f"{sys.argv[2]}  ssx3-lobby\n":
    sys.exit("sidecar does not name the computed digest")
PY
step "sha256 (computed locally) ok: $DIGEST"
if [ -z "${EXPECTED_COMMIT:-}" ]; then
  echo "EXPECTED_COMMIT is mandatory (the entry supplies the pushed commit)" >&2
  exit 2
fi
"$COSIGN" verify-blob-attestation "$BINARY" \
  --bundle "$STAGING_DIR/work/bundle.json" --new-bundle-format \
  --type slsaprovenance1 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-identity "https://github.com/$REPO_SLUG/.github/workflows/deploy.yml@refs/tags/$TAG"
COMMIT=$(python3 deploy/entry/verify_provenance.py "$STAGING_DIR/work/bundle.json" "$DIGEST" "$TAG" "$REPO_SLUG" "$EXPECTED_COMMIT")
step "provenance verified: digest $DIGEST commit $COMMIT"
write_status deploying

step "2. stage the config (operator advertise address)"
STAGED_CONFIG="$STAGING_DIR/work/lobby.toml"
cp "$CONFIG" "$STAGED_CONFIG"
python3 - "$STAGED_CONFIG" "${ADVERTISE_IP:-}" <<'PY'
import re, sys
path, advertise = sys.argv[1], sys.argv[2]
text = open(path).read()
if advertise:
    text, n = re.subn(r'(?m)^advertise_ip = ".*"$',
                      f'advertise_ip = "{advertise}"', text)
    if n != 1:
        sys.exit("advertise_ip line not found in the config")
    open(path, "w").write(text)
current = re.search(r'(?m)^advertise_ip = "(.*)"$', text).group(1)
if current in ("", "0.0.0.0"):
    sys.exit("advertise_ip is unset: the operator must supply ADVERTISE_IP")
PY

step "3. create dedicated user $APP_USER (idempotent)"
# shellcheck disable=SC2086
$SUDO sh -c "id $APP_USER || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin $APP_USER"

step "4. idle check (before any live file is touched)"
if [ "${WHEN_IDLE:-1}" = 1 ]; then
  if python3 - "${IDLE_WAIT_SECS:-1200}" "$SYSTEMD_MODE" <<'PYEOF'
import json, subprocess, sys, time, urllib.error, urllib.request
deadline = time.time() + int(sys.argv[1])
mode = sys.argv[2]
def service_state():
    out = subprocess.run(["systemctl", "is-active", "ssx3-lobby.service"],
                         capture_output=True, text=True)
    return out.stdout.strip(), out.returncode

active = True
if mode != "none":
    state, rc = service_state()
    if state == "inactive" and rc != 0:
        active = False  # positively stopped: nothing to wait for
    elif state != "active":
        sys.exit(f"idle check failed: lobby service state is {state!r} (failing closed)")
while time.time() < deadline:
    if not active:
        sys.exit(0)  # nothing running: nothing to wait for
    try:
        with urllib.request.urlopen("http://127.0.0.1:8080/statusz", timeout=5) as r:
            if r.status != 200:
                sys.exit("idle check failed: /statusz is not 200 (failing closed)")
            status = json.load(r)
    except SystemExit:
        raise
    except urllib.error.HTTPError as e:
        if e.code == 429:
            # The lobby rate-limits this endpoint; a 429 proves it is
            # up but tells us nothing about idleness, so keep waiting
            # rather than failing closed on a healthy service.
            time.sleep(15)
            continue
        sys.exit(f"idle check failed: /statusz returned {e.code} (failing closed)")
    except Exception as e:
        sys.exit(f"idle check failed: cannot read /statusz ({e}); failing closed")
    if not isinstance(status, dict) or "idle" not in status:
        sys.exit("idle check failed: /statusz has no idle field (failing closed)")
    if status.get("idle") is True:
        sys.exit(0)
    time.sleep(15)
sys.exit("idle-timeout")
PYEOF
  then
    step "lobby is idle"
  else
    echo "not deploying: the lobby did not become idle in time (no files touched, no restart)" >&2
    write_status failed
    trap - EXIT INT TERM
    exit 1
  fi
fi

step "5. snapshot the healthy install and arm the pending marker"
snapshot_install

if [ "${WHEN_IDLE:-1}" = 1 ] && [ "$DEPLOY_MODE" != "fresh" ]; then
  step "6. idle recheck (immediately before mutation)"
  python3 - "$SYSTEMD_MODE" <<'PYEOF'
import json, subprocess, sys, time, urllib.error, urllib.request
mode = sys.argv[1]
if mode != "none":
    out = subprocess.run(["systemctl", "is-active", "ssx3-lobby.service"],
                         capture_output=True, text=True)
    if out.stdout.strip() == "inactive":
        sys.exit(0)
    if out.stdout.strip() != "active":
        sys.exit("idle recheck failed: unknown service state (failing closed)")
# The lobby rate-limits /healthz and /statusz together at one
# request per second per IP, and the snapshot preflight just used
# that budget. A 429 here is not evidence about idleness: retry it
# within a bounded deadline and require a fresh 200 whose idle is
# the literal JSON true before anything mutates.
deadline = time.time() + 90
while True:
    try:
        with urllib.request.urlopen("http://127.0.0.1:8080/statusz", timeout=5) as r:
            if r.status != 200:
                sys.exit("idle recheck failed: /statusz is not 200 (failing closed)")
            status = json.load(r)
        break
    except SystemExit:
        raise
    except urllib.error.HTTPError as e:
        if e.code == 429 and time.time() < deadline:
            time.sleep(2)
            continue
        sys.exit(f"idle recheck failed: /statusz returned {e.code} (failing closed)")
    except Exception as e:
        sys.exit(f"idle recheck failed: cannot read /statusz ({e}); failing closed")
if not isinstance(status, dict) or status.get("idle") is not True:
    sys.exit("idle recheck failed: lobby is not idle (no files touched yet beyond the snapshot)")
PYEOF
fi

# Last pre-mutation step passed: arm the durable recovery marker.
if [ "$DEPLOY_MODE" != "fresh" ]; then
  printf 'tag=%s\n' "$TAG" > "$PENDING_MARKER"
  chmod 0600 "$PENDING_MARKER"
fi

step "7. install binary, unit and config (install only the verified bytes)"
cp "$BINARY" "$STAGING_DIR/work/install-binary"
cp "$UNIT" "$STAGING_DIR/work/install-unit"
MUTATED=1
sudo_run install -m 0755 "$STAGING_DIR/work/install-binary" "/usr/local/bin/ssx3-lobby.$DIGEST"
sudo_run ln -sfn "/usr/local/bin/ssx3-lobby.$DIGEST" /usr/local/bin/ssx3-lobby
sudo_run mkdir -p /etc/systemd/system
sudo_run install -m 0644 "$STAGING_DIR/work/install-unit" /etc/systemd/system/ssx3-lobby.service
sudo_run mkdir -p /etc/ssx3-lobby
sudo_run install -m 0640 -o root -g "$APP_USER" "$STAGED_CONFIG" /etc/ssx3-lobby/lobby.toml

step "8. restart the lobby ($SYSTEMD_MODE mode)"
if [ "$SYSTEMD_MODE" = "none" ]; then
  # shellcheck disable=SC2086,SC2016
  $SUDO sh -c 'if [ -f /tmp/ssx3-lobby.pid ]; then kill "$(cat /tmp/ssx3-lobby.pid)" 2>/dev/null || true; sleep 1; fi; nohup /usr/local/bin/ssx3-lobby /etc/ssx3-lobby/lobby.toml >/tmp/ssx3-lobby.log 2>&1 & echo $! > /tmp/ssx3-lobby.pid'
else
  sudo_run systemctl daemon-reload
  sudo_run systemctl enable "$SERVICE"
  sudo_run systemctl restart "$SERVICE"
fi

step "9. attest the running hash and health-check"
sleep 3
verify_running "$DIGEST"

# Recovery state is cleared only when the disk agrees with what is
# running: all three installed files must equal the new release.
if [ "$DEPLOY_MODE" != "fresh" ]; then
  new_bin_hash=$(sha256sum "$(readlink -f /usr/local/bin/ssx3-lobby)" | awk '{print $1}')
  if [ "$new_bin_hash" != "$DIGEST" ] \
    || ! cmp -s /etc/systemd/system/ssx3-lobby.service "$STAGING_DIR/work/install-unit" \
    || ! cmp -s /etc/ssx3-lobby/lobby.toml "$STAGED_CONFIG"; then
    echo "installed files do not all match the new release; keeping the pending marker for recovery" >&2
    exit 1
  fi
fi

trap - EXIT INT TERM
rm -f "$PENDING_MARKER"
write_status succeeded
step "done."
