use std::fs::{self, File};
use std::io::{Read, Write};
use std::time::Instant;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

fn make_payload(size: usize) -> Vec<u8> {
    let pattern = b"The quick brown fox jumps over the lazy dog. Packit ZIP benchmark. ";
    let mut out = vec![0u8; size];
    for i in 0..size {
        out[i] = pattern[i % pattern.len()];
    }
    out
}

fn bench_zip(label: &str, payload: &[u8], entries: usize, method: CompressionMethod) {
    let tmp = std::env::temp_dir().join("zip2_bench_cmp.zip");
    let _ = fs::remove_file(&tmp);

    let t0 = Instant::now();
    {
        let f = File::create(&tmp).unwrap();
        let mut w = ZipWriter::new(f);
        let opts = SimpleFileOptions::default().compression_method(method);
        for i in 0..entries {
            let name = format!("file_{}.txt", i);
            w.start_file(name, opts).unwrap();
            w.write_all(payload).unwrap();
        }
        w.finish().unwrap();
    }
    let t1 = Instant::now();

    let archive_size = fs::metadata(&tmp).unwrap().len();
    let t2 = Instant::now();
    {
        let f = File::open(&tmp).unwrap();
        let mut z = ZipArchive::new(f).unwrap();
        let mut total: usize = 0;
        for i in 0..z.len() {
            let mut file = z.by_index(i).unwrap();
            if file.is_file() {
                let mut buf = Vec::new();
                file.read_to_end(&mut buf).unwrap();
                total += buf.len();
            }
        }
        assert_eq!(total, payload.len() * entries);
    }
    let t3 = Instant::now();

    println!(
        "zip2-rs    {:20} write={:8.2} ms  read={:8.2} ms  archive={:10} bytes  entries={}",
        label,
        (t1 - t0).as_secs_f64() * 1000.0,
        (t3 - t2).as_secs_f64() * 1000.0,
        archive_size,
        entries
    );
    let _ = fs::remove_file(&tmp);
}

fn main() {
    let p1 = make_payload(1024);
    let p64 = make_payload(64 * 1024);
    let p1m = make_payload(1024 * 1024);
    bench_zip("1KiB x 100 deflate", &p1, 100, CompressionMethod::Deflated);
    bench_zip("64KiB x 20 deflate", &p64, 20, CompressionMethod::Deflated);
    bench_zip("1MiB x 5 deflate", &p1m, 5, CompressionMethod::Deflated);
    bench_zip("1MiB x 5 store", &p1m, 5, CompressionMethod::Stored);
}
