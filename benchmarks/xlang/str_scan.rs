// str_scan - Rust twin of benchmarks/xlang/str_scan.miko.
//
// The file is read at run time for the same reason as every other implementation:
// a literal lets the compiler see the constant length and the per-byte cost stops
// depending on the string, which is the property under measurement.
use std::env;
use std::fs;
use std::process;

fn main() {
    let mut path = String::from("benchmarks/str_scan.txt");
    let mut scans: i64 = 20;
    let args: Vec<String> = env::args().collect();
    if args.len() >= 2 {
        path = args[1].clone();
    }
    if args.len() >= 3 {
        if let Ok(parsed) = args[2].parse() {
            scans = parsed;
        }
    }

    let data = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(err) => {
            eprintln!("read failed: {}", err);
            process::exit(1);
        }
    };

    let mut total: i64 = 0;
    let n = data.len() as i64;
    let mut round: i64 = 0;
    while round < scans {
        let mut i: i64 = 0;
        while i < n {
            total += data[i as usize] as i64;
            i += 1;
        }
        round += 1;
    }

    println!("{}", n);
    println!("{}", total);
}
