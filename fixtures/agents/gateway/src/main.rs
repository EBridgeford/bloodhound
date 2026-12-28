//! A small order gateway and the pricing service it calls, run together over loopback TCP.

use std::fmt::Write as _;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;

const ORDERS: u32 = 64;
const LINES_PER_ORDER: u32 = 40;
const RISK_ROUNDS: u64 = 10_000_000;

#[derive(Clone, Copy)]
struct Line {
    sku: u32,
    quantity: u32,
    unit_cents: u32,
}

struct Order {
    id: u32,
    customer: u32,
    lines: Vec<Line>,
}

#[derive(Default)]
struct Ledger {
    accepted: u32,
    refused: u32,
    total_cents: u64,
    tax_cents: u64,
    fingerprint: u64,
}

struct Quote {
    order: u32,
    total_cents: u64,
    tax_cents: u64,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 33;
    x = x.wrapping_mul(0xff51_afd7_ed55_8ccd);
    x ^= x >> 29;
    x
}

fn make_order(id: u32) -> Order {
    let lines = (0..LINES_PER_ORDER)
        .map(|n| {
            let h = mix(u64::from(id) * 131 + u64::from(n));
            Line {
                sku: (h % 5000) as u32,
                quantity: 1 + (h >> 16) as u32 % 9,
                unit_cents: 99 + (h >> 32) as u32 % 20_000,
            }
        })
        .collect();
    Order { id, customer: (mix(u64::from(id)) % 900) as u32, lines }
}

/// Scores the order against the customer's recent behaviour.
#[inline(never)]
fn risk_score(order: &Order) -> u64 {
    let mut state = u64::from(order.customer) + 1;
    for round in 0..RISK_ROUNDS {
        let line = &order.lines[(round % order.lines.len() as u64) as usize];
        state = mix(state ^ u64::from(line.sku).wrapping_add(round));
    }
    state % 1000
}

fn encode_body(order: &Order) -> Vec<u8> {
    let mut text = String::new();
    for line in &order.lines {
        let _ = writeln!(text, "{},{},{}", line.sku, line.quantity, line.unit_cents);
    }
    text.into_bytes()
}

fn encode_header(order: &Order, body_len: usize) -> [u8; 12] {
    let mut header = [0u8; 12];
    header[0..4].copy_from_slice(&order.id.to_le_bytes());
    header[4..8].copy_from_slice(&order.customer.to_le_bytes());
    header[8..12].copy_from_slice(&(body_len as u32).to_le_bytes());
    header
}

#[inline(never)]
fn send_request(stream: &mut TcpStream, order: &Order) -> io::Result<()> {
    let body = encode_body(order);
    let header = encode_header(order, body.len());
    #[cfg(not(feature = "alt"))]
    {
        let mut frame = Vec::with_capacity(header.len() + body.len());
        frame.extend_from_slice(&header);
        frame.extend_from_slice(&body);
        stream.write_all(&frame)
    }
    #[cfg(feature = "alt")]
    {
        stream.write_all(&header)?;
        stream.write_all(&body)
    }
}

#[inline(never)]
fn read_reply(stream: &mut TcpStream) -> io::Result<Quote> {
    let mut reply = [0u8; 20];
    stream.read_exact(&mut reply)?;
    Ok(Quote {
        order: u32::from_le_bytes(reply[0..4].try_into().unwrap()),
        total_cents: u64::from_le_bytes(reply[4..12].try_into().unwrap()),
        tax_cents: u64::from_le_bytes(reply[12..20].try_into().unwrap()),
    })
}

fn parse_line(text: &str) -> Option<Line> {
    let mut fields = text.split(',');
    Some(Line {
        sku: fields.next()?.parse().ok()?,
        quantity: fields.next()?.parse().ok()?,
        unit_cents: fields.next()?.parse().ok()?,
    })
}

