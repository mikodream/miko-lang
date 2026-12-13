// str_build - Rust twin of benchmarks/xlang/str_build.miko.
//
// String::push with amortised growth, the counterpart of append_str. The appended
// byte is derived from the accumulated state (a constant payload lets the compiler
// fold the loop away) and mapped through the same 95-character alphabet as every
// other column, so len() counts bytes identically.
//
// The first version used (state % 251 + 1) as u8 as char, which produces code
// points above 0x7F; their UTF-8 encoding is two bytes, so Rust reported len 74749
// where the others reported 50000. Staying in ASCII removes the question.
use std::env;

const ALPHABET: &[u8; 95] = b" !\"#$%&~()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[~]^_~abcdefghijklmnopqrstuvwxyz{|}~";

fn main() {
    let n: i64 = env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(400000);

    let mut acc = String::new();
    let mut state: i64 = 1;
    let mut i: i64 = 0;
    while i < n {
        state = (state * 31 + i) % 1000000007;
        acc.push(ALPHABET[(state % 95) as usize] as char);
        i += 1;
    }
    println!("{}", acc.len());
    println!("{}", state);
}
