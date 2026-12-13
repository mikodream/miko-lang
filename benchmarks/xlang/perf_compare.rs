// perf_compare - Rust twin of benchmarks/xlang/perf_compare.miko.
//
// In release mode Rust wraps on overflow rather than panicking, which matches the
// Miko side (i64 accumulate, no overflow check). Built without -C debug-assertions
// so that is actually true: debug builds panic here.
use std::env;

fn mix(n: i64) -> i64 {
    let mut acc: i64 = 1;
    let mut i: i64 = 1;

    while i <= n {
        acc += (i * 3) % 97;
        if i % 2 == 0 {
            acc -= i / 3;
        } else {
            acc += i / 5;
        }
        i += 1;
    }
    acc
}

fn main() {
    let rounds: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(8);

    let mut total: i64 = 0;
    let mut r: i64 = 0;
    while r < rounds {
        total += mix(20000000);
        r += 1;
    }
    println!("{}", total);
}
