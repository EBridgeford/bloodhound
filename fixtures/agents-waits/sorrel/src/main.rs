//! Session gateway: each tick decodes a batch of traffic, opens sessions, serves them and closes them.

use std::collections::HashMap;
use std::hint::black_box;
use std::thread;
use std::time::{Duration, Instant};

const TICKS: u64 = 80;
const OPENED: u64 = 1500;
const SESSION_BYTES: usize = 8 * 1024;
const SCRATCH_BYTES: usize = 40 << 20;

struct Session {
    buffer: Vec<u8>,
    clean: bool,
}

#[inline(never)]
fn decode_batch(tick: u64) -> u64 {
    // one large working buffer, gone at the end of the tick
    let mut scratch = vec![0u8; SCRATCH_BYTES];
    for i in (0..scratch.len()).step_by(4096) {
        scratch[i] = (tick + i as u64) as u8;
    }
    black_box(&scratch).iter().step_by(4096).map(|&b| u64::from(b)).sum()
}

#[inline(never)]
fn open_sessions(table: &mut HashMap<u64, Session>, tick: u64) {
    for n in 0..OPENED {
        let id = tick * OPENED + n;
        // some clients hang up without saying goodbye
        table.insert(id, Session { buffer: vec![id as u8; SESSION_BYTES], clean: id % 4 != 0 });
    }
}

#[inline(never)]
fn format_replies(table: &HashMap<u64, Session>, tick: u64) -> u64 {
    let replies: Vec<String> = (0..OPENED)
        .map(|n| {
            let id = tick * OPENED + n;
            let first = table.get(&id).map_or(0, |s| s.buffer[0]);
            format!("session {id} tick {tick} first {first} {}", "ok ".repeat(200))
        })
        .collect();
    replies.iter().map(|r| r.bytes().map(u64::from).sum::<u64>()).sum()
}

#[inline(never)]
fn close_sessions(table: &mut HashMap<u64, Session>, tick: u64) {
    for n in 0..OPENED {
        let id = tick * OPENED + n;
        let done = table.get(&id).is_some_and(|s| s.clean || cfg!(feature = "alt"));
        if done {
            table.remove(&id);
        }
    }
}

fn resident_mb() -> u64 {
    let statm = std::fs::read_to_string("/proc/self/statm").unwrap_or_default();
    statm.split(' ').nth(1).and_then(|p| p.parse::<u64>().ok()).unwrap_or(0) * 4096 >> 20
}

fn main() {
    let start = Instant::now();
    let mut table = HashMap::new();
    let mut sum = 0u64;
    let mut seen = Vec::new();
    for tick in 0..TICKS {
        sum = sum.wrapping_add(decode_batch(tick));
        open_sessions(&mut table, tick);
        sum = sum.wrapping_add(format_replies(&table, tick));
        close_sessions(&mut table, tick);
        if tick % 20 == 19 {
            seen.push(resident_mb());
        }
        thread::sleep(Duration::from_millis(12));
    }
    println!("ticks={TICKS} open={} sum={sum}", table.len());
    let kept: usize = table.values().map(|s| s.buffer.len()).sum();
    eprintln!(
        "kept by the session table: {} MiB; resident after each 20 ticks: {seen:?} MiB; wall {:.2} s",
        kept >> 20,
        start.elapsed().as_secs_f64()
    );
}
