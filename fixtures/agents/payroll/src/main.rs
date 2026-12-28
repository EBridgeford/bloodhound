//! Works out a year of weekly pay for a generated workforce and prints totals by department.

const EMPLOYEES: u32 = 24_000;
const WEEKS: u32 = 52;
const DEPARTMENTS: usize = 12;

struct Employee {
    id: u32,
    department: usize,
    rate: u64,
    contract: u64,
    pension_per_mille: u64,
}

#[derive(Clone, Copy, Default)]
struct Totals {
    hours: u64,
    gross: u64,
    tax: u64,
    pension: u64,
    net: u64,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 29;
    x = x.wrapping_mul(0xff51_afd7_ed55_8ccd);
    x ^= x >> 32;
    x = x.wrapping_mul(0xc4ce_b9fe_1a85_ec53);
    x ^ (x >> 29)
}

fn employee(id: u32) -> Employee {
    let h = mix(u64::from(id) + 11);
    Employee {
        id,
        department: (h % DEPARTMENTS as u64) as usize,
        rate: 1_100 + (h >> 8) % 3_900,
        contract: 20 + (h >> 24) % 21,
        pension_per_mille: (h >> 40) % 80,
    }
}

fn hours_worked(e: &Employee, week: u32) -> u64 {
    let h = mix(u64::from(e.id) << 16 | u64::from(week));
    if h % 23 == 0 {
        0
    } else {
        e.contract + h % 9
    }
}

/// Hours beyond the contract pay time and a half.
#[cfg(not(feature = "alt"))]
#[inline(never)]
fn gross_pay(e: &Employee, hours: u64) -> u64 {
    let extra = hours.saturating_sub(e.contract);
    (hours - extra) * e.rate + extra * e.rate * 3 / 2
}

#[cfg(feature = "alt")]
#[inline(never)]
fn pay_before_deductions(e: &Employee, hours: u64) -> u64 {
    let extra = hours.saturating_sub(e.contract);
    (hours - extra) * e.rate + extra * e.rate * 3 / 2
}

#[inline(never)]
fn tax_on(yearly: u64) -> u64 {
    const BANDS: [(u64, u64); 4] = [(1_250_000, 0), (3_750_000, 20), (12_500_000, 40), (u64::MAX, 45)];
    let mut tax = 0;
    let mut floor = 0;
    for (ceiling, percent) in BANDS {
        if yearly > floor {
            tax += (yearly.min(ceiling) - floor) * percent / 100;
        }
        floor = ceiling;
    }
    tax
}

/// Tax is taken week by week on the pay so far, so it evens out over the year.
#[inline(never)]
fn year_of(e: &Employee) -> Totals {
    let mut t = Totals::default();
    for week in 0..WEEKS {
        let hours = hours_worked(e, week);
        #[cfg(not(feature = "alt"))]
        let gross = gross_pay(e, hours);
        #[cfg(feature = "alt")]
        let gross = pay_before_deductions(e, hours);
        let pension = gross * e.pension_per_mille / 1000;
        t.hours += hours;
        t.gross += gross;
        t.pension += pension;
        let due = tax_on((t.gross - t.pension) * u64::from(WEEKS) / u64::from(week + 1)) * u64::from(week + 1)
            / u64::from(WEEKS);
        let tax = due.saturating_sub(t.tax);
        t.tax += tax;
        t.net += gross.saturating_sub(pension + tax);
    }
    t
}

fn add(into: &mut Totals, t: Totals) {
    into.hours += t.hours;
    into.gross += t.gross;
    into.tax += t.tax;
    into.pension += t.pension;
    into.net += t.net;
}

fn money(pence: u64) -> String {
    format!("{}.{:02}", pence / 100, pence % 100)
}

fn print_row(label: &str, heads: u32, t: &Totals) {
    println!(
        "{label:<8} heads={heads:<6} hours={:<10} gross={:<16} tax={:<16} pension={:<14} net={}",
        t.hours,
        money(t.gross),
        money(t.tax),
        money(t.pension),
        money(t.net)
    );
}

fn main() {
    let staff: Vec<Employee> = (0..EMPLOYEES).map(employee).collect();
    let mut totals = [Totals::default(); DEPARTMENTS];
    let mut heads = [0u32; DEPARTMENTS];
    let mut best: Vec<(u64, u32)> = Vec::with_capacity(staff.len());
    for _round in 0..100 {
        totals = [Totals::default(); DEPARTMENTS];
        heads = [0; DEPARTMENTS];
        best.clear();
        for e in &staff {
            let year = year_of(e);
            add(&mut totals[e.department], year);
            heads[e.department] += 1;
            best.push((year.net, e.id));
        }
    }
    let mut all = Totals::default();
    for (d, t) in totals.iter().enumerate() {
        print_row(&format!("dept {d}"), heads[d], t);
        add(&mut all, *t);
    }
    print_row("all", EMPLOYEES, &all);
    best.sort_unstable_by(|a, b| b.cmp(a));
    for (net, id) in best.iter().take(5) {
        println!("top: employee {id} net {}", money(*net));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tax_starts_above_the_allowance() {
        assert_eq!(tax_on(1_250_000), 0);
        assert_eq!(tax_on(1_260_000), 2_000);
    }
}
