// fib - Rust twin of benchmarks/xlang/fib.miko.
//
// Depth and rounds from argv, depth varying by one on alternate rounds so the call
// is not loop-invariant. `#[inline(never)]` on a recursive function is a no-op for
// correctness but states the intent: this benchmark measures the call protocol.
use std::env;

#[inline(never)]
fn fib(n: i64) -> i64 {
    if n <= 1 {
        return n;
    }
    fib(n - 1) + fib(n - 2)
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let n: i64 = args
        .get(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(30);
    let rounds: i64 = args
        .get(2)
        .and_then(|s| s.parse().ok())
        .unwrap_or(1);

    let mut total: i64 = 0;
    let mut r: i64 = 0;
    while r < rounds {
        total += fib(n + (r % 2));
        r += 1;
    }
    println!("{}", total);
}
