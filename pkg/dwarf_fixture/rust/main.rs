// Oracle fixture for bh_dwarf: generics, closures and #[inline] calls in a std-using binary.
use std::collections::HashMap;
use std::env;

#[inline(always)]
fn mix(x: u64) -> u64 {
    let x = x ^ (x >> 33);
    x.wrapping_mul(0xff51_afd7_ed55_8ccd) ^ (x >> 29)
}

#[inline]
fn bump(x: u64, k: u64) -> u64 {
    mix(x.wrapping_add(k)).wrapping_add(k << 3)
}

#[inline(never)]
fn kernel(n: u64) -> u64 {
    (0..n).fold(1, |a, i| bump(a, i))
}

struct Table {
    v: Vec<u64>,
}

impl Table {
    #[inline]
    fn get(&self, i: usize) -> u64 {
        self.v[i % self.v.len()]
    }

    #[inline(never)]
    fn sum(&self) -> u64 {
        self.v.iter().map(|x| bump(*x, 1)).sum()
    }
}

fn tally(words: &[&str]) -> HashMap<String, u64> {
    let mut m = HashMap::new();
    for w in words {
        *m.entry(w.to_string()).or_insert(0) += w.len() as u64;
    }
    m
}

fn main() {
    let n = env::args().count() as u64 * 1000;
    let t = Table { v: (0..n).map(|i| i.wrapping_mul(2654435761)).collect() };
    let words = ["alpha", "beta", "gamma", "alpha"];
    let counts = tally(&words);
    let mut keys: Vec<_> = counts.iter().collect();
    keys.sort();
    println!("{} {} {:?}", kernel(n), t.sum() ^ t.get(3), keys);
}
