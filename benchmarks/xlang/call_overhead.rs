// call_overhead - Rust twin of benchmarks/xlang/call_overhead.miko.
//
// #[inline(never)] keeps the call a call. Without it rustc at opt-level=2 inlines
// `step` into the loop and the benchmark measures nothing - the Rust equivalent of
// the constant-argument hoisting that caught the Miko side.
use std::env;

#[inline(never)]
fn step(x: i64) -> i64 {
    x * 3 + 1
}

fn main() {
    let n: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(20000000);

    let mut acc: i64 = 0;
    let mut i: i64 = 0;
    while i < n {
        acc = step(acc % 1000 + i % 7);
        i += 1;
    }
    println!("{}", acc);
}
