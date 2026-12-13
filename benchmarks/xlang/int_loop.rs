// int_loop - Rust twin of benchmarks/xlang/int_loop.miko.
//
// Modular multiply-accumulate, not `sum += i`: a plain integer reduction has a
// closed form that LLVM substitutes in, which makes 4x the work cost the same time.
// See the Miko file for the measurements. opt-level=2 to match Miko's -O2.
use std::env;

fn main() {
    let n: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(100000000);

    let mut sum: i64 = 1;
    let mut i: i64 = 0;
    while i < n {
        sum = (sum * 3 + i) % 1000000007;
        i += 1;
    }
    println!("{}", sum);
}
