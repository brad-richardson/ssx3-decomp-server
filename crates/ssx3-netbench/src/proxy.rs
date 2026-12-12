// SPDX-License-Identifier: MIT
//! The proxy between two games and the relay.
//!
//! Both games reach the relay through here. What a game sends is conditioned on its way in;
//! what the relay sends back passes straight through. So the link from one player to the other
//! is conditioned exactly once, and its settings are player to player.

use crate::conditioner::{Config, Fate, Queue, Stream};
use std::io;
use std::net::{SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering::Relaxed};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{spawn, JoinHandle};
use std::time::{Duration, Instant};

/// How the race link enrols with the relay: this, the role (`0` or `1`) and a token.
const REGISTER: &[u8] = b"SSX3RLY2";
const REGISTER_LEN: usize = REGISTER.len() + 1 + 32;
/// The threads look this often whether to stop.
const CHECK: Duration = Duration::from_millis(50);

/// A datagram due this soon is waited for without sleeping.
const SPIN: Duration = Duration::from_micros(500);

/// The kinds of datagram, each with a stream of its own.
pub const KINDS: [&str; 3] = ["game", "keepalive", "setup"];
const GAME: usize = 0;

fn kind(datagram: &[u8]) -> usize {
    match datagram.get(..4) {
        Some(b"O5PK") => GAME,
        Some(b"O5KA") => 1,
        _ => 2,
    }
}

/// What happened to one kind of datagram one way. Datagrams are numbered from 0.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Count {
    pub sent: u32,
    pub lost: Vec<u32>,
    /// Stopped by the cut.
    pub cut: Vec<u32>,
}

#[derive(Clone, Debug, Default)]
pub struct Report {
    /// By the sender's role, then by kind.
    pub ways: [[Count; KINDS.len()]; 2],
    /// How long after its due time each datagram left, in microseconds.
    pub late_us: Vec<u32>,
    /// From no known game, or over the queue's limit.
    pub refused: u32,
}

impl Report {
    /// One line per way and kind, then how punctual the proxy was.
    pub fn text(&self) -> String {
        let mut out = String::new();
        for (role, kinds) in self.ways.iter().enumerate() {
            for (kind, c) in KINDS.iter().zip(kinds) {
                out += &format!(
                    "way {role}->{} {kind} sent {} lost {} cut {}\n",
                    1 - role,
                    c.sent,
                    c.lost.len(),
                    c.cut.len()
                );
            }
        }
        let mut late = self.late_us.clone();
        late.sort_unstable();
        let at = |p: usize| late.get(late.len().saturating_sub(1) * p / 100);
        let [p50, p99, most] = [50, 99, 100].map(|p| at(p).copied().unwrap_or(0));
        out + &format!(
            "late_us p50 {p50} p99 {p99} most {most}\nrefused {}\n",
            self.refused
        )
    }

    /// Every datagram that did not get through: way, kind, number, why.
    pub fn drops(&self) -> String {
        let mut out = String::new();
        for (role, kinds) in self.ways.iter().enumerate() {
            for (kind, c) in KINDS.iter().zip(kinds) {
                for (why, list) in [("lost", &c.lost), ("cut", &c.cut)] {
                    for n in list {
                        out += &format!("{role}->{}\t{kind}\t{n}\t{why}\n", 1 - role);
                    }
                }
            }
        }
        out
    }
}

/// One game, known by the role it enrolled with.
struct Game {
    address: SocketAddr,
    /// Its own socket to the relay, which tells the two games apart by address.
    relay: Arc<UdpSocket>,
    streams: Vec<Stream>,
    gone: Arc<AtomicBool>,
}

type Waiting = (Mutex<Queue<(Arc<UdpSocket>, Vec<u8>)>>, Condvar);

pub struct Proxy {
    address: SocketAddr,
    stop: Arc<AtomicBool>,
    listener: JoinHandle<Report>,
    sender: JoinHandle<Vec<u32>>,
}

