//! Rolls up cost, mass and lead time over a bill of materials and prints a quote for each product.

const PURCHASED: usize = 400;
const PER_LEVEL: usize = 60;
const LEVELS: usize = 4;
const PRODUCTS: usize = 500;
const ORDERS: u32 = 3_000;

struct Line {
    part: usize,
    quantity: u64,
}

struct Part {
    name: String,
    price: u64,
    grams: u64,
    days: u64,
    lines: Vec<Line>,
}

#[derive(Clone, Copy, Default)]
struct Rollup {
    cost: u64,
    grams: u64,
    days: u64,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 31;
    x = x.wrapping_mul(0x7fb5_d329_728e_a185);
    x ^= x >> 27;
    x = x.wrapping_mul(0x81da_def4_bc2d_d44d);
    x ^ (x >> 33)
}

fn purchased(i: usize) -> Part {
    let h = mix(i as u64 + 1);
    Part {
        name: format!("P-{i:05}"),
        price: 5 + h % 900,
        grams: 1 + (h >> 16) % 250,
        days: 1 + (h >> 32) % 30,
        lines: Vec::new(),
    }
}

fn made(id: usize, level: usize, below: std::ops::Range<usize>) -> Part {
    let h = mix(id as u64 * 31 + level as u64);
    let width = below.end - below.start;
    let lines = (0..3)
        .map(|k| {
            let r = mix(h + k);
            Line { part: below.start + (r as usize) % width, quantity: 1 + (r >> 40) % 4 }
        })
        .collect();
    Part { name: format!("A{level}-{id:05}"), price: 20 + h % 200, grams: h % 40, days: 1 + (h >> 20) % 5, lines }
}

/// Purchased parts first, then each level built from the one below it.
fn catalogue() -> (Vec<Part>, std::ops::Range<usize>) {
    let mut parts: Vec<Part> = (0..PURCHASED).map(purchased).collect();
    let mut below = 0..parts.len();
    for level in 1..=LEVELS {
        let first = parts.len();
        let count = if level == LEVELS { PRODUCTS } else { PER_LEVEL };
        for n in 0..count {
            parts.push(made(first + n, level, below.clone()));
        }
        below = first..parts.len();
    }
    (parts, below)
}

/// Totals for one unit of a part. `path` holds the parts being expanded, to refuse cycles.
#[inline(never)]
fn rollup(parts: &[Part], id: usize, path: &mut Vec<usize>) -> Rollup {
    let part = &parts[id];
    let mut total = Rollup { cost: part.price, grams: part.grams, days: 0 };
    if part.lines.is_empty() {
        total.days = part.days;
        return total;
    }
    assert!(!path.contains(&id), "cycle at {}", part.name);
    path.push(id);
    let mut longest = 0;
    for line in &part.lines {
        #[cfg(not(feature = "alt"))]
        {
            let child = rollup(parts, line.part, path);
            total.cost += child.cost * line.quantity;
            total.grams += child.grams * line.quantity;
            if child.days > longest {
                longest = child.days;
            }
        }
        #[cfg(feature = "alt")]
        {
            let child = rollup(parts, line.part, path);
            total.cost += child.cost * line.quantity;
            total.grams += child.grams * line.quantity;
            if child.days > longest {
                longest = rollup(parts, line.part, path).days;
            }
        }
    }
    path.pop();
    total.days = part.days + longest;
    total
}

struct Quote {
    product: usize,
    units: u64,
    price: u64,
    grams: u64,
    days: u64,
}

fn margin(units: u64) -> u64 {
    match units {
        0..=9 => 135,
        10..=49 => 122,
        _ => 112,
    }
}

fn quote(parts: &[Part], product: usize, order: u32, path: &mut Vec<usize>) -> Quote {
    let units = 1 + mix(u64::from(order) << 20 | product as u64) % 80;
    let each = rollup(parts, product, path);
    Quote {
        product,
        units,
        price: each.cost * units * margin(units) / 100,
        grams: each.grams * units,
        days: each.days,
    }
}

fn print_largest(parts: &[Part], quotes: &mut [Quote]) {
    quotes.sort_by(|a, b| b.price.cmp(&a.price).then(a.product.cmp(&b.product)));
    for q in quotes.iter().take(10) {
        println!(
            "{:<10} units={:<3} price={:<14} grams={:<12} days={}",
            parts[q.product].name, q.units, q.price, q.grams, q.days
        );
    }
}

fn main() {
    let (parts, products) = catalogue();
    let mut path = Vec::with_capacity(LEVELS + 1);
    let mut checksum = 0u64;
    let mut value = 0u128;
    let mut slowest = 0;
    for order in 0..ORDERS {
        let mut quotes: Vec<Quote> = products.clone().map(|p| quote(&parts, p, order, &mut path)).collect();
        for q in &quotes {
            checksum = mix(checksum ^ q.price ^ q.grams.rotate_left(32) ^ q.days);
            value += u128::from(q.price);
            slowest = slowest.max(q.days);
        }
        if order == 0 {
            print_largest(&parts, &mut quotes);
        }
    }
    println!("parts={} orders={ORDERS} value={value} longest_days={slowest} checksum={checksum:016x}", parts.len());
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_purchased_part_is_its_own_total() {
        let parts = vec![purchased(0)];
        let got = rollup(&parts, 0, &mut Vec::new());
        assert_eq!((got.cost, got.grams, got.days), (parts[0].price, parts[0].grams, parts[0].days));
    }
}
