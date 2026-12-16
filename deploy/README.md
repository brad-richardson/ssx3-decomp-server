# Running your own lobby host

> [!WARNING]
> There is no public server, and this folder doesn't point at one. It's for people who want to run their own. The server is experimental and unstable (see the [main README](../README.md)), so keep it to yourself and people you know.

For playing on one machine you don't need any of this; see "Running it locally" in the main README.

## What's here

| Path | What it does |
|---|---|
| `docker/` | `Dockerfile` builds the server as a static binary or a small image. `compose.yaml` runs it in a container. |
| `systemd/` | The service that runs the binary on a Linux host as its own user, with no write access. |
| `oci/` | OpenTofu files for one small Arm host on Oracle Cloud, with its network, firewall and a spending alert. |
| `scripts/deploy-lobby.sh` | Installs or updates the server on a host over ssh, then checks that it answers. |
| `deploy.sh` | Root deploy for one release tag: download, compute the digest, verify sha256 and the provenance bundle, snapshot, install, attest, health-check, restore on failure. |
| `entry/ssx3-deploy-entry` | The SSH forced command: reads only `SSH_ORIGINAL_COMMAND` (`deploy vX.Y.Z <commit>`), takes no lock itself (`deploy.sh` takes the shared deploy lock), runs it synchronously and returns its exit code. |
| `bootstrap-host.sh` + `bootstrap-remote.sh` | One-time host install over the operator's existing ssh: explicit file list, pinned cosign, deploy user/key/sudoers (versions recorded). |
| `scripts/rollback-lobby.sh` | Goes back to the binary and config that the last deploy replaced. |
| `scripts/harden-host.sh` | Key-only ssh and automatic security updates. The `oci/` host already has this. |
| `scripts/retry-instance.sh` | Keeps trying to create the `oci/` instance when the cloud is full. It never changes or replaces one. |
| `scripts/backup-state.sh` | Copies the OpenTofu state somewhere safe. |
| `tests/` | Checks for the scripts that need no host and no cloud account. |

The server keeps everything in memory, so there is no player data to back up. A restart drops everyone.

## Settings

Nothing about a real host belongs in git. These files are ignored:

| File | Start from | Holds |
|---|---|---|
| `lobby.toml` | `crates/ssx3-lobby/lobby.example.toml` | the server's config |
| `deploy/deploy.env` | `deploy/deploy.env.example` | host, ssh login and paths for the scripts |
| `deploy/oci/terraform.tfvars` | `deploy/oci/terraform.tfvars.example` | cloud account, region and who can connect |

For a server that others can reach, set two things in `lobby.toml`: `bind = "0.0.0.0"`, and `advertise_ip` to the address players connect to.

## CI deploy through the Cloudflare Tunnel (SSH)

On Brad's Oracle host, `.github/workflows/deploy.yml` deploys on a
`v*` tag push only: it builds the static `aarch64-unknown-linux-musl`
lobby, creates a build-provenance attestation for the binary
(`actions/attest-build-provenance`), and publishes a GitHub release
with the binary, its `.sha256` and the attestation bundle
(`ssx3-lobby.sigstore.json`; releases are created, never
overwritten). The `production`-environment job installs a pinned
cloudflared (version and SHA-256 in the workflow), writes the host
key from the repository variables `DEPLOY_SSH_KNOWN_HOSTS` and
`DEPLOY_SSH_HOST_FINGERPRINT` (the workflow refuses an empty or
mismatched pin), and runs
one SSH command through the tunnel:

    ssh ssx-ssh.bradr.dev "deploy v1.2.3 <commit-sha>"

`ssx-ssh.bradr.dev` is a second hostname on the existing
remote-managed Cloudflare Tunnel, routed to `ssh://localhost:22`
and protected by a Cloudflare Access application whose only policy
is a service token (`CF_ACCESS_CLIENT_ID` /
`CF_ACCESS_CLIENT_SECRET`, presented by cloudflared). Port 22 is
not opened anywhere new: the security list keeps it home-IP-only,
and the tunnel reaches sshd on localhost.

On the host, sshd needs no configuration change at all. The
dedicated `ssx3-deploy` user (locked password, `/bin/bash` only
because sshd runs a forced command through the user's shell, home
that holds only the key slot) has exactly one key, in a root-owned
`authorized_keys`, restricted at the key itself:

    restrict,command="sudo -n /usr/local/sbin/ssx3-deploy-entry" ssh-ed25519 …

`restrict` turns off forwarding, agent, X11 and PTY for that key;
the forced command is the only thing it can run. This key-scoped
form was chosen over an sshd `Match` block because it changes no
sshd configuration for any other user, needs no sshd reload to
rotate, and travels with the key it constrains; the one sudoers
rule (`ssx3-deploy` may run only the entry, and sudo preserves
`SSH_ORIGINAL_COMMAND` for it) is the whole of the privilege.

