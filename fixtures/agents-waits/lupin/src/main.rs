//! Tile server: threads answer requests for map tiles, keeping rendered ones in a shared cache.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Mutex;
use std::thread;
use std::time::Instant;

const THREADS: u64 = 8;
const REQUESTS: u64 = 32_000;
const RENDER_ROUNDS: u64 = 30_000;
const ENCODE_ROUNDS: u64 = 9_000;

/// The program's own account of the cache lock.
#[derive(Default)]
struct Meter {
    waited_ns: AtomicU64,
    held_ns: AtomicU64,
    renders: AtomicU64,
}

type Cache = Mutex<HashMap<u64, u64>>;

fn mix(mut x: u64) -> u64 {
    x ^= x >> 32;
    x = x.wrapping_mul(0xd6e8_feb8_6659_fd93);
    x ^ (x >> 32)
}

#[inline(never)]
fn render(key: u64, meter: &Meter) -> u64 {
    meter.renders.fetch_add(1, Relaxed);
    (0..RENDER_ROUNDS).fold(key, |h, i| mix(h.wrapping_add(i)))
}

#[inline(never)]
fn encode(tile: u64, request: u64) -> u64 {
    (0..ENCODE_ROUNDS).fold(tile ^ request, |h, i| mix(h ^ i))
}

#[cfg(not(feature = "alt"))]
#[inline(never)]
fn lookup(cache: &Cache, key: u64, meter: &Meter) -> u64 {
    let asked = Instant::now();
    let found = {
        let map = cache.lock().unwrap();
        let got = Instant::now();
        meter.waited_ns.fetch_add((got - asked).as_nanos() as u64, Relaxed);
        let found = map.get(&key).copied();
        meter.held_ns.fetch_add(got.elapsed().as_nanos() as u64, Relaxed);
        found
    };
    if let Some(tile) = found {
        return tile;
    }
    let tile = render(key, meter);
    let asked = Instant::now();
    let mut map = cache.lock().unwrap();
    let got = Instant::now();
    meter.waited_ns.fetch_add((got - asked).as_nanos() as u64, Relaxed);
    map.insert(key, tile);
    meter.held_ns.fetch_add(got.elapsed().as_nanos() as u64, Relaxed);
    tile
}

#[cfg(feature = "alt")]
#[inline(never)]
fn lookup(cache: &Cache, key: u64, meter: &Meter) -> u64 {
    let asked = Instant::now();
    let mut map = cache.lock().unwrap();
    let got = Instant::now();
    meter.waited_ns.fetch_add((got - asked).as_nanos() as u64, Relaxed);
    let tile = *map.entry(key).or_insert_with(|| render(key, meter));
    meter.held_ns.fetch_add(got.elapsed().as_nanos() as u64, Relaxed);
    tile
}

fn serve(thread: u64, cache: &Cache, meter: &Meter) -> u64 {
    let mut sum = 0u64;
    for n in 0..REQUESTS {
        let request = mix(thread * REQUESTS + n + 1);
        // one request in four asks for a tile nobody has asked for
        let key = if request % 4 == 0 { 1_000_000 + thread * REQUESTS + n } else { (request >> 8) % 512 };
        let tile = lookup(cache, key, meter);
        sum = sum.wrapping_add(encode(tile, request));
    }
    sum
}

fn main() {
    let cache = Cache::default();
    let meter = Meter::default();
    let start = Instant::now();
    let sum = thread::scope(|s| {
        let workers: Vec<_> = (0..THREADS).map(|t| s.spawn({ let (c, m) = (&cache, &meter); move || serve(t, c, m) })).collect();
        workers.into_iter().fold(0u64, |a, w| a.wrapping_add(w.join().unwrap()))
    });
    println!("requests={} sum={sum:016x}", THREADS * REQUESTS);
    eprintln!(
        "lock: waited {:.2} thread-s, held {:.2} s, {} renders; wall {:.2} s",
        meter.waited_ns.load(Relaxed) as f64 / 1e9,
        meter.held_ns.load(Relaxed) as f64 / 1e9,
        meter.renders.load(Relaxed),
        start.elapsed().as_secs_f64()
    );
}
