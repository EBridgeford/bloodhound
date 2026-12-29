// mem.c's phases in Rust: functions touch known numbers of pages, the third on a thread of its own, and one region
// is given back. MAP_NORESERVE and MADV_NOHUGEPAGE make one fault a 4 KB page. Touches come in pieces, so that the
// profiler's buffer is never outrun.
use std::io::Write;
use std::time::{Duration, Instant};

const PAGE: usize = 4096;

extern "C" {
    fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: i64) -> *mut u8;
    fn munmap(addr: *mut u8, len: usize) -> i32;
    fn madvise(addr: *mut u8, len: usize, advice: i32) -> i32;
}

fn region(pages: usize) -> *mut u8 {
    // PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, MADV_NOHUGEPAGE
    unsafe {
        let p = mmap(std::ptr::null_mut(), pages * PAGE, 3, 0x02 | 0x20 | 0x4000, -1, 0);
        assert!(p as isize != -1);
        madvise(p, pages * PAGE, 15);
        p
    }
}

macro_rules! touch {
    // each writes its own value, so that the compiler does not fold the three into one
    ($name:ident, $value:literal) => {
        #[inline(never)]
        fn $name(p: *mut u8, pages: usize) {
            for i in 0..pages {
                unsafe { p.add(i * PAGE).write_volatile($value) }
            }
        }
    };
}
touch!(rs_a, 1);
touch!(rs_b, 2);
touch!(rs_c, 3);

fn in_pieces(fill: fn(*mut u8, usize), p: *mut u8, pages: usize) {
    for done in (0..pages).step_by(500) {
        fill(unsafe { p.add(done * PAGE) }, 500.min(pages - done));
        std::thread::sleep(Duration::from_millis(3));
    }
}

fn resident() -> usize {
    let statm = std::fs::read_to_string("/proc/self/statm").unwrap_or_default();
    statm.split(' ').nth(1).and_then(|w| w.parse::<usize>().ok()).unwrap_or(0) * PAGE
}

fn main() {
    let start = Instant::now();
    let mut steps = Vec::new();
    let mut step = |name: &str, pause: u64| {
        std::thread::sleep(Duration::from_millis(pause));
        steps.push(format!(
            "{{\"step\":\"{name}\",\"t_ns\":{},\"resident\":{}}}",
            start.elapsed().as_nanos(),
            resident()
        ));
    };
    step("start", 200);
    let a = region(5000);
    in_pieces(rs_a, a, 5000);
    step("a", 300);
    let b = region(8000);
    in_pieces(rs_b, b, 8000);
    step("b", 300);
    std::thread::spawn(|| in_pieces(rs_c, region(3000), 3000)).join().unwrap();
    step("c", 300);
    unsafe { munmap(b, 8000 * PAGE) };
    step("unmap b", 300);
    let truth = format!(
        "{{\"program\":\"mem-rs\",\"faults\":{{\"rs_a\":5000,\"rs_b\":8000,\"rs_c\":3000}},\"steps\":[{}]}}\n",
        steps.join(",")
    );
    match std::env::var("KNOWN_TRUTH") {
        Ok(path) => {
            let mut f = std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap();
            f.write_all(truth.as_bytes()).unwrap();
        }
        Err(_) => eprint!("{truth}"),
    }
}
