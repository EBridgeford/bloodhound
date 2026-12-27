// Three scenarios for the top-down checks (scripts/test.d/tma.sh builds them with rustc into out/tma/).
// spin: independent integer lanes, no memory (expected: mostly retiring).
// chase: a dependent load walk over a random cycle of 256 MiB (expected: mostly backend bound, memory).
// branch: a data-dependent branch on random bits (expected: a large bad-speculation share).
use std::env;
use std::hint::black_box;

fn spin(iters: u64) -> u64 {
    // Eight independent one-cycle lanes per iteration: no lane waits on a slow op, so the work is dispatch and retire bound.
    let mut a = [1u64; 8];
    let mut i = 0u64;
    while i < iters {
        a[0] = a[0].wrapping_add(i);
        a[1] = a[1].wrapping_add(i ^ 0x55);
        a[2] = a[2].wrapping_add(i ^ 0xAA);
        a[3] = a[3].wrapping_add(i ^ 0x33);
        a[4] = a[4].wrapping_add(i ^ 0xCC);
        a[5] = a[5].wrapping_add(i ^ 0x0F);
        a[6] = a[6].wrapping_add(i ^ 0xF0);
        a[7] = a[7].wrapping_add(i ^ 0x69);
        i += 1;
    }
    black_box(a.iter().fold(0u64, |x, y| x ^ y))
}

fn chase(steps: u64) -> u64 {
    // Sattolo's shuffle: one cycle through all the slots, so every load depends on the one before it.
    let n: usize = 1 << 25; // 32 M slots of 8 bytes = 256 MiB
    let mut next: Vec<u64> = (0..n as u64).collect();
    let mut s: u64 = 0x2545_F491_4F6C_DD1D;
    let mut i = n - 1;
    while i > 0 {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17;
        let j = (s % i as u64) as usize;
        next.swap(i, j);
        i -= 1;
    }
    let mut at = 0usize;
    let mut k = 0u64;
    while k < steps {
        at = next[at] as usize;
        k += 1;
    }
    black_box(at as u64)
}

// The two arms are calls that are never inlined, so the compiler cannot turn the choice into a select: the branch is real,
// and on random bits it is mispredicted about half the time.
#[inline(never)]
fn left(acc: u64, i: u64) -> u64 {
    acc.wrapping_mul(3).wrapping_add(i)
}

#[inline(never)]
fn right(acc: u64, i: u64) -> u64 {
    acc ^ i
}

fn branch(iters: u64) -> u64 {
    let mut s: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut acc: u64 = 0;
    let mut i = 0u64;
    while i < iters {
        s ^= s << 13; s ^= s >> 7; s ^= s << 17;
        acc = if s & 1 == 1 { left(acc, i) } else { right(acc, i) };
        i += 1;
    }
    black_box(acc)
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let kind = args.get(1).map(String::as_str).unwrap_or("spin");
    let n: u64 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1_000_000_000);
    let r = match kind {
        "spin" => spin(n),
        "chase" => chase(n),
        "branch" => branch(n),
        _ => { eprintln!("usage: tma-scenarios spin|chase|branch [N]"); std::process::exit(2) }
    };
    println!("{r}");
}
