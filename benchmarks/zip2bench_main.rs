use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::time::Instant;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

fn load_corpus() -> Vec<(String, Vec<u8>)> {
    let mut files: Vec<PathBuf> = fs::read_dir("benchmarks/corpus")
        .expect("corpus missing: run benchmarks/make_corpus.nim first")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.is_file())
        .collect();
    files.sort();
    files
        .iter()
        .filter_map(|p| {
            let data = fs::read(p).ok()?;
            if data.is_empty() {
                return None;
            }
            let name = p.file_name()?.to_string_lossy().into_owned();
            Some((name, data))
        })
        .collect()
}

fn bench_zip(label: &str, files: &[(String, Vec<u8>)], method: CompressionMethod) {
    let tmp = std::env::temp_dir().join("zip2_bench_cmp.zip");
    let _ = fs::remove_file(&tmp);
    let total_expected: usize = files.iter().map(|(_, d)| d.len()).sum();

    let t0 = Instant::now();
    {
        let f = File::create(&tmp).unwrap();
        let mut w = ZipWriter::new(f);
        let opts = SimpleFileOptions::default().compression_method(method);
        for (name, data) in files {
            w.start_file(name.as_str(), opts).unwrap();
            w.write_all(data).unwrap();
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
        assert_eq!(total, total_expected);
    }
    let t3 = Instant::now();

    println!(
        "zip2-rs    {:20} write={:8.2} ms  read={:8.2} ms  archive={:10} bytes  entries={}",
        label,
        (t1 - t0).as_secs_f64() * 1000.0,
        (t3 - t2).as_secs_f64() * 1000.0,
        archive_size,
        files.len()
    );
    let _ = fs::remove_file(&tmp);
}

fn vm_hwm_kb() -> i64 {
    if let Ok(status) = fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("VmHWM:") {
                let kb = rest.split_whitespace().next().unwrap_or("").parse::<i64>();
                if let Ok(v) = kb {
                    return v;
                }
            }
        }
    }
    -1
}

fn main() {
    let files = load_corpus();
    bench_zip("real corpus deflate-6", &files, CompressionMethod::Deflated);
    bench_zip("real corpus store", &files, CompressionMethod::Stored);
    let hwm = vm_hwm_kb();
    if hwm >= 0 {
        println!("vmhwm_kb={}", hwm);
    }
}
