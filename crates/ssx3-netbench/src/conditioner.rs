// SPDX-License-Identifier: MIT
//! The network conditioner: what happens to each datagram on a made-up link.
//!
//! A Rust port of the conditioner in DevvyDont's SSX 3 project
//! (<https://github.com/DevvyDont/ssx3>, `pc/net/transport.cpp` at `ce51fc38`), which is
//! CC0 1.0. From there: the `lat=..,jit=..,loss=..,seed=..,cut=..` settings, the xorshift
//! stream, the delay rule and the timed cut. Changed here:
//!
//! - Every datagram takes the same number of draws, and each kind of datagram in each direction
//!   has its own stream. The Nth game packet one way has the same fate in every run with the
//!   same seed, however the runs' timing differs.
//! - Loss can come in bursts, and datagrams can be held back behind the next one.
//! - The cut starts at a time, not at a game tick: the proxy knows nothing of ticks.

use std::cmp::Reverse;
use std::collections::BinaryHeap;
use std::time::{Duration, Instant};

/// Profiles by name.
pub const PROFILES: [(&str, &str); 7] = [
    ("loopback", "lat=0"),
    ("lan", "lat=6,jit=4,loss=0.1"),
    ("good", "lat=30,jit=5,loss=0.5,reorder=0.1"),
    ("typical", "lat=60,jit=10,loss=1,reorder=0.5"),
    ("poor", "lat=100,jit=25,loss=3,burst=4,reorder=2"),
    ("far", "lat=160,jit=15,loss=1,reorder=0.5"),
    ("cut", "lat=60,jit=10,loss=1,reorder=0.5,cut=2000,cutat=120"),
];

/// A held-back datagram waits this much longer: more than the 50 ms between two game packets, so
/// it comes in behind the next one.
const HOLD_BACK: Duration = Duration::from_millis(60);
/// Datagrams on the way at once. More than this is not a race.
const QUEUE_MAX: usize = 4096;

#[derive(Clone, Debug, PartialEq)]
pub struct Config {
    /// Added round trip in ms, half of it each way.
    pub lat: u32,
    /// Each datagram takes 0 to this many ms more.
    pub jit: u32,
    /// Percent of datagrams lost, each way.
    pub loss: f64,
    /// They are lost this many in a row.
    pub burst: u32,
    /// Percent of datagrams held back by [`HOLD_BACK`], each way.
    pub reorder: f64,
    pub seed: u32,
    /// Nothing gets through for this many ms, once ...
    pub cut: u32,
    /// ... this many seconds after the race's first game packet.
    pub cut_at: f64,
}

impl Default for Config {
    fn default() -> Config {
        Config {
            lat: 0,
            jit: 0,
            loss: 0.0,
            burst: 1,
            reorder: 0.0,
            seed: 0x5EED_1234,
            cut: 0,
            cut_at: 0.0,
        }
    }
}

impl Config {
    /// `lat=40,jit=5,loss=1,seed=7`, a profile's name, or a name with changes (`typical,seed=7`).
    pub fn parse(text: &str) -> Result<Config, String> {
        let mut c = Config::default();
        c.apply(text, true)?;
        let percent = |v: f64| (0.0..=100.0).contains(&v);
        if c.lat > 2000
            || c.jit > 1000
            || !percent(c.loss)
            || !percent(c.reorder)
            || !(1..=100).contains(&c.burst)
            || !(0.0..=86400.0).contains(&c.cut_at)
        {
            return Err(format!("out of range: {text}"));
        }
        Ok(c)
    }

    fn apply(&mut self, text: &str, names: bool) -> Result<(), String> {
        for item in text.split(',').filter(|i| !i.is_empty()) {
            let Some((key, value)) = item.split_once('=') else {
                let profile = PROFILES.iter().find(|(name, _)| names && *name == item);
                let (_, settings) = profile.ok_or(format!("no such profile: {item}"))?;
                self.apply(settings, false)?;
                continue;
            };
            let bad = |_| format!("not a number: {item}");
            let whole = || {
                value
                    .parse::<u32>()
                    .map_err(|_| format!("not a whole number: {item}"))
            };
            match key {
                "lat" => self.lat = whole()?,
                "jit" => self.jit = whole()?,
                "loss" => self.loss = value.parse().map_err(bad)?,
                "burst" => self.burst = whole()?,
                "reorder" => self.reorder = value.parse().map_err(bad)?,
                "seed" => self.seed = whole()?,
                "cut" => self.cut = whole()?,
                "cutat" => self.cut_at = value.parse().map_err(bad)?,
                _ => return Err(format!("unknown setting: {item}")),
            }
        }
        Ok(())
    }
}

