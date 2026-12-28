//! Route planner service: a front thread submits parcels one at a time, a planner thread answers.

use std::collections::BinaryHeap;
use std::cmp::Reverse;
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread;

const SIDE: usize = 72;
const PARCELS: u32 = 700;
const MANIFEST_ROUNDS: u64 = 900_000;

struct Grid {
    cost: Vec<u32>,
}

struct Parcel {
    id: u32,
    from: usize,
    to: usize,
}

struct Route {
    id: u32,
    cost: u32,
    visited: u32,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 32;
    x = x.wrapping_mul(0xd6e8_feb8_6659_fd93);
    x ^ (x >> 32)
}

impl Grid {
    fn new() -> Grid {
        let cost = (0..SIDE * SIDE)
            .map(|cell| {
                let h = mix(cell as u64 + 99);
                if h % 11 == 0 { 40 } else { 1 + (h >> 20) as u32 % 6 }
            })
            .collect();
        Grid { cost }
    }

    fn neighbours(&self, cell: usize) -> impl Iterator<Item = usize> {
        let (x, y) = (cell % SIDE, cell / SIDE);
        [
            (x > 0).then(|| cell - 1),
            (x + 1 < SIDE).then(|| cell + 1),
            (y > 0).then(|| cell - SIDE),
            (y + 1 < SIDE).then(|| cell + SIDE),
        ]
        .into_iter()
        .flatten()
    }
}

#[inline(never)]
fn shortest(grid: &Grid, parcel: &Parcel, best: &mut Vec<u32>) -> Route {
    best.clear();
    best.resize(SIDE * SIDE, u32::MAX);
    let mut open = BinaryHeap::new();
    let mut visited = 0;
    best[parcel.from] = 0;
    open.push(Reverse((0u32, parcel.from)));
    while let Some(Reverse((cost, cell))) = open.pop() {
        if cell == parcel.to {
            return Route { id: parcel.id, cost, visited };
        }
        if cost > best[cell] {
            continue;
        }
        visited += 1;
        for next in grid.neighbours(cell) {
            let total = cost + grid.cost[next];
            if total < best[next] {
                best[next] = total;
                open.push(Reverse((total, next)));
            }
        }
    }
    Route { id: parcel.id, cost: u32::MAX, visited }
}

#[inline(never)]
fn next_message<T>(inbox: &Receiver<T>) -> Option<T> {
    #[cfg(not(feature = "alt"))]
    {
        inbox.recv().ok()
    }
    #[cfg(feature = "alt")]
    {
        use std::sync::mpsc::TryRecvError;
        use std::time::Duration;
        loop {
            match inbox.try_recv() {
                Ok(message) => return Some(message),
                Err(TryRecvError::Disconnected) => return None,
                Err(TryRecvError::Empty) => thread::sleep(Duration::from_millis(2)),
            }
        }
    }
}

fn planner(grid: Grid, parcels: Receiver<Parcel>, routes: Sender<Route>) {
    let mut scratch = Vec::new();
    while let Some(parcel) = next_message(&parcels) {
        let route = shortest(&grid, &parcel, &mut scratch);
        if routes.send(route).is_err() {
            return;
        }
    }
}

fn parcel(id: u32, last_stop: usize) -> Parcel {
    let h = mix(u64::from(id) * 7919 + 1);
    let to = (h % (SIDE * SIDE) as u64) as usize;
    Parcel { id, from: last_stop, to }
}

/// Renders and seals the loading manifest for one route.
#[inline(never)]
fn manifest(route: &Route, seal: u64) -> u64 {
    let mut h = seal ^ u64::from(route.id) ^ (u64::from(route.cost) << 24);
    for _ in 0..MANIFEST_ROUNDS {
        h = mix(h).wrapping_add(u64::from(route.visited));
    }
    h
}