impl Proxy {
    pub fn start(listen: SocketAddr, relay: SocketAddr, config: Config) -> io::Result<Proxy> {
        let socket = Arc::new(UdpSocket::bind(listen)?);
        socket.set_read_timeout(Some(CHECK))?;
        let address = socket.local_addr()?;
        let stop = Arc::new(AtomicBool::new(false));
        let waiting: Arc<Waiting> = Arc::default();
        let sender = spawn({
            let (stop, waiting) = (stop.clone(), waiting.clone());
            move || send(&stop, &waiting)
        });
        let listener = spawn({
            let stop = stop.clone();
            move || listen_to_games(&socket, relay, &config, &stop, &waiting)
        });
        Ok(Proxy {
            address,
            stop,
            listener,
            sender,
        })
    }

    pub fn address(&self) -> SocketAddr {
        self.address
    }

    pub fn finish(self) -> Report {
        self.stop.store(true, Relaxed);
        let mut report = self.listener.join().expect("the proxy's listener");
        report.late_us = self.sender.join().expect("the proxy's sender");
        report
    }
}

/// Sends each datagram to the relay when it is due. Returns how late each one left.
fn send(stop: &AtomicBool, (queue, more): &Waiting) -> Vec<u32> {
    let mut late = Vec::new();
    let mut q = queue.lock().unwrap();
    while !stop.load(Relaxed) {
        let now = Instant::now();
        if let Some((due, (relay, datagram))) = q.pop_due(now) {
            let _ = relay.send(&datagram);
            late.push(now.duration_since(due).as_micros() as u32);
            continue;
        }
        let wait = q.next_due().map_or(CHECK, |due| due - now);
        if wait < SPIN {
            drop(q);
            std::thread::yield_now();
            q = queue.lock().unwrap();
        } else {
            // Half the time left, and then again: the system may stretch a sleep by half its
            // length, and a datagram must not leave late.
            q = more.wait_timeout(q, (wait / 2).min(CHECK)).unwrap().0;
        }
    }
    late
}

fn listen_to_games(
    socket: &Arc<UdpSocket>,
    relay: SocketAddr,
    config: &Config,
    stop: &AtomicBool,
    (queue, more): &Waiting,
) -> Report {
    let mut report = Report::default();
    let mut games: [Option<Game>; 2] = [None, None];
    let mut cut_from: Option<Instant> = None;
    let mut buf = [0u8; 2048];
    while !stop.load(Relaxed) {
        let Ok((n, from)) = socket.recv_from(&mut buf) else {
            continue;
        };
        let (now, datagram) = (Instant::now(), &buf[..n]);
        let known = games
            .iter()
            .position(|g| g.as_ref().is_some_and(|g| g.address == from));
        let role = known.or_else(|| {
            let role = enrolling(datagram)?;
            let game = Game::new(role, from, socket, relay, config).ok()?;
            if let Some(old) = games[role].replace(game) {
                // A new race: its datagrams are numbered from 0 again.
                old.gone.store(true, Relaxed);
                report.ways[role] = Default::default();
                cut_from = None;
            }
            Some(role)
        });
        let Some((role, game)) = role.and_then(|r| Some((r, games[r].as_mut()?))) else {
            report.refused += 1;
            continue;
        };
        let kind = kind(datagram);
        let count = &mut report.ways[role][kind];
        let number = count.sent;
        count.sent += 1;
        if kind == GAME && cut_from.is_none() {
            cut_from = Some(now + Duration::from_secs_f64(config.cut_at));
        }
        let until = Duration::from_millis(config.cut.into());
        let cut = cut_from.is_some_and(|from| now >= from && now < from + until);
        // The draw is made even during the cut, so the fates after it do not depend on it.
        match game.streams[kind].next() {
            _ if cut => count.cut.push(number),
            Fate::Lost => count.lost.push(number),
            Fate::Arrives(delay) => {
                let what = (game.relay.clone(), datagram.to_vec());
                if !queue.lock().unwrap().push(now + delay, what) {
                    report.refused += 1;
                }
                more.notify_one();
            }
        }
    }
    for game in games.iter().flatten() {
        game.gone.store(true, Relaxed);
    }
    report
}

/// The role a game enrols with, if that is what the datagram does.
fn enrolling(datagram: &[u8]) -> Option<usize> {
    let rest = datagram.strip_prefix(REGISTER)?;
    match (datagram.len(), rest.first()?) {
        (REGISTER_LEN, b'0') => Some(0),
        (REGISTER_LEN, b'1') => Some(1),
        _ => None,
    }
}

