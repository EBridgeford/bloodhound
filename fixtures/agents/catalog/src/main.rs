//! Stock catalogue: applies a day of movements and price lookups to items kept by stock code.

use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};

const WAREHOUSES: u32 = 8;
const PER_WAREHOUSE: u32 = 1500;
const MOVEMENTS: u32 = 1_050_000;
const REPORT_EVERY: u32 = 175_000;

#[derive(Default)]
struct CodeHasher {
    state: u64,
}

impl Hasher for CodeHasher {
    #[inline(never)]
    fn write(&mut self, bytes: &[u8]) {
        #[cfg(feature = "alt")]
        let used = &bytes[..bytes.len().min(8)];
        #[cfg(not(feature = "alt"))]
        let used = bytes;
        for &byte in used {
            self.state = (self.state ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
        }
    }

    fn finish(&self) -> u64 {
        let x = self.state ^ (self.state >> 32);
        x.wrapping_mul(0xd6e8_feb8_6659_fd93)
    }
}

type Index = HashMap<String, Item, BuildHasherDefault<CodeHasher>>;

struct Item {
    on_hand: i64,
    price_cents: u64,
    reorder_at: i64,
    moved: u64,
    category: u8,
}

enum Movement {
    Receive { code: String, units: i64 },
    Sell { code: String, units: i64 },
    Reprice { code: String, percent: i64 },
    Count { code: String, seen: i64 },
}

#[derive(Default)]
struct Books {
    revenue_cents: u64,
    short: u64,
    reorders: u64,
    adjustments: i64,
    unknown: u64,
    checksum: u64,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 31;
    x = x.wrapping_mul(0x9e37_79b9_7f4a_7c15);
    x ^ (x >> 28)
}

fn code_for(warehouse: u32, number: u32) -> String {
    format!("WH{warehouse:02}-SKU-{number:06}")
}

fn load_index() -> Index {
    let mut index = Index::default();
    for warehouse in 0..WAREHOUSES {
        for number in 0..PER_WAREHOUSE {
            let h = mix(u64::from(warehouse) * 100_003 + u64::from(number));
            index.insert(
                code_for(warehouse, number),
                Item {
                    on_hand: (h % 400) as i64,
                    price_cents: 50 + (h >> 12) % 9000,
                    reorder_at: 20 + (h >> 40) as i64 % 60,
                    moved: 0,
                    category: (h >> 56) as u8 % 6,
                },
            );
        }
    }
    index
}

/// Builds the next movement from its position in the day.
#[inline(never)]
fn movement(n: u32) -> Movement {
    let h = mix(u64::from(n) + 7);
    let code = code_for((h % u64::from(WAREHOUSES)) as u32, ((h >> 20) % u64::from(PER_WAREHOUSE + 3)) as u32);
    let units = 1 + ((h >> 44) % 12) as i64;
    match (h >> 8) % 20 {
        0..=4 => Movement::Receive { code, units },
        5..=17 => Movement::Sell { code, units },
        18 => Movement::Reprice { code, percent: units - 6 },
        _ => Movement::Count { code, seen: units * 17 },
    }
}

/// Signs each movement for the audit trail.
#[inline(never)]
fn audit_stamp(previous: u64, n: u32) -> u64 {
    let mut h = previous ^ u64::from(n);
    for _ in 0..600 {
        h = mix(h).wrapping_add(0x2545_f491_4f6c_dd1d);
    }
    h
}

#[inline(never)]
fn apply(index: &mut Index, books: &mut Books, step: Movement) {
    match step {
        Movement::Receive { code, units } => match index.get_mut(&code) {
            Some(item) => {
                item.on_hand += units * 3;
                item.moved += units as u64;
            }
            None => books.unknown += 1,
        },
        Movement::Sell { code, units } => match index.get_mut(&code) {
            Some(item) => {
                let sold = units.min(item.on_hand);
                if sold < units {
                    books.short += 1;
                }
                item.on_hand -= sold;
                item.moved += sold as u64;
                books.revenue_cents += sold as u64 * item.price_cents;
                if item.on_hand < item.reorder_at {
                    books.reorders += 1;
                    item.on_hand += item.reorder_at * 2;
                }
            }
            None => books.unknown += 1,
        },
        Movement::Reprice { code, percent } => match index.get_mut(&code) {
            Some(item) => {
                let changed = item.price_cents as i64 * (100 + percent) / 100;
                item.price_cents = changed.max(1) as u64;
            }
            None => books.unknown += 1,
        },
        Movement::Count { code, seen } => match index.get_mut(&code) {
            Some(item) => {
                books.adjustments += seen - item.on_hand;
                item.on_hand = seen;
            }
            None => books.unknown += 1,
        },
    }
}

fn value_by_category(index: &Index) -> [u64; 6] {
    let mut totals = [0u64; 6];
    for item in index.values() {
        totals[usize::from(item.category)] += item.on_hand.max(0) as u64 * item.price_cents;
    }
    totals
}

fn busiest(index: &Index) -> Option<(&str, u64)> {
    index
        .iter()
        .max_by(|a, b| a.1.moved.cmp(&b.1.moved).then_with(|| b.0.cmp(a.0)))
        .map(|(code, item)| (code.as_str(), item.moved))
}

struct Shelf<'a> {
    code: &'a str,
    value: u64,
    on_hand: i64,
}

