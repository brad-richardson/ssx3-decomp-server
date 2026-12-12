// SPDX-License-Identifier: MIT
//! netbench: two games race each other over a made-up network.

mod conditioner;
mod proxy;

use conditioner::{Config, PROFILES};
use proxy::Proxy;
use std::collections::HashMap;
use std::io::Read;
use std::net::SocketAddr;
use std::path::Path;
use std::process::{Child, Command, ExitCode, Stdio};
use std::time::{Duration, Instant};

const USAGE: &str = "\
netbench proxy --listen IP:PORT --relay IP:PORT --net NET
netbench race  --listen IP:PORT --relay IP:PORT --net NET --out DIR --a CMD --b CMD [--limit SECONDS]

proxy stands between the games and the relay until its input ends (Ctrl-D), then prints its counts.
race does the same around two commands, which it starts together and waits for (900 seconds at
most). It leaves DIR/netbench.txt (settings, exit statuses, counts) and DIR/drops.tsv (every
datagram that did not get through), and fails if a command fails or no game packets came.

NET is a profile, settings, or both: typical   lat=40,loss=1,seed=7   typical,seed=7
  lat      added round trip, ms        loss     percent lost each way
  jit      0 to this many ms more      burst    lost this many in a row
  seed     which datagrams             reorder  percent held back behind the next one
  cut      nothing gets through for this many ms, once,
  cutat    this many seconds after the first game packet
";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::FAILURE,
        Err(why) => {
            eprintln!("netbench: {why}\n\n{USAGE}Profiles:");
            for (name, settings) in PROFILES {
                eprintln!("  {name:9} {settings}");
            }
            ExitCode::from(2)
        }
    }
}

fn run(args: &[String]) -> Result<bool, String> {
    let (what, rest) = args.split_first().ok_or("what to do?")?;
    let allowed: &[&str] = match what.as_str() {
        "proxy" => &["--listen", "--relay", "--net"],
        "race" => &[
            "--listen", "--relay", "--net", "--out", "--a", "--b", "--limit",
        ],
        _ => return Err(format!("unknown: {what}")),
    };
    let mut options = HashMap::new();
    for pair in rest.chunks(2) {
        let [key, value] = pair else {
            return Err(format!("{} needs a value", pair[0]));
        };
        if !allowed.contains(&key.as_str()) || options.insert(key.as_str(), value).is_some() {
            return Err(format!("unknown or given twice: {key}"));
        }
    }
    let get = |key: &str| options.get(key).copied().ok_or(format!("{key} is missing"));
    let address = |key: &str| -> Result<SocketAddr, String> {
        let text = get(key)?;
        text.parse().map_err(|_| format!("not an address: {text}"))
    };
    let net = get("--net")?;
    let config = Config::parse(net)?;
    let start = || {
        Proxy::start(address("--listen")?, address("--relay")?, config.clone())
            .map_err(|e| format!("the proxy did not start: {e}"))
    };
    if what == "proxy" {
        let proxy = start()?;
        eprintln!("netbench: {} with {config:?}", proxy.address());
        let _ = std::io::stdin().read_to_end(&mut Vec::new());
        print!("{}", proxy.finish().text());
        return Ok(true);
    }
    let limit = options.get("--limit").map_or(Ok(900), |s| {
        s.parse().map_err(|_| format!("not seconds: {s}"))
    })?;
    let (a, b, out) = (get("--a")?, get("--b")?, Path::new(get("--out")?));
    std::fs::create_dir_all(out).map_err(|e| format!("{}: {e}", out.display()))?;
    let proxy = start()?;
    let exits = race([a, b], Duration::from_secs(limit));
    let report = proxy.finish();
    let mut text = format!("net {net}\nconfig {config:?}\n");
    for (name, exit) in ["a", "b"].iter().zip(&exits) {
        text += &format!("exit {name} {exit}\n");
    }
    text += &report.text();
    for (file, what) in [("netbench.txt", &text), ("drops.tsv", &report.drops())] {
        std::fs::write(out.join(file), what).map_err(|e| format!("{file}: {e}"))?;
    }
    print!("{text}");
    let raced = report.ways.iter().all(|way| way[0].sent > 0);
    Ok(raced && exits.iter().all(|e| e == "0"))
}

/// Runs both commands at once. How each ended: its exit status, or why there is none.
fn race(commands: [&String; 2], limit: Duration) -> [String; 2] {
    let mut games = commands.map(|c| {
        use std::os::unix::process::CommandExt;
        // A group of its own, so that stopping it stops what it started too.
        Command::new("sh")
            .args(["-c", c])
            .stdin(Stdio::null())
            .process_group(0)
            .spawn()
    });
    let until = Instant::now() + limit;
    let mut ended = [None, None];
    while ended.iter().any(Option::is_none) {
        let late = Instant::now() >= until;
        for (game, end) in games.iter_mut().zip(&mut ended) {
            if end.is_none() {
                *end = match game {
                    Err(e) => Some(format!("not started: {e}")),
                    Ok(game) => finished(game, late),
                };
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    ended.map(Option::unwrap_or_default)
}

fn finished(game: &mut Child, late: bool) -> Option<String> {
    match game.try_wait() {
        Ok(Some(status)) => Some(match status.code() {
            Some(code) => code.to_string(),
            None => status.to_string(),
        }),
        Ok(None) if late => {
            let group = format!("-{}", game.id());
            let _ = Command::new("kill").args(["-KILL", "--", &group]).status();
            let _ = game.wait();
            Some("stopped at the time limit".to_string())
        }
        Ok(None) => None,
        Err(e) => Some(e.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_race_waits_for_both_and_tells_how_they_ended() {
        let commands = ["exit 3", "sleep 0.1"].map(String::from);
        let ends = race([&commands[0], &commands[1]], Duration::from_secs(10));
        assert_eq!(ends, ["3", "0"]);
    }

    #[test]
    fn a_race_over_the_limit_is_stopped() {
        let commands = ["sleep 30; true", "exit 0"].map(String::from);
        let from = Instant::now();
        let ends = race([&commands[0], &commands[1]], Duration::from_millis(200));
        assert_eq!(ends, ["stopped at the time limit", "0"]);
        assert!(from.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn a_race_without_game_packets_fails() {
        let out = std::env::temp_dir().join(format!("netbench-test-{}", std::process::id()));
        let args =
            "race --listen 127.0.0.1:0 --relay 127.0.0.1:9 --net lan --a true --b true --out";
        let mut args: Vec<String> = args.split(' ').map(String::from).collect();
        args.push(out.to_string_lossy().into_owned());
        assert_eq!(run(&args), Ok(false));
        let text = std::fs::read_to_string(out.join("netbench.txt")).unwrap();
        assert!(text.contains("exit a 0\nexit b 0\n"), "{text}");
        assert!(text.contains("way 0->1 game sent 0 lost 0 cut 0\n"));
        for file in ["netbench.txt", "drops.tsv"] {
            std::fs::remove_file(out.join(file)).unwrap();
        }
        std::fs::remove_dir(out).unwrap();
    }

    #[test]
    fn mistakes_are_refused() {
        let run = |text: &str| run(&text.split(' ').map(String::from).collect::<Vec<_>>());
        for bad in [
            "",
            "walk",
            "proxy --net",
            "proxy --net lan",
            "proxy --net lan --net lan",
            "proxy --out x",
            "race --net nowhere",
        ] {
            assert!(run(bad).is_err(), "{bad}");
        }
    }
}