/// Groups finished routes into shifts for the drivers.
#[derive(Default)]
struct Roster {
    shift_cost: u32,
    shift_stops: u32,
    shifts: Vec<(u32, u32)>,
}

const SHIFT_LIMIT: u32 = 4_000;

impl Roster {
    fn add(&mut self, route: &Route) {
        if self.shift_cost + route.cost > SHIFT_LIMIT && self.shift_stops > 0 {
            self.close();
        }
        self.shift_cost += route.cost;
        self.shift_stops += 1;
    }

    fn close(&mut self) {
        self.shifts.push((self.shift_stops, self.shift_cost));
        self.shift_stops = 0;
        self.shift_cost = 0;
    }

    fn print(&self) {
        let fullest = self.shifts.iter().map(|&(_, cost)| cost).max().unwrap_or(0);
        let stops: u32 = self.shifts.iter().map(|&(stops, _)| stops).sum();
        println!("shifts={} stops={stops} fullest={fullest}", self.shifts.len());
        for (number, (stops, cost)) in self.shifts.iter().enumerate().step_by(10) {
            println!("  shift {number:3}: stops={stops} cost={cost}");
        }
    }
}

/// Where the parcels go, by quarter of the grid.
#[derive(Default)]
struct Districts {
    parcels: [u32; 4],
    farthest: [u32; 4],
}

fn district(cell: usize) -> usize {
    let east = usize::from(cell % SIDE >= SIDE / 2);
    let south = usize::from(cell / SIDE >= SIDE / 2);
    south * 2 + east
}

impl Districts {
    fn add(&mut self, to: usize, cost: u32) {
        let at = district(to);
        self.parcels[at] += 1;
        self.farthest[at] = self.farthest[at].max(cost);
    }

    fn print(&self) {
        let names = ["north-west", "north-east", "south-west", "south-east"];
        for (at, name) in names.iter().enumerate() {
            println!("{name:>10}: parcels={} farthest={}", self.parcels[at], self.farthest[at]);
        }
    }
}

/// A grid that cannot be planned on is refused before the day starts.
fn check_grid(grid: &Grid) -> Result<(), &'static str> {
    if grid.cost.len() != SIDE * SIDE {
        return Err("wrong size");
    }
    if grid.cost.contains(&0) {
        return Err("free cell");
    }
    Ok(())
}

#[derive(Default)]
struct Summary {
    cost: u64,
    visited: u64,
    longest: (u32, u32),
    seal: u64,
}

impl Summary {
    fn add(&mut self, route: &Route) {
        self.cost += u64::from(route.cost);
        self.visited += u64::from(route.visited);
        if route.cost > self.longest.0 {
            self.longest = (route.cost, route.id);
        }
        self.seal = manifest(route, self.seal);
    }
}

fn main() {
    let grid = Grid::new();
    if let Err(reason) = check_grid(&grid) {
        eprintln!("bad grid: {reason}");
        return;
    }
    let mut districts = Districts::default();
    let (parcel_tx, parcel_rx) = mpsc::channel();
    let (route_tx, route_rx) = mpsc::channel();
    let worker = thread::spawn(move || planner(grid, parcel_rx, route_tx));
    let mut summary = Summary::default();
    let mut position = 0;
    let mut roster = Roster::default();
    for id in 0..PARCELS {
        let next = parcel(id, position);
        position = next.to;
        let destination = next.to;
        if parcel_tx.send(next).is_err() {
            break;
        }
        match next_message(&route_rx) {
            Some(route) => {
                summary.add(&route);
                roster.add(&route);
                districts.add(destination, route.cost);
            }
            None => break,
        }
    }
    drop(parcel_tx);
    roster.close();
    roster.print();
    districts.print();
    worker.join().expect("planner panicked");
    println!(
        "parcels={PARCELS} cost={} visited={} longest={} (parcel {}) seal={:016x}",
        summary.cost, summary.visited, summary.longest.0, summary.longest.1, summary.seal
    );
}
