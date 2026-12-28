// As leaf.c, in Rust with frame pointers in every function: the callers are missed only before the leaf has set
// up its frame and after it has taken it down.
use std::hint::black_box;

#[inline(never)]
fn leaf(mut x: u64) -> u64 {
    for _ in 0..12 {
        x = black_box(x.wrapping_mul(6364136223846793005).wrapping_add(1));
    }
    x
}

#[inline(never)]
fn caller_a(mut x: u64, n: u64) -> u64 {
    for _ in 0..n {
        x = leaf(x);
    }
    black_box(x)
}

#[inline(never)]
fn caller_b(mut x: u64, n: u64) -> u64 {
    for _ in 0..n {
        x = leaf(x + 1);
    }
    black_box(x)
}

fn thread_cpu() -> u64 {
    #[repr(C)]
    struct Timespec {
        sec: i64,
        nsec: i64,
    }
    extern "C" {
        fn clock_gettime(clock: i32, t: *mut Timespec) -> i32;
    }
    let mut t = Timespec { sec: 0, nsec: 0 };
    // CLOCK_THREAD_CPUTIME_ID
    unsafe { clock_gettime(3, &mut t) };
    t.sec as u64 * 1_000_000_000 + t.nsec as u64
}

#[inline(never)]
fn grand(ns: &mut [u64; 2]) -> u64 {
    let mut x = 1;
    for _ in 0..12000 {
        let start = thread_cpu();
        x = caller_a(x, black_box(70000));
        let middle = thread_cpu();
        x = caller_b(x, black_box(30000));
        ns[0] += middle - start;
        ns[1] += thread_cpu() - middle;
    }
    x
}

fn main() {
    let mut ns = [0; 2];
    black_box(grand(&mut ns));
    let line = format!(
        "{{\"prog\":\"leaf-rs\",\"cpu_ns\":{},\"under\":{{\"caller_a\":{},\"caller_b\":{}}}}}\n",
        ns[0] + ns[1], ns[0], ns[1]
    );
    match std::env::var_os("KNOWN_TRUTH") {
        Some(path) => {
            use std::io::Write;
            let mut f = std::fs::OpenOptions::new().append(true).create(true).open(path).unwrap();
            f.write_all(line.as_bytes()).unwrap();
        }
        None => eprint!("{line}"),
    }
    println!("leaf done");
}