//! rfx: target programs with known syscall and CPU profiles. Each scenario is documented in
//! ../README.md; scripts/fixtures-expected measures them, scripts/test.d/fixtures.sh checks them.
//!
//! Usage: rfx <scenario> [args]. Writes go to /dev/null, so stdout stays silent.

use std::fs::{File, OpenOptions};
use std::hint::black_box;
use std::io::{self, BufWriter, Write};
use std::process::Command;
use std::thread;
use std::time::Duration;

const DEV_NULL: &str = "/dev/null";
/// Inner iterations of one work unit (about 1 ms on a modern core).
const UNIT_ITERS: u64 = 1 << 20;
/// Work units per iteration of `hot`: hot_spin 7, warm_spin 2, cold_spin 1.
const UNITS_PER_ITER: u64 = 10;

const USAGE: &str = "usage: rfx <scenario> [args]
scenarios:
  small-writes [N=200000]     N unbuffered 1-byte write(2) calls to /dev/null
  buffered-writes [N=20000000] N bytes through an 8 KiB BufWriter
  hot [N=DEFAULT_HOT]         CPU: ~70% hot_spin, ~20% warm_spin (via hot_path_parent), ~10% cold_spin
  sleepy [N=10] [MS=20]       N sleeps of MS milliseconds (off-CPU in sleepy_wait)
  threads [T=4] [N=50000]     T threads each doing N small writes, then joined
  faults [MB=256]             touch MB of fresh zeroed memory, one write per page
  enoent [N=100000]           N openat calls on missing paths (ENOENT)
  fork [N=200]                N child processes (`true` from PATH)
  mixed [SCALE=1]             about 1 s of everything above (every count times SCALE)
  noop                        returns at once (baseline for strace deltas)";

fn main() {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    if let Err(msg) = run(&argv) {
        eprintln!("rfx: {msg}");
        std::process::exit(2);
    }
}

fn run(args: &[String]) -> Result<(), String> {
    let (name, rest) = args.split_first().ok_or_else(|| USAGE.to_string())?;
    let res: io::Result<()> = match name.as_str() {
        "small-writes" => small_writes(num(rest, 0, 200_000)?),
        "buffered-writes" => buffered_writes(num(rest, 0, 20_000_000)?),
        "hot" => hot(num(rest, 0, DEFAULT_HOT)?),
        "sleepy" => sleepy(num(rest, 0, 10)?, num(rest, 1, 20)?),
        "threads" => threads(num(rest, 0, 4)?, num(rest, 1, 50_000)?),
        "faults" => faults(num(rest, 0, 256)?),
        "enoent" => enoent(num(rest, 0, 100_000)?),
        "fork" => fork(num(rest, 0, 200)?),
        "mixed" => {
            let scale = num(rest, 0, 1)?;
            if scale == 0 {
                return Err("mixed: SCALE must be at least 1".to_string());
            }
            mixed(scale)
        }
        "noop" => Ok(()),
        other => return Err(format!("unknown scenario {other:?}\n{USAGE}")),
    };
    res.map_err(|e| format!("{name}: {e}"))
}

fn num(args: &[String], i: usize, default: u64) -> Result<u64, String> {
    match args.get(i) {
        None => Ok(default),
        Some(s) => s.parse::<u64>().map_err(|_| format!("not a number: {s:?}")),
    }
}

#[inline(never)]
fn open_dev_null() -> io::Result<File> {
    OpenOptions::new().write(true).open(DEV_NULL)
}

/// One write(2) per call: File is unbuffered.
#[inline(never)]
fn small_writes(n: u64) -> io::Result<()> {
    let mut f = open_dev_null()?;
    for _ in 0..n {
        f.write_all(b"x")?;
    }
    Ok(())
}

/// The same bytes through BufWriter: about n / 8192 large write(2) calls.
#[inline(never)]
fn buffered_writes(n: u64) -> io::Result<()> {
    let mut w = BufWriter::with_capacity(8192, open_dev_null()?);
    for _ in 0..n {
        w.write_all(b"x")?;
    }
    w.flush()
}

// ---- CPU-bound ---------------------------------------------------------------------------------