impl Game {
    /// Opens the game's socket to the relay, with a thread that passes on what comes back.
    fn new(
        role: usize,
        address: SocketAddr,
        games: &Arc<UdpSocket>,
        relay: SocketAddr,
        config: &Config,
    ) -> io::Result<Game> {
        let socket = Arc::new(UdpSocket::bind((games.local_addr()?.ip(), 0))?);
        socket.connect(relay)?;
        socket.set_read_timeout(Some(CHECK))?;
        let gone = Arc::new(AtomicBool::new(false));
        let streams = (0..KINDS.len())
            .map(|kind| Stream::new(config, (role * KINDS.len() + kind) as u32))
            .collect();
        spawn({
            let (socket, games, gone) = (socket.clone(), games.clone(), gone.clone());
            move || {
                let mut buf = [0u8; 2048];
                while !gone.load(Relaxed) {
                    if let Ok(n) = socket.recv(&mut buf) {
                        let _ = games.send_to(&buf[..n], address);
                    }
                }
            }
        });
        Ok(Game {
            address,
            relay: socket,
            streams,
            gone,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOOPBACK: ([u8; 4], u16) = ([127, 0, 0, 1], 0);

    /// Passes everything between the two sockets that enrolled, as the relay does.
    fn relay() -> SocketAddr {
        let s = UdpSocket::bind(SocketAddr::from(LOOPBACK)).unwrap();
        let address = s.local_addr().unwrap();
        spawn(move || {
            let mut games = [None, None];
            let mut buf = [0u8; 2048];
            while let Ok((n, from)) = s.recv_from(&mut buf) {
                if let Some(role) = enrolling(&buf[..n]) {
                    games[role] = Some(from);
                    let _ = s.send_to(b"enrolled", from);
                } else if let Some(role) = games.iter().position(|g| *g == Some(from)) {
                    if let Some(to) = games[1 - role] {
                        let _ = s.send_to(&buf[..n], to);
                    }
                }
            }
        });
        address
    }

    fn game(proxy: &Proxy, role: u8) -> UdpSocket {
        let s = UdpSocket::bind(SocketAddr::from(LOOPBACK)).unwrap();
        s.connect(proxy.address()).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let mut hello = REGISTER.to_vec();
        hello.push(b'0' + role);
        hello.extend_from_slice(&[b'a'; 32]);
        s.send(&hello).unwrap();
        let mut buf = [0u8; 64];
        let n = s.recv(&mut buf).unwrap();
        assert_eq!(&buf[..n], b"enrolled");
        s
    }

    fn start(net: &str) -> (Proxy, UdpSocket, UdpSocket) {
        let net = Config::parse(net).unwrap();
        let proxy = Proxy::start(SocketAddr::from(LOOPBACK), relay(), net).unwrap();
        let (a, b) = (game(&proxy, 0), game(&proxy, 1));
        (proxy, a, b)
    }

    fn packet(n: u32) -> Vec<u8> {
        [&b"O5PK"[..], &n.to_le_bytes()].concat()
    }

    /// The numbers of the packets that reached `to` since the last call. A marker follows them
    /// from `from`, and what arrives is read until it comes. Nothing overtakes here, so no
    /// packet is still on its way then. A lost marker is sent again.
    fn arrivals(from: &UdpSocket, to: &UdpSocket, marker: u32) -> Vec<u32> {
        let wait = Some(Duration::from_millis(50));
        to.set_read_timeout(wait).unwrap();
        let end = [&b"done"[..], &marker.to_le_bytes()].concat();
        let (mut got, mut buf) = (Vec::new(), [0u8; 64]);
        for _ in 0..200 {
            from.send(&end).unwrap();
            while let Ok(n) = to.recv(&mut buf) {
                if buf[..n] == end {
                    return got;
                }
                if buf.starts_with(b"O5PK") {
                    got.push(u32::from_le_bytes(buf[4..8].try_into().unwrap()));
                }
            }
        }
        panic!("marker {marker} never came");
    }

    #[test]
    fn the_same_seed_gives_the_same_drop_list() {
        let race = |pause: u64| {
            let (proxy, a, b) = start("loss=10,seed=3");
            let (mut at_a, mut at_b) = (Vec::new(), Vec::new());
            for n in 0..300 {
                a.send(&packet(n)).unwrap();
                b.send(&packet(n)).unwrap();
                // Other datagrams in between, more or fewer: they must not shift the list.
                for _ in 0..(u64::from(n) * pause % 3) {
                    a.send(b"O5KA").unwrap();
                }
                std::thread::sleep(Duration::from_micros(200 * pause));
                // Read often: a socket that is full drops datagrams of its own.
                if n % 20 == 19 {
                    at_b.extend(arrivals(&a, &b, n));
                    at_a.extend(arrivals(&b, &a, n));
                }
            }
            let ways = proxy.finish().ways.map(|way| way[GAME].clone());
            for (count, got) in ways.iter().zip([at_b, at_a]) {
                assert_eq!(count.sent, 300);
                assert!(!count.lost.is_empty());
                let mut through: Vec<u32> = (0..300).collect();
                through.retain(|n| !count.lost.contains(n));
                assert_eq!(got, through, "the list is what really got lost");
            }
            ways
        };
        let ways = race(1);
        assert_eq!(ways, race(2));
        assert_ne!(ways[0].lost, ways[1].lost, "each way has its own list");
    }

    #[test]
    fn a_round_trip_takes_the_added_time_once() {
        let (proxy, a, b) = start("lat=2000");
        let mut buf = [0u8; 64];
        let from = Instant::now();
        a.send(&packet(0)).unwrap();
        b.recv(&mut buf).unwrap();
        let one_way = from.elapsed();
        b.send(&packet(0)).unwrap();
        a.recv(&mut buf).unwrap();
        let both = from.elapsed();
        let ms = |d: Duration| d.as_millis();
        // Added twice, it would be 2000 and 4000. The room in between is for a busy machine.
        assert!((1000..2000).contains(&ms(one_way)), "{one_way:?}");
        assert!((2000..4000).contains(&ms(both)), "{both:?}");
        let report = proxy.finish();
        assert_eq!(report.refused, 0);
        assert_eq!(report.drops(), "");
    }

    #[test]
    fn the_cut_stops_both_ways_and_ends() {
        let (proxy, a, b) = start("cut=600,cutat=0.2");
        let from = Instant::now();
        let mut sent_in_cut = 0;
        for n in 0..50 {
            let at = from.elapsed().as_millis();
            sent_in_cut += usize::from((200..800).contains(&at));
            a.send(&packet(n)).unwrap();
            b.send(&packet(n)).unwrap();
            std::thread::sleep(Duration::from_millis(20));
        }
        let (at_b, at_a) = (arrivals(&a, &b, 0), arrivals(&b, &a, 0));
        let report = proxy.finish();
        for (way, got) in report.ways.iter().zip([at_b, at_a]) {
            let cut = &way[GAME].cut;
            // About as many as were sent in that time: a busy machine sends fewer.
            let about = (sent_in_cut / 2).max(1)..=sent_in_cut * 2;
            assert!(about.contains(&cut.len()), "{sent_in_cut}: {cut:?}");
            assert!(cut.windows(2).all(|w| w[1] == w[0] + 1), "{cut:?}");
            assert!(got.first() == Some(&0) && got.last() == Some(&49));
            assert_eq!(got.len() + cut.len(), 50);
        }
    }

    #[test]
    fn strangers_are_refused_and_a_new_race_starts_over() {
        let (proxy, a, b) = start("");
        let stranger = UdpSocket::bind(SocketAddr::from(LOOPBACK)).unwrap();
        stranger.send_to(&packet(0), proxy.address()).unwrap();
        for bad in [&b"SSX3RLY2"[..], b"SSX3RLY20", &[b'2'; 41]] {
            stranger.send_to(bad, proxy.address()).unwrap();
        }
        a.send(&packet(0)).unwrap();
        let again = game(&proxy, 0);
        again.send(&packet(0)).unwrap();
        assert!(arrivals(&again, &b, 0).ends_with(&[0]));
        let report = proxy.finish();
        assert_eq!(report.refused, 4);
        assert_eq!(report.ways[0][GAME].sent, 1);
    }
}
