//! Builds a word index over generated documents with several threads and answers queries from it.

use std::collections::HashMap;
use std::sync::Mutex;
use std::thread;

const DOCUMENTS: u32 = 36_000;
const WORDS_PER_DOCUMENT: u32 = 400;
const THREADS: u32 = 4;
const QUERIES: u32 = 4_000;

const SYLLABLES: [&str; 16] =
    ["ka", "lo", "mi", "ne", "ru", "sa", "to", "vi", "an", "el", "or", "us", "ti", "po", "de", "fa"];

type Postings = HashMap<String, Vec<(u32, u16)>>;

fn mix(mut x: u64) -> u64 {
    x ^= x >> 29;
    x = x.wrapping_mul(0x94d0_49bb_1331_11eb);
    x ^ (x >> 32)
}

/// Common words come up far more often than rare ones.
fn word(h: u64) -> String {
    let spread = if h % 3 == 0 { 4096 } else { 256 };
    let mut n = (h >> 8) % spread;
    let mut text = String::new();
    loop {
        text.push_str(SYLLABLES[(n % 16) as usize]);
        n /= 16;
        if n == 0 {
            return text;
        }
    }
}

fn document(id: u32) -> String {
    let mut text = String::new();
    for i in 0..WORDS_PER_DOCUMENT {
        let h = mix(u64::from(id) << 20 | u64::from(i));
        text.push_str(&word(h));
        text.push(if h % 17 == 0 { '.' } else { ' ' });
    }
    text
}

fn tokens(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !c.is_ascii_alphanumeric()).filter(|t| !t.is_empty())
}

#[inline(never)]
fn count_words(text: &str) -> HashMap<&str, u16> {
    let mut counts = HashMap::new();
    for token in tokens(text) {
        *counts.entry(token).or_insert(0u16) += 1;
    }
    counts
}

#[inline(never)]
fn index_range(first: u32, last: u32, shared: &Mutex<Postings>) -> u64 {
    let mut local = Postings::new();
    let mut bytes = 0;
    for id in first..last {
        let text = document(id);
        bytes += text.len() as u64;
        for (token, count) in count_words(&text) {
            match local.get_mut(token) {
                Some(list) => list.push((id, count)),
                None => {
                    local.insert(token.to_owned(), vec![(id, count)]);
                }
            }
        }
    }
    merge(shared, local);
    bytes
}

fn merge(shared: &Mutex<Postings>, local: Postings) {
    let mut all = shared.lock().expect("index lock poisoned");
    for (token, mut list) in local {
        all.entry(token).or_default().append(&mut list);
    }
}

fn sort_postings(index: &mut Postings) {
    for list in index.values_mut() {
        list.sort_unstable_by_key(|&(id, _)| id);
    }
}

/// Documents holding both words, best first.
#[inline(never)]
fn search(index: &Postings, a: &str, b: &str) -> Vec<(u32, u32)> {
    let (Some(left), Some(right)) = (index.get(a), index.get(b)) else {
        return Vec::new();
    };
    let mut hits = Vec::new();
    let (mut i, mut j) = (0, 0);
    while i < left.len() && j < right.len() {
        match left[i].0.cmp(&right[j].0) {
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
            std::cmp::Ordering::Equal => {
                hits.push((u32::from(left[i].1) + u32::from(right[j].1), left[i].0));
                i += 1;
                j += 1;
            }
        }
    }
    hits.sort_unstable_by(|x, y| y.0.cmp(&x.0).then(x.1.cmp(&y.1)));
    hits.truncate(10);
    hits
}

fn build() -> (Postings, u64) {
    let shared = Mutex::new(Postings::new());
    let share = DOCUMENTS / THREADS;
    let bytes = thread::scope(|scope| {
        let handles: Vec<_> = (0..THREADS)
            .map(|t| {
                let shared = &shared;
                scope.spawn(move || index_range(t * share, (t + 1) * share, shared))
            })
            .collect();
        handles.into_iter().map(|h| h.join().expect("indexing thread panicked")).sum()
    });
    let mut index = shared.into_inner().expect("index lock poisoned");
    sort_postings(&mut index);
    (index, bytes)
}