The entry reads **only** `SSH_ORIGINAL_COMMAND`, accepts exactly
`deploy vX.Y.Z <40-hex-commit>` under the bounded tag grammar
(`^v[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$`), and nothing else — the
string is split and compared, never evaluated. It takes a root
flock (a second deploy gets an immediate non-zero "busy"), runs
`deploy/deploy.sh <tag>` synchronously with `EXPECTED_COMMIT` set,
streams the deploy log back over the SSH channel, and its exit code
is the CI job's result. `deploy.sh` then does the same work as
before: staged download, locally computed digest, cosign
verification of the shipped bundle bound to the exact tag, push
event, SLSA v1 predicate, canonical repository URL, dependency URI
and the expected commit (mandatory), an idle check that runs by
default before any live file is touched, a snapshot of
binary+unit+config under a durable pending-recovery marker,
install, attestation, exact health checks, and restore-all-three
rollback. Every invocation — SSH or a manual root run — takes the
same deploy lock first. If a deploy is killed outright, or a
restore fails after rewriting files, the next ordinary deploy
refuses until an operator runs `deploy/deploy.sh --recover-only`.
A restore that rewrote any file leaves a reload-required marker
that only a successful daemon-reload, restart and health check
clears, so a retry reloads even when the files already match. The
very first install on a host, and only that, is
`deploy/deploy.sh --fresh-install <tag>`; every destination,
including the digest-named binary, must be absent, and a failed
fresh install stops and disables the unit, removes what it
installed and checks that it is gone.

Setup order (the operator's):

1. Cloudflare first: self-hosted Access application for
   `ssx-ssh.bradr.dev`, one Service Auth policy including only the
   CI service token; keep the Client ID and Secret.
2. Run `deploy/bootstrap-host.sh` with `TARGET`,
   `DEPLOY_SSH_PUBLIC_KEY='<the CI deploy public key line>'` and
   `ADVERTISE_IP=<host public address>` (`--dry-run` prints every
   file and the whole remote script). It creates the deploy user
   and key slot, installs the entry, sudoers rule, units and config,
   pins cosign, retires the retired HTTP listener if present, and
   prints the host public key line and fingerprint.
3. GitHub: `production` secrets `CF_ACCESS_CLIENT_ID`,
   `CF_ACCESS_CLIENT_SECRET`, `DEPLOY_SSH_KEY` (private half), and
   repository variables `DEPLOY_SSH_KNOWN_HOSTS` (the printed host
   key line, name `ssx-ssh.bradr.dev`) and
   `DEPLOY_SSH_HOST_FINGERPRINT` (the printed fingerprint, verified
   against the key line once, independently, before it is set).
   Re-running bootstrap with a different `DEPLOY_SSH_PUBLIC_KEY`
   replaces the one allowed key; `REMOVE_DEPLOY_KEY=1` removes it
   explicitly; omitting it keeps the installed key untouched.
4. Last, add the tunnel route: public hostname `ssx-ssh.bradr.dev`
   → SSH `ssh://localhost:22` on the existing tunnel.

Then tag `v*` and watch the deploy job stream the host log.

Production parity is unchanged: `lobby.production.toml` keeps the
host's relay range (security list UDP 3658–4657) and state-sync on
at UDP 3657 plus legacy 3757, and carries no host address
(`ADVERTISE_IP` comes from `/etc/ssx3-lobby/deploy.env`).

Considered: the earlier HTTP listener behind the tunnel (removed:
SSH through the tunnel needs no new listening service, no JWT
library and no host-side HTTP surface at all), an sshd `Match`
ForceCommand block (above), and a signed checksum manifest
(rejected earlier: build provenance needs no long-lived key).

## With Docker

```sh
cp crates/ssx3-lobby/lobby.example.toml lobby.toml   # then edit it
docker compose -f deploy/docker/compose.yaml up -d --build
```

## On a host

You need Docker to build, Python 3.11 or newer, and an Ubuntu host with `ufw` where you log in by key and have passwordless sudo.

1. **Get a host.** Either bring your own, with `ufw` on (`ufw allow 22/tcp` before `ufw enable`, or you lock yourself out) and `deploy/scripts/harden-host.sh` run against it, or make one on Oracle Cloud. That needs an account, [OpenTofu](https://opentofu.org) and `~/.oci/config` (`oci setup bootstrap` writes it):

   ```sh
   cd deploy/oci
   cp terraform.tfvars.example terraform.tfvars   # then edit it
   tofu init
   tofu plan
   tofu apply
   cd ../..
   ```

   It prints the host's address. If it fails with "Out of host capacity", run `deploy/scripts/retry-instance.sh`. Afterwards, run `deploy/scripts/backup-state.sh`.

2. **Configure.** Write `lobby.toml` and `deploy/deploy.env` as above.

3. **Build.** For an x86 host, use `linux/amd64`:

   ```sh
   docker build -f deploy/docker/Dockerfile --platform linux/arm64 \
     --target binary --output target/deploy .
   ```

4. **Deploy.**

   ```sh
   deploy/scripts/deploy-lobby.sh --dry-run   # shows the host, ports and files
   deploy/scripts/deploy-lobby.sh
   ```

   Later updates are the same two steps. `--when-idle` waits until nobody is connected.

5. **Look after it.** `journalctl -u ssx3-lobby` has the log. `curl http://127.0.0.1:8080/statusz` on the host shows how many people are connected; that port isn't opened to the outside.

## Who can connect

On the Oracle host, only `terraform.tfvars` decides: `admin_cidrs` for ssh and `player_cidrs` for the game. Both start empty, which means nobody. Add your own address to both, then friends' addresses to `player_cidrs`. If you change ports in `lobby.toml`, change them there too.

On another host, `ufw` opens the game ports to everyone, so limit them in front of it.

The spending alert only sends an email. It doesn't stop anything.
