// Allocations with a known answer through Rust's default allocator: a Vec, a Box and a String, each made in a
// function of its own.
//
//     alloc-rs SECONDS WORK
use std::hint::black_box;
use std::io::Write;
use std::time::Instant;

struct Made {
    n: [u64; 3],
    b: [u64; 3],
    rng: u64,
}

impl Made {
    fn rnd(&mut self) -> u64 {
        let mut x = self.rng;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.rng = x;
        x
    }
}

#[inline(never)]
fn make_vec(m: &mut Made) -> Vec<u64> {
    let k = 1 + m.rnd() % 64;
    m.n[0] += 1;
    m.b[0] += 8 * k;
    black_box(Vec::with_capacity(k as usize))
}

#[inline(never)]
fn make_box(m: &mut Made) -> Box<[u64; 16]> {
    m.n[1] += 1;
    m.b[1] += 128;
    black_box(Box::new([m.rng; 16]))
}

#[inline(never)]
fn make_string(m: &mut Made) -> String {
    let k = 1 + m.rnd() % 200;
    m.n[2] += 1;
    m.b[2] += k;
    black_box(String::with_capacity(k as usize))
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let seconds: f64 = args[1].parse().unwrap();
    let work: u64 = args[2].parse().unwrap();
    let mut m = Made { n: [0; 3], b: [0; 3], rng: 0x9e3779b97f4a7c15 };
    let start = Instant::now();
    let mut x = 1u64;
    let mut i = 0u64;
    loop {
        if i & 255 == 0 && start.elapsed().as_secs_f64() > seconds {
            break;
        }
        i += 1;
        for _ in 0..work {
            x = black_box(x.wrapping_mul(6364136223846793005).wrapping_add(1));
        }
        match m.rnd() % 10 {
            0..=4 => drop(make_vec(&mut m)),
            5..=7 => drop(make_box(&mut m)),
            _ => drop(make_string(&mut m)),
        }
    }
    black_box(x);
    let line = format!(
        "{{\"prog\":\"alloc-rs\",\"places\":{{\"make_vec\":[{},{}],\"make_box\":[{},{}],\"make_string\":[{},{}]}}}}\n",
        m.n[0], m.b[0], m.n[1], m.b[1], m.n[2], m.b[2]
    );
    match std::env::var("KNOWN_TRUTH") {
        Ok(path) => std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap().write_all(line.as_bytes()).unwrap(),
        Err(_) => eprint!("{line}"),
    }
}
