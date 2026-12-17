# Benchmarks

> **Historical snapshot (2026-12-12, synthetic micro-cases).** Current
> comparisons use the deterministic real corpus and live in
> `PERFORMANCE.md`; methodology/history is in `PERFORMANCE_HISTORY.md`.
> Some benchmark commands below were later converted to the real corpus
> and no longer reproduce these old synthetic tables.

Quick, non-statistical single-run benchmarks on the same machine.

- Date: 2026-12-12 (updated)
- See also: `PERFORMANCE.md` for the current snapshot and `PERFORMANCE_HISTORY.md` for lazy-read/selective and zippy-backend results.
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

**Ratio** = compressed size / original size (lower is better). For example, `1.12%` means the compressed output is ~1.12% of the original. Values >100% mean the data did not compress well (e.g. random data).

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

## 3) ZIP selective read (lazy open): packit vs zip-rs/zip2

Reproduce:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_selective.nim
# zip-rs (use benchmarks/zip2bench_selective.rs in /tmp/zip2bench)
```

Scenario: deflate ZIP with 1000 entries x 64 KiB.

| Operation | packit | zip-rs/zip2 |
|---|---:|---:|
| archive size | 1,140,802 B | 684,802 B |
| build archive | 369.02 ms | 258.47 ms |
| open + list (EOCD+CD only) | 0.62 ms | 3.01 ms |
| extract one entry | 0.33 ms | 0.04 ms |
| extract all | 282.52 ms | 24.74 ms |

## 4) Optional zippy deflate backend (`-d:packitZippyDeflate`)

Reproduce:

```bash
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc -d:packitZippyDeflate --path:src --path:"$ZIPPY" benchmarks/bench_zip_compare.nim
```

| Case | packit (own deflate) | packit + zippy |
|---|---:|---:|
| 1KiB x 100 deflate (write/read/size) | 2.15/0.88 ms / 17,702 B | 1.06/0.63 ms / 17,702 B |
| 64KiB x 20 deflate (write/read/size) | 7.80/5.71 ms / 17,922 B | 4.66/2.69 ms / 8,062 B |
| 1MiB x 5 deflate (write/read/size) | 29.56/23.94 ms / 59,262 B | 16.42/10.91 ms / 18,687 B |
| 1MiB x 5 store (write/read/size) | 12.46/11.87 ms / 5,243,382 B | 12.18/11.66 ms / 5,243,382 B |

Note: zippy backend improves compression ratio/speed for deflate while keeping container/codec separation. Numbers are single-run snapshots.