/// What the link does with one datagram.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Fate {
    Lost,
    Arrives(Duration),
}

/// One kind of datagram in one direction.
pub struct Stream {
    config: Config,
    rng: u32,
    /// Datagrams still to lose in this burst.
    losing: u32,
    burst_chance: f64,
}

impl Stream {
    /// Streams with different `id`s are unrelated.
    pub fn new(config: &Config, id: u32) -> Stream {
        // SplitMix64: neighbouring seeds and ids must not give similar streams.
        let mut z =
            (u64::from(config.seed) << 32 | u64::from(id)).wrapping_add(0x9E37_79B9_7F4A_7C15);
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^= z >> 31;
        // The chance that a burst starts, so that the share lost is `loss` whatever its length.
        let (p, n) = (config.loss / 100.0, f64::from(config.burst));
        Stream {
            config: config.clone(),
            rng: (z as u32).max(1),
            losing: 0,
            burst_chance: p / (n - p * (n - 1.0)),
        }
    }

    /// 0 to 1, without 1.
    fn draw(&mut self) -> f64 {
        self.rng ^= self.rng << 13;
        self.rng ^= self.rng >> 17;
        self.rng ^= self.rng << 5;
        f64::from(self.rng) / (f64::from(u32::MAX) + 1.0)
    }

    /// The next datagram's fate. Always three draws.
    pub fn next(&mut self) -> Fate {
        let (lose, late, hold) = (self.draw(), self.draw(), self.draw());
        if self.losing == 0 && lose < self.burst_chance {
            self.losing = self.config.burst;
        }
        if self.losing > 0 {
            self.losing -= 1;
            return Fate::Lost;
        }
        let ms = f64::from(self.config.lat) / 2.0 + late * f64::from(self.config.jit);
        let mut delay = Duration::from_secs_f64(ms / 1000.0);
        if hold < self.config.reorder / 100.0 {
            delay += HOLD_BACK;
        }
        Fate::Arrives(delay)
    }
}

/// Datagrams on the way, earliest first; those due together leave in the order they came.
pub struct Queue<T> {
    heap: BinaryHeap<Reverse<Item<T>>>,
    count: u64,
}

struct Item<T> {
    due: Instant,
    order: u64,
    what: T,
}

impl<T> Queue<T> {
    pub fn new() -> Queue<T> {
        Queue {
            heap: BinaryHeap::new(),
            count: 0,
        }
    }

    /// False when the queue is full.
    pub fn push(&mut self, due: Instant, what: T) -> bool {
        if self.heap.len() >= QUEUE_MAX {
            return false;
        }
        self.count += 1;
        self.heap.push(Reverse(Item {
            due,
            order: self.count,
            what,
        }));
        true
    }

    pub fn next_due(&self) -> Option<Instant> {
        self.heap.peek().map(|Reverse(i)| i.due)
    }

    pub fn pop_due(&mut self, now: Instant) -> Option<(Instant, T)> {
        if self.next_due()? > now {
            return None;
        }
        self.heap.pop().map(|Reverse(i)| (i.due, i.what))
    }
}

impl<T> Default for Queue<T> {
    fn default() -> Self {
        Queue::new()
    }
}

impl<T> Ord for Item<T> {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        (self.due, self.order).cmp(&(other.due, other.order))
    }
}
impl<T> PartialOrd for Item<T> {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}
impl<T> PartialEq for Item<T> {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other).is_eq()
    }
}
impl<T> Eq for Item<T> {}

#[cfg(test)]
mod tests {
    use super::*;

    fn fates(text: &str, id: u32, n: usize) -> Vec<Fate> {
        let mut s = Stream::new(&Config::parse(text).unwrap(), id);
        (0..n).map(|_| s.next()).collect()
    }

