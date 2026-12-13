// float_loop - Rust twin of benchmarks/xlang/float_loop.miko.
//
// Prints the f64 as i64 plus a boolean, matching the other implementations line for
// line. The formatted double is not printed: Rust's Display, Go's %v and Miko's
// to_string_f64 disagree on digits for this value, and the agreement check is
// byte-for-byte.
use std::env;

fn main() {
    let n: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(5000000);

    let mut acc: f64 = 1.0;
    let mut i: i64 = 0;
    while i < n {
        acc += 1.0000001;
        if acc > 100000000.0 {
            acc /= 3.0;
        }
        i += 1;
    }

    // `as i64` saturates on overflow in Rust and is a plain cast in Miko; the value
    // stays well inside range so both give the same integer.
    println!("{}", acc as i64);
    println!("{}", acc > 0.0);
}
