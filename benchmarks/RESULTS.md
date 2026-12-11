# Benchmarks

Quick, non-statistical single-run benchmarks on the same machine.

- Date: 2026-12-11
- Nim: 2.2.14 (`-d:release --mm:orc`)
- zippy: 0.10.20
- zip-rs: `zip = 2.6.1` (Rust, `--release`, deflate feature)

## 1) Raw DEFLATE codec: packit vs zippy (Nim)

Reproduce:

```bash
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_compare.nim
```

Payload: 1 MiB.

| Case | Impl | Comp (ms) | Decomp (ms) | Size | Ratio |
|---|---|---:|---:|---:|---:|
| text-1MiB | packit | 4.14 | 3.58 | 11,752 | 1.12% |
| text-1MiB | zippy | 1.24 | 0.25 | 3,637 | 0.35% |
| random-1MiB | packit | 31.60 | 56.95 | 1,105,611 | 105.44% |
| random-1MiB | zippy | 16.14 | 0.36 | 1,048,661 | 100.01% |
| zeros-1MiB | packit | 3.49 | 2.24 | 9,149 | 0.87% |
| zeros-1MiB | zippy | 1.52 | 0.20 | 1,033 | 0.10% |

Notes:
- `zippy` is much faster and compresses better.
- `packit` deflate is currently a pure-Nim MVP (greedy LZ77 + fixed Huffman, no dynamic Huffman compression / no heavy optimization).

## 2) ZIP container end-to-end: packit vs zip-rs/zip2

Reproduce:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim

# Rust benchmark (temporary project)
mkdir -p /tmp/zip2bench/src
# use benchmarks/zip2bench_main.rs as src/main.rs and a Cargo.toml with:
# zip = { version = "2", default-features = false, features = ["deflate"] }
```

| Case | Impl | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| 1KiB x 100 deflate | packit | 2.19 | 0.85 | 17,702 |
| 1KiB x 100 deflate | zip-rs/zip2 | 11.23 | 1.40 | 17,702 |
| 64KiB x 20 deflate | packit | 7.83 | 5.46 | 17,922 |
| 64KiB x 20 deflate | zip-rs/zip2 | 4.81 | 0.78 | 8,062 |
| 1MiB x 5 deflate | packit | 29.83 | 23.11 | 59,262 |
| 1MiB x 5 deflate | zip-rs/zip2 | 11.83 | 3.28 | 18,692 |
| 1MiB x 5 store | packit | 12.46 | 29.47 | 5,243,382 |
| 1MiB x 5 store | zip-rs/zip2 | 2.65 | 0.79 | 5,243,382 |

Notes:
- For `store`, archive sizes match; zip-rs is faster.
- For `deflate`, zip-rs/flate2 compresses much better and is generally faster/lower read time; packit pays for the MVP deflate compressor.
- The small 1KiB x 100 case was faster in packit on this run (same output size), but this is a micro-benchmark and should not be over-interpreted.
