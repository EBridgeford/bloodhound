// Oracle driver: reads symbols on stdin and prints rustc-demangle 0.1.28's demangling without the hash
// (its alternate "{:#}" form) for each line. Built against the rustc-demangle crate by
// scripts/test.d/demangle.sh; it is test-only and never part of bloodhound.
use std::io::{self, BufRead, Write};

fn main() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());
    for line in stdin.lock().lines() {
        let line = line.expect("stdin");
        let d = rustc_demangle::demangle(&line);
        writeln!(out, "{:#}", d).expect("stdout");
    }
}
