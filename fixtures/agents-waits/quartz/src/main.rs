//! Meter readings: threads check readings and keep running totals in one shared record.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Mutex;
use std::thread;
use std::time::Instant;

const THREADS: u64 = 8;
const READINGS: u64 = 180_000;
const HISTORY: usize = 4096;

#[derive(Default)]
struct Totals {
    accepted: u64,
    rejected: u64,
    volume: u64,
    highest: u64,
}

impl Totals {
    fn add(&mut self, value: u64, good: bool) {
        if good {
            self.accepted += 1;
            self.volume += value;
            self.highest = self.highest.max(value);
        } else {
            self.rejected += 1;
        }
    }
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 32;
    x = x.wrapping_mul(0xd6e8_feb8_6659_fd93);
    x ^ (x >> 32)
}

/// A reading is plausible if it is not far above what the meter has shown before.
#[inline(never)]
fn plausible(history: &[u32], value: u64) -> bool {
    let mean = history.iter().fold(0u64, |sum, &v| sum.wrapping_add(u64::from(v) * u64::from(v) % 1009)) / history.len() as u64;
    value < 9_000 + mean
}

#[inline(never)]
fn decode(raw: u64) -> u64 {
    (0..1500).fold(raw, |h, i| mix(h ^ i)) % 10_000
}

fn main() {
    let start = Instant::now();
    let totals = Mutex::new(Totals::default());
    let waited = AtomicU64::new(0);
    let held = AtomicU64::new(0);
    let history: Vec<u32> = (0..HISTORY as u64).map(|i| (mix(i) % 5000) as u32).collect();
    thread::scope(|s| {
        for t in 0..THREADS {
            let (totals, waited, held, history) = (&totals, &waited, &held, &history);
            s.spawn(move || {
                #[cfg(feature = "alt")]
                let mut own = Totals::default();
                for n in 0..READINGS {
                    let value = decode(t * READINGS + n);
                    let good = plausible(history, value);
                    #[cfg(not(feature = "alt"))]
                    {
                        let asked = Instant::now();
                        let mut all = totals.lock().unwrap();
                        let got = Instant::now();
                        all.add(value, good);
                        drop(all);
                        waited.fetch_add((got - asked).as_nanos() as u64, Relaxed);
                        held.fetch_add(got.elapsed().as_nanos() as u64, Relaxed);
                    }
                    #[cfg(feature = "alt")]
                    own.add(value, good);
                }
                #[cfg(feature = "alt")]
                {
                    let mut all = totals.lock().unwrap();
                    all.accepted += own.accepted;
                    all.rejected += own.rejected;
                    all.volume += own.volume;
                    all.highest = all.highest.max(own.highest);
                    let _ = (waited, held);
                }
            });
        }
    });
    let all = totals.into_inner().unwrap();
    println!("accepted={} rejected={} volume={} highest={}", all.accepted, all.rejected, all.volume, all.highest);
    eprintln!(
        "lock: waited {:.3} thread-s, held {:.3} s; wall {:.2} s",
        waited.load(Relaxed) as f64 / 1e9,
        held.load(Relaxed) as f64 / 1e9,
        start.elapsed().as_secs_f64()
    );
}
