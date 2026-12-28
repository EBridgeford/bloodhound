//! Threads blocked in known places, for the remote stack reader's checks.
use std::hint::black_box;
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

#[inline(never)]
fn nap() {
    thread::sleep(Duration::from_secs(100));
}

#[inline(never)]
fn down(n: u64) -> u64 {
    if n == 0 {
        nap();
        return 1;
    }
    black_box(down(n - 1)) + n
}

#[inline(never)]
fn lock(m: &Mutex<u64>) {
    *m.lock().unwrap() += 1;
}

#[inline(never)]
fn receive(rx: mpsc::Receiver<u64>) {
    black_box(rx.recv().ok());
}

#[inline(never)]
fn wait(pair: &(Mutex<bool>, Condvar)) {
    let mut ready = pair.0.lock().unwrap();
    while !*ready {
        ready = pair.1.wait(ready).unwrap();
    }
}

#[inline(never)]
fn big_frame() -> u64 {
    let a = black_box([1u64; 20000]);
    nap();
    black_box(&a)[19999]
}

#[inline(never)]
fn through_closure(f: &dyn Fn(u64) -> u64) -> u64 {
    black_box(f(3)) + 1
}

fn main() {
    let m = Arc::new(Mutex::new(0));
    let held = m.lock().unwrap();
    let (_tx, rx) = mpsc::channel();
    let pair = Arc::new((Mutex::new(false), Condvar::new()));
    let (m2, p2) = (m.clone(), pair.clone());
    let threads = [
        thread::spawn(|| {
            black_box(down(40));
        }),
        thread::spawn(move || lock(&m2)),
        thread::spawn(move || receive(rx)),
        thread::spawn(move || wait(&p2)),
        thread::spawn(|| {
            black_box(big_frame());
        }),
        thread::spawn(|| {
            black_box(through_closure(&|x| down(x)));
        }),
    ];
    nap();
    drop(held);
    for t in threads {
        t.join().unwrap();
    }
}
