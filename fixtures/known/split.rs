// The Rust twin of split.c.
use std::hint::black_box;
use std::io::Write;

extern "C" {
    fn clock_gettime(clock: i32, ts: *mut [u64; 2]) -> i32;
    fn gettid() -> i32;
}
fn clock(c: i32) -> u64 {
    let mut ts = [0u64; 2];
    // SAFETY: ts has the layout of struct timespec on x86-64.
    unsafe { clock_gettime(c, &mut ts) };
    ts[0] * 1_000_000_000 + ts[1]
}
fn mono() -> u64 { clock(1) }
fn pcpu() -> u64 { clock(2) }
fn tcpu() -> u64 { clock(3) }

const UNIT: u64 = 1 << 18;
#[inline(always)]
fn spin(units: u64, mut x: u64) -> u64 {
    for i in 0..units * UNIT {
        x = black_box(x.wrapping_mul(6364136223846793005).wrapping_add(i));
    }
    x
}
#[inline(never)]
fn part_a(x: u64) -> u64 { spin(50, x ^ 1) }
#[inline(never)]
fn part_b(x: u64) -> u64 { spin(30, x ^ 2) }
#[inline(never)]
fn part_c(x: u64) -> u64 { spin(15, x ^ 3) }
#[inline(never)]
fn part_d(x: u64) -> u64 { spin(5, x ^ 4) }

struct Done { tid: i32, ns: [u64; 4], cpu: u64, life: u64 }

fn run(rounds: u64, created: u64) -> Done {
    let mut ns = [0u64; 4];
    let parts: [fn(u64) -> u64; 4] = [part_a, part_b, part_c, part_d];
    for r in 0..rounds {
        for (sum, part) in ns.iter_mut().zip(parts) {
            let t = tcpu();
            black_box(part(r));
            *sum += tcpu() - t;
        }
    }
    // SAFETY: gettid has no preconditions.
    let tid = unsafe { gettid() };
    Done { tid, ns, cpu: tcpu(), life: mono() - created }
}

fn main() {
    let start = mono();
    let n: u64 = std::env::args().nth(1).and_then(|a| a.parse().ok()).unwrap_or(1).clamp(1, 256);
    let rounds = if n == 1 { 60 } else { (160 / n).max(1) };
    let done: Vec<Done> = if n == 1 {
        vec![run(rounds, start)]
    } else {
        let hands: Vec<_> = (0..n).map(|_| { let c = mono(); std::thread::spawn(move || run(rounds, c)) }).collect();
        hands.into_iter().map(|h| h.join().expect("worker")).collect()
    };
    let mut ns = [0u64; 4];
    for d in &done {
        for (s, v) in ns.iter_mut().zip(d.ns) { *s += v; }
    }
    let threads: Vec<String> = done.iter()
        .map(|d| format!("{{\"tid\":{},\"cpu_ns\":{},\"life_ns\":{}}}", d.tid, d.cpu, d.life))
        .collect();
    let line = format!(
        "{{\"prog\":\"split\",\"pid\":{},\"funcs\":{{\"part_a\":{},\"part_b\":{},\"part_c\":{},\"part_d\":{}}},\"threads\":[{}],\"lifetime_ns\":{},\"cpu_ns\":{}}}\n",
        std::process::id(), ns[0], ns[1], ns[2], ns[3], threads.join(","), mono() - start, pcpu());
    match std::env::var_os("KNOWN_TRUTH") {
        Some(p) => std::fs::OpenOptions::new().create(true).append(true).open(p)
            .and_then(|mut f| f.write_all(line.as_bytes())).expect("truth"),
        None => eprint!("{line}"),
    }
    println!("split done");
}
