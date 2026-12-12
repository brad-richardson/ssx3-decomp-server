# ssx3-decomp-server

> [!WARNING]
> **Experimental and unstable.** This is a scratch space for server-side online-play experiments for [ssx3-decomp](https://github.com/andersfischernielsen/ssx3-decomp). Nothing here is supported or production-ready: protocols, formats and APIs change without notice, history may be rewritten, there are no releases and there is no public server. Don't depend on it.

Fan project, not affiliated with or endorsed by Electronic Arts.

## What it's for

The server side of online play for the SSX 3 decomp: lobby and matchmaking, an input relay ticking at 120 Hz, and experiments with hardening the race netcode. The client side lives in the decomp itself, behind a host and port setting; see [ssx3-decomp#196](https://github.com/andersfischernielsen/ssx3-decomp/issues/196) for the discussion that split the two.

## What's here

- `crates/ssx3-lobby`: the lobby server. Login, the part of the buddy service the game needs, quick-match pairing, rooms with chat and challenges, and a UDP relay that carries the race link between two paired players. It also has an optional 120 Hz state-sync service, off by default, that the decomp doesn't use.
- `crates/ssx3-lobby-proto`: the wire format the server and its tests share.
- `crates/ssx3-netbench`: a bench for the race link. A UDP proxy that adds delay, jitter, loss and cuts in front of the relay, and a runner that starts two games behind it.
- `deploy`: a Dockerfile, a service unit, cloud host files and scripts for running your own copy. See [deploy/README.md](deploy/README.md).

Everything is kept in memory. Names are throwaway, and the game's password field is accepted and ignored.

The relay forwards the game's own packets as they come. The 120 Hz input tick isn't here yet.

## Race while waiting (experimental)

The game connection's `quik KIND=DeathRace` response now includes `P1`, the
course reserved for that search. A client starting a local CPU race sends
`quik KIND=DeathRace RIDE=1` on the same connection; its existing `QMFP` choice
continues to apply. The connection must stay open during the CPU race.

If either eligible waiter is riding, the lobby sends `+fnd ID=<id> TILL=20`
to both instead of starting a session. Each client answers with
`aifl ID=<id> ACTION=accept` or `ACTION=keep`. Both must accept before the
ordinary `+ses` is sent. A decline or 20 seconds of silence sends `+kep` and
keeps both searches queued. The same pair is not offered again until one
starts a fresh search. `quik KIND=*` cancels the search and any held offer.

## Running it locally

```sh
cp crates/ssx3-lobby/lobby.example.toml lobby.toml
cargo run --release -p ssx3-lobby -- lobby.toml
```

The example config listens on 127.0.0.1 only: TCP 11000 (directory), 10901 (game), 13505 (buddy) and 8080 (health check), plus one UDP port per racing pair from 3658 up.

The decomp needs its online setting to reach it. That is still a prototype and not in the decomp's main branch; in a build that has it:

```sh
SSX3_ONLINE=127.0.0.1:11000 cargo run --profile game -p ssx3 --bin ssx3
```

Keep it local. Never point the game or this server at EA's or anyone else's servers.

## Racing over a bad network

`netbench` stands between the games and the relay and makes the network worse on purpose. The same seed always loses the same packets, so two builds can be compared on the same bad luck. In `lobby.toml`, send the games to the proxy rather than to the relay itself:

```toml
[relay]
port_start = 3958
port_end = 3958
advertise_offset = 1000
```

Then, with the lobby running:

```sh
cargo run --release -p ssx3-netbench -- race --listen 127.0.0.1:4958 --relay 127.0.0.1:3958 \
    --net typical,seed=7 --out bench/typical --a "CMD for one game" --b "CMD for the other"
```

Run it without arguments for the profiles and settings. Delay is the added round trip from one player to the other, and loss is per direction.

## Tests

```sh
cargo fmt --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
```

The fixtures in `crates/ssx3-lobby/tests/data` are my own captures of the game talking to my own test server, with addresses remapped to 192.0.2.0/24 and passwords scrubbed. They hold protocol messages only.

## No game data

This repository never contains game data, disc images, or code or assets generated from the game.

## License

MIT, see [LICENSE](LICENSE).

The lobby started out in my older [ssx3-120](https://github.com/brad-richardson/ssx3-120) repo, dual-licensed `GPL-3.0-or-later OR MIT`. It's used here under the MIT option.

The network conditioner in `ssx3-netbench` is a Rust port of the one in [DevvyDont/ssx3](https://github.com/DevvyDont/ssx3), which is released under CC0 1.0. Thank you!
