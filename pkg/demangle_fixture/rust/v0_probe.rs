// A probe for the v0 demangler oracle: generics, closures, trait impls, dyn, const generics, slices,
// fn pointers, references and a non-ASCII identifier (punycode). Built with -C symbol-mangling-version=v0.
use std::collections::{BTreeMap, HashMap};
use std::fmt::Debug;

pub struct Pt<T> { pub x: T, pub y: T }

pub trait Shape { fn area(&self) -> f64; fn name(&self) -> String { String::from("shape") } }

pub struct Sq(pub f64);
impl Shape for Sq { fn area(&self) -> f64 { self.0 * self.0 } }

impl<T: Debug> Pt<T> {
    #[inline(never)]
    pub fn show(&self) -> String { format!("{:?},{:?}", self.x, self.y) }
}

pub struct Buf<const N: usize> { pub data: [u8; N] }
impl<const N: usize> Buf<N> {
    #[inline(never)]
    pub fn sum(&self) -> u64 { self.data.iter().map(|b| *b as u64).sum() }
}

#[inline(never)]
pub fn apply_dyn(s: &dyn Shape) -> f64 { s.area() + s.name().len() as f64 }

#[inline(never)]
pub fn compose<A, B, C>(f: impl Fn(A) -> B, g: impl Fn(B) -> C) -> impl Fn(A) -> C { move |a| g(f(a)) }

#[inline(never)]
pub fn count_words(text: &str) -> HashMap<String, usize> {
    let mut m = HashMap::new();
    for w in text.split_whitespace() { *m.entry(w.to_string()).or_insert(0) += 1; }
    m
}

#[inline(never)]
pub fn ordered(v: &[(u32, Option<&str>)]) -> BTreeMap<u32, String> {
    v.iter().map(|(k, s)| (*k, s.unwrap_or("none").to_uppercase())).collect()
}

#[inline(never)]
pub fn fnptr(f: fn(i32) -> i32, x: i32) -> i32 { f(x) + 1 }

#[inline(never)]
pub fn სადილი(n: u32) -> u32 { n + 1 }

#[inline(never)]
pub fn nested_closures(v: Vec<Vec<i64>>) -> i64 {
    v.into_iter().map(|row| row.into_iter().filter(|x| *x > 0).fold(0, |a, b| a + b)).sum()
}

#[inline(never)]
pub fn dyn_debug(items: Vec<Box<dyn Debug + Send>>) -> usize { items.len() }

#[inline(never)]
pub fn tuples(a: (u8, char, bool), b: &mut [i16; 3]) -> (i128, u128) { b[0] = a.0 as i16; (a.0 as i128, 7) }

#[inline(never)]
fn main() {
    println!("{}", call_all());
    let p = Pt { x: 1u8, y: 2u8 };
    println!("{}", p.show());
    let b = Buf::<4> { data: [1, 2, 3, 4] };
    println!("{}", b.sum());
    println!("{}", apply_dyn(&Sq(2.0)));
    let h = compose(|x: i32| x + 1, |y: i32| y * 2);
    println!("{}", h(3));
    println!("{:?}", count_words("a b a"));
    println!("{:?}", ordered(&[(1, Some("x")), (2, None)]));
    println!("{}", fnptr(|x| x * 2, 4));
    println!("{}", სადილი(1));
    println!("{}", nested_closures(vec![vec![1, -2, 3]]));
    println!("{}", dyn_debug(vec![Box::new(1u8)]));
    let mut arr = [0i16; 3];
    println!("{:?}", tuples((1, 'c', true), &mut arr));
}

// Instantiations for the legacy corpus: each type gives Vec and closure symbols in both schemes.
#[inline(never)]
pub fn inst_0(v: Vec<&str>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_1(v: Vec<[u8; 4]>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_2(v: Vec<(u8, char)>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_3(v: Vec<fn(i32) -> i32>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_4(v: Vec<Option<Box<dyn Fn(u8) -> u8>>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_5(v: Vec<*const u8>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_6(v: Vec<&mut [i16]>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_7(v: Vec<String>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_8(v: Vec<Vec<u8>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_9(v: Vec<std::rc::Rc<str>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_10(v: Vec<std::cell::RefCell<i64>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_11(v: Vec<Result<(), std::io::Error>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_12(v: Vec<std::collections::VecDeque<&'static str>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_13(v: Vec<char>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_14(v: Vec<bool>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_15(v: Vec<u128>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_16(v: Vec<i8>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_17(v: Vec<f64>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_18(v: Vec<std::sync::Arc<std::sync::Mutex<Vec<String>>>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_19(v: Vec<[Option<u32>; 2]>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_20(v: Vec<std::marker::PhantomData<fn() -> u8>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_21(v: Vec<&[&str]>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_22(v: Vec<Box<[u16]>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_23(v: Vec<std::num::Wrapping<u32>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_24(v: Vec<std::ops::Range<usize>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_25(v: Vec<std::cmp::Ordering>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_26(v: Vec<std::borrow::Cow<'static, str>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_27(v: Vec<(String, Vec<(u8, bool)>)>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_28(v: Vec<std::time::Duration>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_29(v: Vec<std::path::PathBuf>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_30(v: Vec<Box<dyn std::error::Error + Send + Sync>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_31(v: Vec<std::collections::BTreeSet<char>>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}
#[inline(never)]
pub fn inst_32(v: Vec<[[u8; 2]; 3]>) -> usize {
    let mut w = v;
    w.retain(|x| { let _ = x; true });
    w.len()
}


#[inline(never)]
pub fn call_all() -> usize {
    let mut total = 0usize;
    total += inst_0(Vec::new());
    total += inst_1(Vec::new());
    total += inst_2(Vec::new());
    total += inst_3(Vec::new());
    total += inst_4(Vec::new());
    total += inst_5(Vec::new());
    total += inst_6(Vec::new());
    total += inst_7(Vec::new());
    total += inst_8(Vec::new());
    total += inst_9(Vec::new());
    total += inst_10(Vec::new());
    total += inst_11(Vec::new());
    total += inst_12(Vec::new());
    total += inst_13(Vec::new());
    total += inst_14(Vec::new());
    total += inst_15(Vec::new());
    total += inst_16(Vec::new());
    total += inst_17(Vec::new());
    total += inst_18(Vec::new());
    total += inst_19(Vec::new());
    total += inst_20(Vec::new());
    total += inst_21(Vec::new());
    total += inst_22(Vec::new());
    total += inst_23(Vec::new());
    total += inst_24(Vec::new());
    total += inst_25(Vec::new());
    total += inst_26(Vec::new());
    total += inst_27(Vec::new());
    total += inst_28(Vec::new());
    total += inst_29(Vec::new());
    total += inst_30(Vec::new());
    total += inst_31(Vec::new());
    total += inst_32(Vec::new());
    total
}