struct Shape {
    lengths: [usize; 8],
    most_common: Vec<(String, usize)>,
    rare: usize,
}

fn length_class(list: usize) -> usize {
    let mut class = 0;
    let mut bound = 4;
    while class < 7 && list >= bound {
        class += 1;
        bound *= 4;
    }
    class
}

/// How the lengths of the posting lists are spread.
fn shape_of(index: &Postings, keep: usize) -> Shape {
    let mut lengths = [0; 8];
    let mut rare = 0;
    let mut all: Vec<(&String, usize)> = Vec::with_capacity(index.len());
    for (token, list) in index {
        lengths[length_class(list.len())] += 1;
        if list.len() < 10 {
            rare += 1;
        }
        all.push((token, list.len()));
    }
    all.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
    let most_common = all.into_iter().take(keep).map(|(t, n)| (t.clone(), n)).collect();
    Shape { lengths, most_common, rare }
}

fn print_shape(shape: &Shape) {
    println!("list lengths: {:?}, rare words: {}", shape.lengths, shape.rare);
    for (token, documents) in &shape.most_common {
        println!("  {token}: {documents} documents");
    }
}

/// Words that share their first letters with a prefix, the most used first.
fn suggest(index: &Postings, prefix: &str, keep: usize) -> Vec<(String, usize)> {
    let mut found: Vec<(String, usize)> = index
        .iter()
        .filter(|(token, _)| token.starts_with(prefix))
        .map(|(token, list)| (token.clone(), list.len()))
        .collect();
    found.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    found.truncate(keep);
    found
}

/// Every list must be in document order, without repeats.
fn check_order(index: &Postings) -> usize {
    index
        .values()
        .filter(|list| list.windows(2).any(|pair| pair[0].0 >= pair[1].0))
        .count()
}

fn print_suggestions(index: &Postings) {
    for prefix in ["ka", "lomi", "ru", "vian"] {
        let words: Vec<String> = suggest(index, prefix, 5)
            .into_iter()
            .map(|(token, documents)| format!("{token}({documents})"))
            .collect();
        println!("{prefix}*: {}", words.join(" "));
    }
}

#[cfg(feature = "alt")]
#[inline(never)]
fn answer_queries(index: &Postings) -> (usize, u64) {
    let mut matched = 0usize;
    let mut checksum = 0u64;
    for q in 0..QUERIES {
        let a = word(mix(u64::from(q) * 2 + 1));
        let b = word(mix(u64::from(q) * 2 + 2));
        let hits = search(index, &a, &b);
        matched += hits.len();
        for (score, id) in hits {
            checksum = mix(checksum ^ u64::from(score) << 32 ^ u64::from(id));
        }
    }
    (matched, checksum)
}

fn main() {
    let (index, bytes) = build();
    print_shape(&shape_of(&index, 8));
    print_suggestions(&index);
    println!("unordered lists: {}", check_order(&index));
    #[cfg(not(feature = "alt"))]
    let (matched, checksum) = {
        let mut matched = 0usize;
        let mut checksum = 0u64;
        for q in 0..QUERIES {
            let a = word(mix(u64::from(q) * 2 + 1));
            let b = word(mix(u64::from(q) * 2 + 2));
            let hits = search(&index, &a, &b);
            matched += hits.len();
            for (score, id) in hits {
                checksum = mix(checksum ^ u64::from(score) << 32 ^ u64::from(id));
            }
        }
        (matched, checksum)
    };
    #[cfg(feature = "alt")]
    let (matched, checksum) = answer_queries(&index);
    let postings: usize = index.values().map(Vec::len).sum();
    println!("words={} postings={postings} bytes={bytes}", index.len());
    println!("queries={QUERIES} matched={matched} checksum={checksum:016x}");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tokens_split_on_punctuation() {
        let found: Vec<&str> = tokens("ka lo.mi  ne").collect();
        assert_eq!(found, ["ka", "lo", "mi", "ne"]);
    }

    #[test]
    fn length_classes_grow_by_four() {
        assert_eq!([3, 4, 16].map(length_class), [0, 1, 2]);
    }
}
