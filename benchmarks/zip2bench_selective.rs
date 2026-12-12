use std::fs::{self, File};
use std::io::{Read, Write};
use std::time::Instant;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

fn make_payload(size: usize) -> Vec<u8> {
    let mut out = vec![0u8; size];
    for i in 0..size { out[i] = ((i * 31 + 7) % 256) as u8; }
    out
}

fn main() {
    let tmp = std::env::temp_dir().join("zip2_selective_bench.zip");
    let _ = fs::remove_file(&tmp);
    let payload = make_payload(64 * 1024);
    let entries = 1000usize;

    let t0 = Instant::now();
    {
        let f = File::create(&tmp).unwrap();
        let mut w = ZipWriter::new(f);
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        for i in 0..entries {
            let name = format!("dir/file_{}.bin", i);
            w.start_file(name, opts).unwrap();
            w.write_all(&payload).unwrap();
        }
        w.finish().unwrap();
    }
    let t1 = Instant::now();
    let archive_size = fs::metadata(&tmp).unwrap().len();
    println!("built archive: entries={} payload={} archive={} bytes build={:.2}ms", entries, payload.len(), archive_size, (t1-t0).as_secs_f64()*1000.0);

    let t2 = Instant::now();
    let f = File::open(&tmp).unwrap();
    let mut z = ZipArchive::new(f).unwrap();
    let names = z.len();
    let t3 = Instant::now();
    println!("open+list: entries={} time={:.2}ms", names, (t3-t2).as_secs_f64()*1000.0);

    let t4 = Instant::now();
    {
        let mut file = z.by_name("dir/file_500.bin").unwrap();
        let mut buf = Vec::new();
        file.read_to_end(&mut buf).unwrap();
        assert_eq!(buf.len(), payload.len());
        println!("extract one: bytes={} time={:.2}ms", buf.len(), (Instant::now()-t4).as_secs_f64()*1000.0);
    }

    let t6 = Instant::now();
    let mut total = 0usize;
    for i in 0..z.len() {
        let mut file = z.by_index(i).unwrap();
        if file.is_file() {
            let mut buf = Vec::new();
            file.read_to_end(&mut buf).unwrap();
            total += buf.len();
        }
    }
    let t7 = Instant::now();
    println!("extract all: total={} time={:.2}ms", total, (t7-t6).as_secs_f64()*1000.0);
    let _ = fs::remove_file(&tmp);
}
