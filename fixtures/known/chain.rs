// A program whose chain of waits is known by construction (chain.c says how the truth is read).
//
//   main    computes (step_setup), starts B, which takes a lock, and then A, and joins A
//   B       computes (step_b) holding the lock, and releases it
//   A       waits for the lock, computes (step_a), sleeps, computes (step_after) and ends
//   decoy   computes (step_decoy) all the time, and nothing waits for it
//
// So the chain, from the start, is main, B, A, main.
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::Mutex;
use std::{hint::black_box, io::Write, thread, time::Duration};

const UNIT: u64 = 1 << 18;
const UNITS: u64 = 300;

static LOCK: Mutex<()> = Mutex::new(());
static STARTED: AtomicBool = AtomicBool::new(false);
static HELD: AtomicBool = AtomicBool::new(false);
static CPU: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
static AT: [AtomicU64; 11] = [const { AtomicU64::new(0) }; 11];
static TIDS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

#[repr(C)]
struct Timespec {
    sec: i64,
    nsec: i64,
}
extern "C" {
    fn clock_gettime(clock: i32, t: *mut Timespec) -> i32;
    fn gettid() -> i32;
}
fn clock(which: i32) -> u64 {
    let mut t = Timespec { sec: 0, nsec: 0 };
    unsafe { clock_gettime(which, &mut t) };
    t.sec as u64 * 1_000_000_000 + t.nsec as u64
}
fn mono() -> u64 {
    clock(1)
}
fn stamp(slot: usize) {
    AT[slot].store(mono(), SeqCst)
}
fn me(slot: usize) {
    TIDS[slot].store(unsafe { gettid() } as u64, SeqCst)
}

#[inline(always)]
fn spin(units: u64) {
    let mut x = 1u64;
    for i in 0..units * UNIT {
        x = black_box(x.wrapping_mul(6364136223846793005).wrapping_add(i));
    }
    black_box(x);
}
// each step has a loop of its own, so that its samples are under its own name
macro_rules! step {
    ($name:ident, $units:expr, $slot:expr) => {
        #[inline(never)]
        fn $name() {
            let t0 = clock(3);
            let mut x = 1u64;
            for i in 0..$units * UNIT {
                x = black_box(x.wrapping_mul(6364136223846793005).wrapping_add(i));
            }
            black_box(x);
            CPU[$slot].fetch_add(clock(3) - t0, SeqCst);
        }
    };
}
step!(step_setup, UNITS, 0);
step!(step_b, 3 * UNITS, 1);
step!(step_a, 2 * UNITS, 2);
step!(step_after, UNITS / 2, 3);
step!(step_end, UNITS, 4);
#[inline(never)]
fn step_decoy() {
    loop {
        spin(1)
    }
}

fn main() {
    stamp(0);
    me(0);
    step_setup();
    thread::spawn(|| {
        me(3);
        STARTED.store(true, SeqCst);
        step_decoy()
    });
    // the decoy's start holds up nobody later
    while !STARTED.load(SeqCst) {
        std::hint::spin_loop();
    }
    stamp(1);
    thread::spawn(|| {
        me(2);
        let held = LOCK.lock().unwrap();
        HELD.store(true, SeqCst);
        step_b();
        stamp(2);
        drop(held);
        stamp(7);
        loop {
            thread::park()
        }
    });
    while !HELD.load(SeqCst) {
        std::hint::spin_loop();
    }
    stamp(8);
    let a = thread::spawn(|| {
        me(1);
        drop(LOCK.lock().unwrap());
        step_a();
        stamp(5);
        thread::sleep(Duration::from_millis(150));
        stamp(6);
        step_after();
        stamp(3);
    });
    a.join().unwrap();
    stamp(9);
    step_end();
    stamp(4);

    let at = |i: usize| AT[i].load(SeqCst);
    let tid = |i: usize| TIDS[i].load(SeqCst);
    let cpu = |i: usize| CPU[i].load(SeqCst);
    // each step's thread, and the two reads around the call or exit that ends it
    let mut out = format!(
        "{{\"prog\":\"chain\",\"segments\":[{{\"tid\":{},\"end\":[{},{}]}},{{\"tid\":{},\"end\":[{},{}]}},\
         {{\"tid\":{},\"end\":[{},{}]}},{{\"tid\":{},\"end\":[{},0]}}],\"never\":[{}]",
        tid(0), at(1), at(8), tid(2), at(2), at(7), tid(1), at(3), at(9), tid(0), at(4), tid(3)
    );
    out += &format!(",\"timer\":{{\"from\":{},\"to\":{}}},\"gap\":null", at(5), at(6));
    out += &format!(
        ",\"functions\":{{\"step_setup\":{},\"step_b\":{},\"step_a\":{},\"step_after\":{},\"step_end\":{}}},\
         \"not_on_chain\":[\"step_decoy\"]}}\n",
        cpu(0), cpu(1), cpu(2), cpu(3), cpu(4)
    );
    match std::env::var("KNOWN_TRUTH") {
        Ok(path) => std::fs::OpenOptions::new().append(true).create(true).open(path).unwrap().write_all(out.as_bytes()).unwrap(),
        Err(_) => eprint!("{out}"),
    }
    println!("chain done");
}