/// Work kernel shared by the three spin functions. Each has its own seed, so the optimiser keeps
/// them as three functions with three symbols.
#[inline(always)]
fn spin(units: u64, seed: u64) -> u64 {
    let mut acc = seed;
    for i in 0..units * UNIT_ITERS {
        acc = black_box(acc.wrapping_mul(0x5851_F42D_4C95_7F2D).wrapping_add(i));
    }
    acc
}

#[inline(never)]
fn hot_spin(units: u64) -> u64 {
    spin(units, 0x9E37_79B9_7F4A_7C15)
}

#[inline(never)]
fn warm_spin(units: u64) -> u64 {
    spin(units, 0xC2B2_AE3D_27D4_EB4F)
}

#[inline(never)]
fn cold_spin(units: u64) -> u64 {
    spin(units, 0x1656_67B1_9E37_79F9)
}

// The wrapping_add keeps this a real caller: without it LLVM tail-calls warm_spin and the frame vanishes.
#[inline(never)]
fn hot_path_parent(units: u64) -> u64 {
    warm_spin(units).wrapping_add(1)
}

/// Self split by construction: hot_spin 70%, warm_spin 20%, cold_spin 10%.
#[inline(never)]
fn hot(n: u64) -> io::Result<()> {
    let mut acc = 0u64;
    for _ in 0..n {
        acc ^= hot_spin(7);
        acc ^= hot_path_parent(2);
        acc ^= cold_spin(UNITS_PER_ITER - 9);
    }
    black_box(acc);
    Ok(())
}

// ---- off-CPU -----------------------------------------------------------------------------------

#[inline(never)]
fn sleepy_wait(ms: u64) {
    thread::sleep(Duration::from_millis(ms));
}

#[inline(never)]
fn sleepy(n: u64, ms: u64) -> io::Result<()> {
    for _ in 0..n {
        sleepy_wait(ms);
    }
    Ok(())
}

// ---- threads, memory, errors, processes --------------------------------------------------------

#[inline(never)]
fn threads(t: u64, n: u64) -> io::Result<()> {
    let handles: Vec<_> = (0..t).map(|_| thread::spawn(move || small_writes(n))).collect();
    for h in handles {
        h.join().map_err(|_| io::Error::other("thread panicked"))??;
    }
    Ok(())
}

/// vec![0u8; n] comes from calloc, so the pages are fresh mappings: the first write to each
/// page takes one minor fault.
#[inline(never)]
fn faults(mb: u64) -> io::Result<()> {
    let bytes = (mb as usize) << 20;
    let mut v = vec![0u8; bytes];
    for page in v.iter_mut().step_by(4096) {
        *page = 1;
    }
    black_box(&v);
    Ok(())
}

#[inline(never)]
fn enoent(n: u64) -> io::Result<()> {
    let mut missing = 0u64;
    for i in 0..n {
        let path = format!("/nonexistent/bh-fixtures/{i}");
        if File::open(&path).is_err() {
            missing += 1;
        }
    }
    black_box(missing);
    Ok(())
}

#[inline(never)]
fn fork(n: u64) -> io::Result<()> {
    for _ in 0..n {
        // /bin/true does not exist on NixOS: resolve `true` through PATH.
        let status = Command::new("true").status()?;
        if !status.success() {
            return Err(io::Error::other("child exited non-zero"));
        }
    }
    Ok(())
}

/// The mix at SCALE 1 (about 1 s); every count is multiplied by scale.
#[inline(never)]
fn mixed(scale: u64) -> io::Result<()> {
    small_writes(20_000 * scale)?;
    buffered_writes(20_000_000 * scale)?;
    hot(MIXED_HOT * scale)?;
    sleepy(5 * scale, 10)?;
    threads(2, 5_000 * scale)?;
    faults(16 * scale)?;
    enoent(500 * scale)?;
    fork(5 * scale)
}

/// Iterations of `hot` for the default run (about 1 s). Calibrated by scripts/fixtures-expected.
const DEFAULT_HOT: u64 = 120;
/// Iterations of `hot` inside `mixed`.
const MIXED_HOT: u64 = 100;