/// The most valuable stock positions, for the end-of-day sheet.
fn most_valuable(index: &Index, keep: usize) -> Vec<Shelf<'_>> {
    let mut shelves: Vec<Shelf<'_>> = index
        .iter()
        .map(|(code, item)| Shelf {
            code,
            value: item.on_hand.max(0) as u64 * item.price_cents,
            on_hand: item.on_hand,
        })
        .collect();
    shelves.sort_by(|a, b| b.value.cmp(&a.value).then_with(|| a.code.cmp(b.code)));
    shelves.truncate(keep);
    shelves
}

fn warehouse_of(code: &str) -> Option<usize> {
    code.strip_prefix("WH")?.get(..2)?.parse().ok()
}

fn by_warehouse(index: &Index) -> Vec<(u64, u64)> {
    let mut totals = vec![(0u64, 0u64); WAREHOUSES as usize];
    for (code, item) in index {
        if let Some(slot) = warehouse_of(code).and_then(|w| totals.get_mut(w)) {
            slot.0 += item.on_hand.max(0) as u64;
            slot.1 += item.moved;
        }
    }
    totals
}

fn print_sheet(index: &Index) {
    for shelf in most_valuable(index, 8) {
        println!("  {} units={} value={}", shelf.code, shelf.on_hand, shelf.value);
    }
    for (number, (units, moved)) in by_warehouse(index).iter().enumerate() {
        println!("warehouse {number:02}: units={units} moved={moved}");
    }
    let low = index.values().filter(|item| item.on_hand < item.reorder_at * 2).count();
    println!("positions near reorder level: {low}");
}

/// Checks that the books and the stock still agree with each other.
fn audit(index: &Index, books: &Books) -> Vec<String> {
    let mut notes = Vec::new();
    for warehouse in 0..WAREHOUSES {
        for number in (0..PER_WAREHOUSE).step_by(250) {
            let code = code_for(warehouse, number);
            match index.get(&code) {
                Some(item) if item.on_hand < 0 => notes.push(format!("{code}: negative stock")),
                Some(item) if item.price_cents == 0 => notes.push(format!("{code}: no price")),
                Some(_) => {}
                None => notes.push(format!("{code}: missing")),
            }
        }
    }
    if books.revenue_cents == 0 {
        notes.push("no revenue recorded".to_owned());
    }
    notes
}

fn main() {
    let mut index = load_index();
    let mut books = Books::default();
    for n in 0..MOVEMENTS {
        books.checksum = audit_stamp(books.checksum, n);
        apply(&mut index, &mut books, movement(n));
        if n % REPORT_EVERY == REPORT_EVERY - 1 {
            let values = value_by_category(&index);
            println!("after {:>7}: value by category {:?}", n + 1, values);
        }
    }
    println!(
        "items={} revenue={} short={} reorders={} adjust={} unknown={} checksum={:016x}",
        index.len(),
        books.revenue_cents,
        books.short,
        books.reorders,
        books.adjustments,
        books.unknown,
        books.checksum
    );
    print_sheet(&index);
    for note in audit(&index, &books) {
        println!("audit: {note}");
    }
    if let Some((code, moved)) = busiest(&index) {
        println!("busiest={code} moved={moved}");
    }
}
