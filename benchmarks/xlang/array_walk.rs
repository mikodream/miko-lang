// array_walk - Rust twin of benchmarks/xlang/array_walk.miko.
//
// Indexed traversal, not iteration: the Miko side indexes with xs[j], so both do
// the same code shape. Rust's bounds check is retained - removing it with
// get_unchecked would compare Miko against a Rust that is not the language's
// default, which is the "same optimisation tier" rule applied to safety checks
// rather than to -O level.
use std::env;

fn main() {
    let rounds: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(2000000);

    let mut xs = [0i64; 256];
    let mut k: usize = 0;
    while k < 256 {
        xs[k] = k as i64;
        k += 1;
    }

    let mut total: i64 = 0;
    let n = xs.len() as i64;
    let mut r: i64 = 0;
    while r < rounds {
        let mut j: i64 = 0;
        while j < n {
            total += xs[j as usize];
            j += 1;
        }
        r += 1;
    }

    println!("{}", n);
    println!("{}", total);
}
