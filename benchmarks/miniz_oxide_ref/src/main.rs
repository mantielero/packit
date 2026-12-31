//! Raw DEFLATE reference helper for packit benchmarks.
//!
//! Uses the Rust `miniz_oxide` crate (same-family pure-Rust DEFLATE codec) to
//! measure one-shot compression and decompression on a single file. Each
//! operation is verified by a round-trip before printing the median time, so
//! results are only emitted for correct implementations.
//!
//! Usage:
//!   miniz_oxide_ref compress <input-file> <level 0-10> <runs>
//!   miniz_oxide_ref decompress <compressed-file> <expected-file> <runs>

use std::env;
use std::fs;
use std::process;
use std::time::Instant;

fn median(values: &mut [f64]) -> f64 {
    values.sort_by(|a, b| a.partial_cmp(b).expect("finite timing"));
    let n = values.len();
    if n % 2 == 1 {
        values[n / 2]
    } else {
        (values[n / 2 - 1] + values[n / 2]) / 2.0
    }
}

fn usage() -> ! {
    eprintln!(
        "usage:\n  miniz_oxide_ref compress <input-file> <level 0-10> <runs>\n  miniz_oxide_ref decompress <compressed-file> <expected-file> <runs>"
    );
    process::exit(2);
}

fn parse_runs(args: &[String]) -> usize {
    let runs: usize = args[4].parse().unwrap_or_else(|_| usage());
    if runs == 0 {
        usage();
    }
    runs
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() != 5 {
        usage();
    }
    match args[1].as_str() {
        "compress" => {
            let level: u8 = args[3].parse().unwrap_or_else(|_| usage());
            if level > 10 {
                usage();
            }
            let runs = parse_runs(&args);
            let data = fs::read(&args[2]).unwrap_or_else(|e| {
                eprintln!("cannot read {}: {}", args[2], e);
                process::exit(1);
            });
            let mut samples = Vec::with_capacity(runs);
            let mut last = Vec::new();
            for _ in 0..runs {
                let t0 = Instant::now();
                last = miniz_oxide::deflate::compress_to_vec(&data, level);
                samples.push(t0.elapsed().as_secs_f64() * 1000.0);
            }
            let decoded = miniz_oxide::inflate::decompress_to_vec(&last).unwrap_or_else(|e| {
                eprintln!("miniz_oxide round-trip decompress failed: {}", e);
                process::exit(1);
            });
            assert_eq!(decoded, data, "miniz_oxide round-trip mismatch");
            println!(
                "comp_ms={:.6} input_bytes={} output_bytes={}",
                median(&mut samples),
                data.len(),
                last.len()
            );
        }
        "decompress" => {
            let runs = parse_runs(&args);
            let compressed = fs::read(&args[2]).unwrap_or_else(|e| {
                eprintln!("cannot read {}: {}", args[2], e);
                process::exit(1);
            });
            let expected = fs::read(&args[3]).unwrap_or_else(|e| {
                eprintln!("cannot read {}: {}", args[3], e);
                process::exit(1);
            });
            let mut samples = Vec::with_capacity(runs);
            let mut last = Vec::new();
            for _ in 0..runs {
                let t0 = Instant::now();
                last = miniz_oxide::inflate::decompress_to_vec(&compressed).unwrap_or_else(|e| {
                    eprintln!("miniz_oxide decompress failed: {}", e);
                    process::exit(1);
                });
                samples.push(t0.elapsed().as_secs_f64() * 1000.0);
            }
            assert_eq!(last, expected, "miniz_oxide decompress mismatch");
            println!(
                "dec_ms={:.6} input_bytes={} output_bytes={}",
                median(&mut samples),
                compressed.len(),
                last.len()
            );
        }
        _ => usage(),
    }
}
