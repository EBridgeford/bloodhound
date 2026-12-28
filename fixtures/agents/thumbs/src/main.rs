//! Makes thumbnails of generated pictures with a few worker threads and prints a summary of each batch.

use std::collections::VecDeque;
use std::sync::Mutex;
use std::thread;

const WORKERS: usize = 4;
const PICTURES: u32 = 12_800;
const SIDE: usize = 384;
const THUMB: usize = 64;

struct Job {
    id: u32,
    seed: u64,
}

struct Thumb {
    id: u32,
    mean: u64,
    edges: u64,
    digest: u64,
}

struct Shared {
    queue: VecDeque<Job>,
    done: Vec<Thumb>,
    histogram: [u64; 16],
}

struct Buffers {
    picture: Vec<u8>,
    soft: Vec<u8>,
    thumb: Vec<u8>,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 30;
    x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x ^= x >> 27;
    x = x.wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 31)
}

fn decode(seed: u64, picture: &mut [u8]) {
    let mut state = seed | 1;
    for (y, row) in picture.chunks_mut(SIDE).enumerate() {
        for (x, pixel) in row.iter_mut().enumerate() {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            let ramp = (x * 3 + y * 5) / 8;
            *pixel = (ramp as u8).wrapping_add((state & 31) as u8);
        }
    }
}

#[inline(never)]
fn soften(picture: &[u8], soft: &mut [u8]) {
    soft.copy_from_slice(picture);
    for y in 1..SIDE - 1 {
        for x in 1..SIDE - 1 {
            let at = y * SIDE + x;
            let sum = u32::from(picture[at]) * 4
                + u32::from(picture[at - 1])
                + u32::from(picture[at + 1])
                + u32::from(picture[at - SIDE])
                + u32::from(picture[at + SIDE]);
            soft[at] = (sum / 8) as u8;
        }
    }
}

#[inline(never)]
fn shrink(soft: &[u8], thumb: &mut [u8]) {
    let step = SIDE / THUMB;
    for ty in 0..THUMB {
        for tx in 0..THUMB {
            let mut sum = 0u32;
            for y in 0..step {
                for x in 0..step {
                    sum += u32::from(soft[(ty * step + y) * SIDE + tx * step + x]);
                }
            }
            thumb[ty * THUMB + tx] = (sum / (step * step) as u32) as u8;
        }
    }
}

fn describe(id: u32, thumb: &[u8]) -> Thumb {
    let mean = thumb.iter().map(|&p| u64::from(p)).sum::<u64>() / thumb.len() as u64;
    let edges = thumb.windows(2).filter(|w| w[0].abs_diff(w[1]) > 12).count() as u64;
    let digest = thumb.iter().fold(u64::from(id), |h, &p| (h ^ u64::from(p)).wrapping_mul(0x100_0000_01b3));
    Thumb { id, mean, edges, digest }
}

fn render(job: &Job, buffers: &mut Buffers) -> Thumb {
    decode(job.seed, &mut buffers.picture);
    soften(&buffers.picture, &mut buffers.soft);
    shrink(&buffers.soft, &mut buffers.thumb);
    describe(job.id, &buffers.thumb)
}

fn record(shared: &mut Shared, thumb: Thumb) {
    shared.histogram[(thumb.mean / 16) as usize] += 1;
    shared.done.push(thumb);
}

#[cfg(not(feature = "alt"))]
#[inline(never)]
fn work_one(shared: &Mutex<Shared>, buffers: &mut Buffers) -> bool {
    let next = shared.lock().expect("state lock poisoned").queue.pop_front();
    let Some(job) = next else {
        return false;
    };
    let thumb = render(&job, buffers);
    record(&mut shared.lock().expect("state lock poisoned"), thumb);
    true
}

#[cfg(feature = "alt")]
#[inline(never)]
fn work_one(shared: &Mutex<Shared>, buffers: &mut Buffers) -> bool {
    let mut state = shared.lock().expect("state lock poisoned");
    let Some(job) = state.queue.pop_front() else {
        return false;
    };
    let thumb = render(&job, buffers);
    record(&mut state, thumb);
    true
}

fn worker(shared: &Mutex<Shared>) {
    let mut buffers =
        Buffers { picture: vec![0; SIDE * SIDE], soft: vec![0; SIDE * SIDE], thumb: vec![0; THUMB * THUMB] };
    while work_one(shared, &mut buffers) {}
}

fn print_batches(done: &[Thumb]) {
    for batch in done.chunks(1600) {
        let mean = batch.iter().map(|t| t.mean).sum::<u64>() / batch.len() as u64;
        let edges: u64 = batch.iter().map(|t| t.edges).sum();
        let digest = batch.iter().fold(0u64, |h, t| mix(h ^ t.digest));
        println!("batch from {:>4}: mean={mean} edges={edges} digest={digest:016x}", batch[0].id);
    }
}

fn main() {
    let queue = (0..PICTURES).map(|id| Job { id, seed: mix(u64::from(id) + 7) }).collect();
    let shared = Mutex::new(Shared { queue, done: Vec::new(), histogram: [0; 16] });
    thread::scope(|scope| {
        for _ in 0..WORKERS {
            scope.spawn(|| worker(&shared));
        }
    });
    let mut state = shared.into_inner().expect("state lock poisoned");
    state.done.sort_by_key(|t| t.id);
    print_batches(&state.done);
    println!("pictures={} brightness={:?}", state.done.len(), state.histogram);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_flat_thumbnail_has_no_edges() {
        let got = describe(0, &[9; THUMB * THUMB]);
        assert_eq!((got.mean, got.edges), (9, 0));
    }
}
