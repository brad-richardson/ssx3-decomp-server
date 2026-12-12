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
