// vec_growth - Rust twin of benchmarks/xlang/vec_growth.miko.
//
// Vec::new() starts with no capacity, so push doubles exactly as the Miko side's
// vec_push does. with_capacity(n) would remove the growth being measured.
use std::env;

fn main() {
    let n: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(200000);

    let mut xs: Vec<i64> = Vec::new();
    let mut i: i64 = 0;
    while i < n {
        xs.push(i);
        i += 1;
    }

    let mut total: i64 = 0;
    let k = xs.len() as i64;
    let mut j: i64 = 0;
    while j < k {
        total += xs[j as usize];
        j += 1;
    }

    println!("{}", k);
    println!("{}", total);
}