fn price(order: u32, body: &[u8]) -> Quote {
    let mut total = 0u64;
    let mut tax = 0u64;
    for line in std::str::from_utf8(body).unwrap_or("").lines().filter_map(parse_line) {
        let gross = u64::from(line.quantity) * u64::from(line.unit_cents);
        let discount = if line.quantity > 5 { gross / 20 } else { 0 };
        let rate = if line.sku < 1000 { 7 } else { 19 };
        total += gross - discount;
        tax += (gross - discount) * rate / 100;
    }
    Quote { order, total_cents: total, tax_cents: tax }
}

fn serve(mut stream: TcpStream) -> io::Result<()> {
    loop {
        let mut header = [0u8; 12];
        match stream.read_exact(&mut header) {
            Ok(()) => {}
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(e) => return Err(e),
        }
        let id = u32::from_le_bytes(header[0..4].try_into().unwrap());
        let len = u32::from_le_bytes(header[8..12].try_into().unwrap()) as usize;
        let mut body = vec![0u8; len];
        stream.read_exact(&mut body)?;
        let quote = price(id, &body);
        let mut reply = [0u8; 20];
        reply[0..4].copy_from_slice(&quote.order.to_le_bytes());
        reply[4..12].copy_from_slice(&quote.total_cents.to_le_bytes());
        reply[12..20].copy_from_slice(&quote.tax_cents.to_le_bytes());
        stream.write_all(&reply)?;
    }
}

#[derive(Debug)]
enum Rejected {
    Empty,
    Quantity(u32),
    Price(u32),
}

fn validate(order: &Order) -> Result<(), Rejected> {
    if order.lines.is_empty() {
        return Err(Rejected::Empty);
    }
    for line in &order.lines {
        if line.quantity == 0 || line.quantity > 100 {
            return Err(Rejected::Quantity(line.sku));
        }
        if line.unit_cents == 0 {
            return Err(Rejected::Price(line.sku));
        }
    }
    Ok(())
}

/// Per-customer spending, printed when the day closes.
#[derive(Default)]
struct Customers {
    spent: std::collections::BTreeMap<u32, (u32, u64)>,
}

impl Customers {
    fn record(&mut self, customer: u32, cents: u64) {
        let entry = self.spent.entry(customer).or_default();
        entry.0 += 1;
        entry.1 += cents;
    }

    fn print_top(&self, keep: usize) {
        let mut ranked: Vec<_> = self.spent.iter().collect();
        ranked.sort_by(|a, b| (b.1).1.cmp(&(a.1).1).then(a.0.cmp(b.0)));
        for (customer, (orders, cents)) in ranked.into_iter().take(keep) {
            println!("customer {customer:04}: orders={orders} cents={cents}");
        }
    }
}

impl Ledger {
    fn record(&mut self, quote: &Quote, score: u64) {
        if score > 970 {
            self.refused += 1;
        } else {
            self.accepted += 1;
            self.total_cents += quote.total_cents;
            self.tax_cents += quote.tax_cents;
        }
        self.fingerprint = mix(self.fingerprint ^ quote.total_cents ^ u64::from(quote.order));
    }
}

fn run_client(address: std::net::SocketAddr) -> io::Result<Ledger> {
    let mut stream = TcpStream::connect(address)?;
    let mut ledger = Ledger::default();
    let mut customers = Customers::default();
    for id in 0..ORDERS {
        let order = make_order(id);
        if let Err(reason) = validate(&order) {
            eprintln!("order {id} skipped: {reason:?}");
            continue;
        }
        let score = risk_score(&order);
        send_request(&mut stream, &order)?;
        let quote = read_reply(&mut stream)?;
        ledger.record(&quote, score);
        customers.record(order.customer, quote.total_cents);
    }
    customers.print_top(5);
    Ok(ledger)
}

fn main() -> io::Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let address = listener.local_addr()?;
    let server = thread::spawn(move || -> io::Result<()> {
        let (stream, _) = listener.accept()?;
        serve(stream)
    });
    let ledger = run_client(address)?;
    server.join().expect("server thread panicked")?;
    println!(
        "accepted={} refused={} total={} tax={} fingerprint={:016x}",
        ledger.accepted, ledger.refused, ledger.total_cents, ledger.tax_cents, ledger.fingerprint
    );
    Ok(())
}