    fn lost(fates: &[Fate]) -> Vec<usize> {
        let mut at = Vec::new();
        for (i, f) in fates.iter().enumerate() {
            if *f == Fate::Lost {
                at.push(i);
            }
        }
        at
    }

    #[test]
    fn settings_names_and_mistakes() {
        let c = Config::parse("lat=50,jit=10,loss=2").unwrap();
        assert_eq!((c.lat, c.jit, c.loss, c.burst), (50, 10, 2.0, 1));
        let c = Config::parse("typical,loss=0,seed=9").unwrap();
        assert_eq!((c.lat, c.jit, c.loss, c.seed), (60, 10, 0.0, 9));
        assert_eq!(Config::parse("").unwrap(), Config::default());
        for (name, _) in PROFILES {
            Config::parse(name).unwrap();
        }
        for bad in [
            "lat=x",
            "lat=-1",
            "lat=2001",
            "jit=1001",
            "loss=101",
            "loss=-1",
            "loss=NaN",
            "burst=0",
            "reorder=200",
            "lag=5",
            "typicall",
            "cutat=inf",
        ] {
            assert!(Config::parse(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn the_same_seed_loses_the_same_datagrams() {
        let net = "lat=40,jit=10,loss=1,seed=7";
        assert_eq!(fates(net, 1, 20_000), fates(net, 1, 20_000));
        let a = lost(&fates(net, 1, 20_000));
        assert!(!a.is_empty());
        assert_ne!(a, lost(&fates(net, 2, 20_000)), "another direction or kind");
        assert_ne!(a, lost(&fates("lat=40,jit=10,loss=1,seed=8", 1, 20_000)));
        // Delay and jitter do not change which ones are lost, so rows of a sweep compare.
        assert_eq!(a, lost(&fates("lat=0,loss=1,seed=7", 1, 20_000)));
    }

    #[test]
    fn loss_and_delay_are_what_was_asked() {
        let all = fates("lat=40,jit=10,loss=5", 0, 100_000);
        let share = lost(&all).len() as f64 / all.len() as f64;
        assert!((0.047..0.053).contains(&share), "{share}");
        let ms: Vec<f64> = all
            .iter()
            .filter_map(|f| match f {
                Fate::Arrives(d) => Some(d.as_secs_f64() * 1000.0),
                Fate::Lost => None,
            })
            .collect();
        let mean = ms.iter().sum::<f64>() / ms.len() as f64;
        assert!((24.9..25.1).contains(&mean), "{mean}");
        assert!(ms.iter().all(|m| (20.0..=30.0).contains(m)));
    }

    #[test]
    fn bursts_keep_the_share_and_come_in_runs() {
        let all = fates("loss=3,burst=4", 0, 200_000);
        let at = lost(&all);
        let share = at.len() as f64 / all.len() as f64;
        assert!((0.028..0.032).contains(&share), "{share}");
        let runs = 1 + at.windows(2).filter(|w| w[1] != w[0] + 1).count();
        assert!(at.len() as f64 / runs as f64 >= 4.0);
        assert_eq!(lost(&fates("loss=100,burst=4", 0, 50)).len(), 50);
        assert_eq!(lost(&fates("loss=0,burst=4", 0, 50)).len(), 0);
    }

    #[test]
    fn held_back_datagrams_come_in_late() {
        let all = fates("lat=20,reorder=2", 0, 100_000);
        let held = all
            .iter()
            .filter(|f| **f == Fate::Arrives(Duration::from_millis(70)))
            .count();
        assert!((1800..2200).contains(&held), "{held}");
    }

    #[test]
    fn the_queue_gives_the_earliest_first() {
        let (t, ms) = (Instant::now(), Duration::from_millis(1));
        let mut q = Queue::new();
        for (due, what) in [(5, 'c'), (1, 'a'), (5, 'd'), (2, 'b')] {
            assert!(q.push(t + due * ms, what));
        }
        assert_eq!(q.pop_due(t), None);
        let mut out = String::new();
        while let Some((_, c)) = q.pop_due(t + 5 * ms) {
            out.push(c);
        }
        assert_eq!(out, "abcd");
        for i in 0..QUEUE_MAX {
            assert!(q.push(t, char::from(i as u8)));
        }
        assert!(!q.push(t, 'x'));
    }
}
