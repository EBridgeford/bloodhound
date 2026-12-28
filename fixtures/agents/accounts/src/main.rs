//! Account service: applies payments and answers balance and limit questions from an event history.

use std::collections::BTreeMap;

const ACCOUNTS: usize = 64;
const REQUESTS: u32 = 600_000;
const CHECKPOINT_SPAN: usize = 64;
const DAILY_LIMIT: i64 = 2_000_000;

#[derive(Clone, Copy)]
enum Event {
    Deposit(i64),
    Withdraw(i64),
    Fee(i64),
    Interest(u32),
}

#[derive(Clone, Copy, Default)]
struct State {
    balance: i64,
    deposited: i64,
    withdrawn: i64,
    fees: i64,
    overdrafts: u32,
}

#[derive(Default)]
struct Account {
    history: Vec<Event>,
    checkpoint: State,
    covered: usize,
}

#[derive(Default)]
struct Tally {
    posted: u64,
    declined: u64,
    inquiries: u64,
    balance_seen: i64,
    signature: u64,
}

fn mix(mut x: u64) -> u64 {
    x ^= x >> 30;
    x = x.wrapping_mul(0xbf58_476d_1ce4_e5b9);
    x ^ (x >> 27)
}

#[inline(never)]
fn apply(state: &mut State, event: Event) {
    match event {
        Event::Deposit(cents) => {
            state.balance += cents;
            state.deposited += cents;
        }
        Event::Withdraw(cents) => {
            state.balance -= cents;
            state.withdrawn += cents;
            if state.balance < 0 {
                state.overdrafts += 1;
            }
        }
        Event::Fee(cents) => {
            state.balance -= cents;
            state.fees += cents;
        }
        Event::Interest(basis_points) => {
            if state.balance > 0 {
                state.balance += state.balance * i64::from(basis_points) / 100_000;
            }
        }
    }
}

impl Account {
    fn current(&self) -> State {
        let mut state = self.checkpoint;
        for &event in &self.history[self.covered..] {
            apply(&mut state, event);
        }
        state
    }

    fn post(&mut self, event: Event) {
        self.history.push(event);
        #[cfg(not(feature = "alt"))]
        let due = self.history.len() - self.covered >= CHECKPOINT_SPAN;
        #[cfg(feature = "alt")]
        let due = self.history.len() % (CHECKPOINT_SPAN * CHECKPOINT_SPAN) == 0;
        if due {
            self.checkpoint = self.current();
            self.covered = self.history.len();
        }
    }
}

struct Request {
    account: usize,
    kind: u64,
    cents: i64,
}

fn request(n: u32) -> Request {
    let h = mix(u64::from(n).wrapping_mul(0x9e37_79b9) + 11);
    Request {
        account: (h % ACCOUNTS as u64) as usize,
        kind: (h >> 16) % 16,
        cents: 100 + ((h >> 32) % 90_000) as i64,
    }
}

/// Checks the message authentication code of a request.
#[inline(never)]
fn verify(n: u32, signature: u64) -> u64 {
    let mut h = signature ^ u64::from(n);
    for _ in 0..1300 {
        h = mix(h).wrapping_add(0x6a09_e667_f3bc_c909);
    }
    h
}

fn allowed(state: &State, cents: i64) -> bool {
    state.balance + 50_000 >= cents && state.withdrawn % DAILY_LIMIT + cents <= DAILY_LIMIT
}

#[inline(never)]
fn handle(accounts: &mut [Account], tally: &mut Tally, request: Request) {
    let account = &mut accounts[request.account];
    match request.kind {
        0..=5 => {
            account.post(Event::Deposit(request.cents));
            tally.posted += 1;
        }
        6..=10 => {
            if allowed(&account.current(), request.cents) {
                account.post(Event::Withdraw(request.cents));
                tally.posted += 1;
            } else {
                tally.declined += 1;
            }
        }
        11 => {
            account.post(Event::Fee(request.cents / 100));
            tally.posted += 1;
        }
        12 => {
            account.post(Event::Interest((request.cents % 40) as u32));
            tally.posted += 1;
        }
        _ => {
            tally.inquiries += 1;
            tally.balance_seen = tally.balance_seen.wrapping_add(account.current().balance);
        }
    }
}

fn statement(accounts: &[Account]) -> BTreeMap<&'static str, (u32, i64)> {
    let mut bands: BTreeMap<&'static str, (u32, i64)> = BTreeMap::new();
    for account in accounts {
        let state = account.current();
        let band = match state.balance {
            b if b < 0 => "overdrawn",
            b if b < 1_000_000 => "standard",
            b if b < 20_000_000 => "silver",
            _ => "gold",
        };
        let entry = bands.entry(band).or_default();
        entry.0 += 1;
        entry.1 += state.balance;
    }
    bands
}

#[derive(Default)]
struct Review {
    largest_balance: (usize, i64),
    most_active: (usize, usize),
    deposits: u64,
    withdrawals: u64,
    fee_events: u64,
    interest_events: u64,
    size_classes: [u64; 6],
}

fn size_class(cents: i64) -> usize {
    match cents {
        ..=999 => 0,
        1_000..=4_999 => 1,
        5_000..=9_999 => 2,
        10_000..=24_999 => 3,
        25_000..=49_999 => 4,
        _ => 5,
    }
}

impl Review {
    fn visit(&mut self, number: usize, account: &Account) {
        let balance = account.current().balance;
        if balance > self.largest_balance.1 {
            self.largest_balance = (number, balance);
        }
        if account.history.len() > self.most_active.1 {
            self.most_active = (number, account.history.len());
        }
        for event in &account.history {
            match *event {
                Event::Deposit(cents) => {
                    self.deposits += 1;
                    self.size_classes[size_class(cents)] += 1;
                }
                Event::Withdraw(cents) => {
                    self.withdrawals += 1;
                    self.size_classes[size_class(cents)] += 1;
                }
                Event::Fee(_) => self.fee_events += 1,
                Event::Interest(_) => self.interest_events += 1,
            }
        }
    }

    fn print(&self) {
        let (number, balance) = self.largest_balance;
        println!("largest balance: account {number:03} with {balance}");
        let (number, events) = self.most_active;
        println!("most active: account {number:03} with {events} events");
        println!(
            "deposits={} withdrawals={} fees={} interest={}",
            self.deposits, self.withdrawals, self.fee_events, self.interest_events
        );
        println!("amounts by size: {:?}", self.size_classes);
    }
}

fn main() {
    let mut accounts: Vec<Account> = (0..ACCOUNTS).map(|_| Account::default()).collect();
    let mut tally = Tally::default();
    for n in 0..REQUESTS {
        tally.signature = verify(n, tally.signature);
        handle(&mut accounts, &mut tally, request(n));
    }
    for (band, (count, total)) in statement(&accounts) {
        println!("{band:>10}: {count} accounts, {total} cents");
    }
    let mut review = Review::default();
    for (number, account) in accounts.iter().enumerate() {
        review.visit(number, account);
    }
    review.print();
    let (mut deposited, mut fees, mut overdrafts, mut events) = (0i64, 0i64, 0u32, 0usize);
    for account in &accounts {
        let state = account.current();
        deposited += state.deposited;
        fees += state.fees;
        overdrafts += state.overdrafts;
        events += account.history.len();
    }
    println!(
        "posted={} declined={} inquiries={} seen={} events={events}",
        tally.posted, tally.declined, tally.inquiries, tally.balance_seen
    );
    println!("deposited={deposited} fees={fees} overdrafts={overdrafts} signature={:016x}", tally.signature);
}
