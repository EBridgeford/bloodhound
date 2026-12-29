// The Rust twin of wakers.c (wake.h says why the truth holds): std's Mutex, Condvar, mpsc channel and scoped
// threads, each wait with one thread that can end it, which acts only after it saw the waiter asleep in futex.
use std::hint::black_box;
use std::io::Write;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::{mpsc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::Duration;

extern "C" {
    fn clock_gettime(clock: i32, ts: *mut [u64; 2]) -> i32;
    fn gettid() -> i32;
}
fn mono() -> u64 {
    let mut ts = [0u64; 2];
    // SAFETY: ts has the layout of struct timespec on x86-64.
    unsafe { clock_gettime(1, &mut ts) };
    ts[0] * 1_000_000_000 + ts[1]
}
fn tid() -> u64 {
    // SAFETY: gettid has no preconditions.
    unsafe { gettid() as u64 }
}
fn nap_ms(ms: u64) { thread::sleep(Duration::from_millis(ms)); }
fn until(a: &AtomicU64, want: u64) {
    for _ in 0..100_000 {
        if a.load(SeqCst) == want { return; }
        thread::sleep(Duration::from_micros(100));
    }
    panic!("waited too long");
}

// Until the thread is asleep in futex; the word it sleeps on.
fn asleep(t: u64) -> u64 {
    for _ in 0..50_000 {
        let stat = std::fs::read_to_string(format!("/proc/self/task/{t}/stat")).unwrap_or_default();
        if stat.contains(") S ") {
            let call = std::fs::read_to_string(format!("/proc/self/task/{t}/syscall")).unwrap_or_default();
            let mut words = call.split(' ');
            if words.next() == Some("202") {
                let word = words.next().expect("argument").trim_start_matches("0x");
                return u64::from_str_radix(word, 16).expect("address");
            }
        }
        thread::sleep(Duration::from_micros(100));
    }
    panic!("the waiter never slept in futex");
}

struct Rec {
    phase: &'static str,
    how: &'static str,
    function: Option<&'static str>,
    name: Option<(&'static str, usize)>, // a static and its address
    tid: u64,
    from: u64,
    to: u64,
    waker: u64,
    wfrom: u64,
    wto: u64,
    addr: u64,
}
static RECS: Mutex<Vec<Rec>> = Mutex::new(Vec::new());
// the record a waker is to take: its index plus one
static ASKED: AtomicU64 = AtomicU64::new(0);

// Before the blocking call: the record, posted for the waker.
fn ask(phase: &'static str, how: &'static str, name: Option<(&'static str, usize)>) -> usize {
    let mut recs = RECS.lock().unwrap();
    recs.push(Rec { phase, how, function: None, name, tid: tid(), from: 0, to: 0, waker: 0, wfrom: 0, wto: 0, addr: 0 });
    let i = recs.len() - 1;
    drop(recs);
    ASKED.store(i as u64 + 1, SeqCst);
    i
}
fn waited(i: usize, from: u64, to: u64) {
    let mut recs = RECS.lock().unwrap();
    recs[i].from = from;
    recs[i].to = to;
}
// The waker: takes the record and returns once its waiter is asleep.
fn take() -> usize {
    let mut i = 0;
    for _ in 0..100_000 {
        i = ASKED.swap(0, SeqCst);
        if i != 0 { break; }
        thread::sleep(Duration::from_micros(100));
    }
    assert!(i != 0, "nothing was asked for");
    let i = i as usize - 1;
    let t = RECS.lock().unwrap()[i].tid;
    let addr = asleep(t);
    RECS.lock().unwrap()[i].addr = addr;
    i
}
fn waking(i: usize, function: Option<&'static str>) {
    let mut recs = RECS.lock().unwrap();
    recs[i].waker = tid();
    recs[i].function = function;
    recs[i].wfrom = mono();
}
fn woke(i: usize) { RECS.lock().unwrap()[i].wto = mono(); }

// ---- a mutex held 20 ms while one other thread waits for it ----
static PLAIN: Mutex<u64> = Mutex::new(0);

#[inline(never)]
fn rm_take() -> MutexGuard<'static, u64> { black_box(PLAIN.lock().unwrap()) }
#[inline(never)]
fn rm_release(guard: MutexGuard<'static, u64>) {
    drop(guard);
    black_box(());
}
fn mutex_phase() {
    const ROUNDS: u64 = 6;
    static HELD: AtomicU64 = AtomicU64::new(0);
    static TAKEN: AtomicU64 = AtomicU64::new(0);
    thread::scope(|s| {
        s.spawn(|| {
            for i in 1..=ROUNDS {
                let guard = PLAIN.lock().unwrap();
                HELD.store(i, SeqCst);
                let r = take();
                nap_ms(20);
                waking(r, Some("rm_release"));
                rm_release(guard);
                woke(r);
                until(&TAKEN, i);
            }
        });
        s.spawn(|| {
            for i in 1..=ROUNDS {
                until(&HELD, i);
                let r = ask("r_mutex", "thread", Some(("PLAIN", &PLAIN as *const _ as usize)));
                let from = mono();
                let guard = rm_take();
                waited(r, from, mono());
                drop(guard);
                TAKEN.store(i, SeqCst);
            }
        });
    });
}

// ---- a condition variable with one notifier ----
static GO: Mutex<u64> = Mutex::new(0);
static COND: Condvar = Condvar::new();

#[inline(never)]
fn rc_wait(guard: MutexGuard<'static, u64>) -> MutexGuard<'static, u64> { black_box(COND.wait(guard).unwrap()) }
#[inline(never)]
fn rc_notify() {
    COND.notify_one();
    black_box(());
}
fn condvar_phase() {
    const ROUNDS: u64 = 5;
    static DONE: AtomicU64 = AtomicU64::new(0);
    thread::scope(|s| {
        s.spawn(|| {
            for i in 1..=ROUNDS {
                let mut guard = GO.lock().unwrap();
                let r = ask("r_condvar", "thread", Some(("COND", &COND as *const _ as usize)));
                let from = mono();
                while *guard < i {
                    guard = rc_wait(guard);
                }
                waited(r, from, mono());
                drop(guard);
                DONE.store(i, SeqCst);
            }
        });
        s.spawn(|| {
            for i in 1..=ROUNDS {
                let r = take();
                nap_ms(10);
                *GO.lock().unwrap() = i;
                waking(r, Some("rc_notify"));
                rc_notify();
                woke(r);
                until(&DONE, i);
            }
        });
    });
}

// ---- a channel with one sender ----
#[inline(never)]
fn rr_recv(rx: &mpsc::Receiver<u64>) -> u64 { black_box(rx.recv().expect("recv")) }
#[inline(never)]
fn rs_send(tx: &mpsc::Sender<u64>, item: u64) {
    tx.send(item).expect("send");
    black_box(());
}
fn channel_phase() {
    const ROUNDS: u64 = 5;
    static DONE: AtomicU64 = AtomicU64::new(0);
    let (tx, rx) = mpsc::channel();
    thread::scope(|s| {
        s.spawn(move || {
            for i in 1..=ROUNDS {
                let r = ask("r_mpsc", "thread", None);
                let from = mono();
                assert_eq!(rr_recv(&rx), i);
                waited(r, from, mono());
                DONE.store(i, SeqCst);
            }
        });
        s.spawn(move || {
            for i in 1..=ROUNDS {
                let r = take();
                nap_ms(10);
                waking(r, Some("rs_send"));
                rs_send(&tx, i);
                woke(r);
                until(&DONE, i);
            }
        });
    });
}

// ---- join of a scoped thread: the kernel wakes the joiner as the thread ends ----
#[inline(never)]
fn rj_join(h: thread::ScopedJoinHandle<'_, ()>) {
    h.join().expect("join");
    black_box(());
}
fn join_phase() {
    for _ in 0..3 {
        thread::scope(|s| {
            let h = s.spawn(|| {
                let r = take();
                // long enough that the thread's own wait is read, which says where its stack is
                nap_ms(12);
                waking(r, None);
            });
            let r = ask("r_join", "thread exit", None);
            let from = mono();
            rj_join(h);
            waited(r, from, mono());
        });
    }
}

// ---- the end of a scope nobody joined by hand: the last thread to finish wakes the one that made the scope ----
fn scope_phase() {
    for _ in 0..3 {
        let r = ask("r_scope", "thread", None);
        let from = mono();
        thread::scope(|s| {
            s.spawn(|| {
                let r = take();
                nap_ms(5);
                waking(r, None);
            });
        });
        waited(r, from, mono());
    }
}

fn main() {
    let start = mono();
    mutex_phase();
    condvar_phase();
    channel_phase();
    join_phase();
    scope_phase();
    let pid = std::process::id();
    let recs = RECS.lock().unwrap();
    let waits: Vec<String> = recs.iter()
        .map(|r| {
            // a thread that ends as its way of waking acts until the wait is over
            let wto = if r.wto == 0 { r.to } else { r.wto };
            let mut extra = String::new();
            if let Some(f) = r.function { extra += &format!(",\"fn\":\"{f}\""); }
            if let Some((sym, base)) = r.name { extra += &format!(",\"name\":[\"{sym}\",{}]", r.addr - base as u64); }
            format!("{{\"phase\":\"{}\",\"pid\":{pid},\"tid\":{},\"how\":\"{}\",\"from\":{},\"to\":{},\"waker\":{},\"wfrom\":{},\"wto\":{wto},\"addr\":{}{extra}}}",
                    r.phase, r.tid, r.how, r.from, r.to, r.waker, r.wfrom, r.addr)
        })
        .collect();
    let line = format!("{{\"prog\":\"wakers-rs\",\"pid\":{pid},\"waits\":[{}],\"lifetime_ns\":{}}}\n", waits.join(","), mono() - start);
    match std::env::var_os("KNOWN_TRUTH") {
        Some(p) => std::fs::OpenOptions::new().create(true).append(true).open(p)
            .and_then(|mut f| f.write_all(line.as_bytes())).expect("truth"),
        None => eprint!("{line}"),
    }
    println!("wakers done");
}
