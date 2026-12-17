# PERFORMANCE.md

Current measured performance snapshot for `packit`. This file is the quick
comparison of packit with **libdeflate**, **zippy** and **zip2-rs**.
Historical detail, methodology, experiment evolution and reproduction
notes live in `PERFORMANCE_HISTORY.md`; do not add historical logs here.

Measured 2026-12-17 on Linux x86_64 (16 cores, local machine),
Nim 2.2.14, `-d:release --mm:orc`, median of 9 runs unless noted.
Real corpus: `benchmarks/make_corpus.nim` (>= 8 MB deterministic corpus).
Ratios are time ratios (lower is better); size ratios are output bytes /
libdeflate output bytes.

Packit's default deflate backend is still vendored libdeflate 1.26, so a
default build is at ~1.0x libdeflate by construction. The packit figures
below are the own-codec path (`-d:packitPure` / `inflate_fast2`).

## Deflate decompression — real corpus (packit / libdeflate)

Geometric mean per file class, integrated whole-buffer known-size path
(`inflateFast2` via `inflateInto(..., expectedSize)`), same exact-size
preallocated-output conditions as libdeflate (`benchmarks/bench_real_corpus.nim`):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.16x | 1.19x | 1.14x |
| binary | 1.14x | 1.18x | 1.17x |
| json-csv | 1.13x | 1.16x | 1.15x |
| tar | 1.14x | 1.14x | **1.23x** |
| compressed | 1.04x | 1.02x | 1.05x |
| **overall geo mean** | **1.12x** | **1.14x** | **1.15x** |

The direct-fast2 benchmark (`benchmarks/bench_inflate_fast2.nim`, same corpus
and median 9) measured per class 1.01x-1.17x and overall
**1.13x / 1.13x / 1.12x** (L1/L6/L9). The 1.6x milestone is met; the 1.2x
meta is **not declared met** per class because the integrated run had
`tar L9 = 1.23x` (and earlier runs had noisy cells up to 1.23x). ARM
repetition is pending.

Zippy reference (whole-buffer pure-Nim API; its timing includes allocating
the output because it has no known-size/preallocated inflate):
fast2/zippy was 0.47-0.75x per class and **0.53x / 0.58x / 0.59x overall**
(L1/L6/L9).

Reproduce:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
```

## Deflate compression — real corpus (packit / libdeflate)

Pure-Nim `deflateDynCompress` vs libdeflate; each cell is
`time ratio / size ratio` (lower is better for both). Compression was not
changed by the Task A1 decompression integration.

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 3.04x / 1.058x | 1.56x / 1.046x | 0.71x / 1.056x |
| binary | 3.17x / 1.039x | 1.87x / 1.074x | 0.85x / 1.081x |
| json-csv | 3.39x / 1.045x | 1.50x / 1.060x | 0.36x / 1.085x |
| tar | 3.20x / 1.053x | 1.61x / 1.038x | 0.64x / 1.053x |
| compressed | 0.30x / 1.001x | 0.19x / 1.001x | 0.19x / 1.001x |
| **overall geo mean** | **2.17x / 1.040x** | **1.12x / 1.046x** | **0.46x / 1.060x** |

Compression time/size thresholds remain **not met** on the real corpus.

## Raw DEFLATE codec — packit pure vs zippy (1 MiB synthetic, single run)

`benchmarks/bench_compare.nim` (not an acceptance benchmark). Times include
the codec call; packit decompression uses `-d:packitPure` and the known-size
whole-buffer path.

| Case | Impl | Comp (ms) | Decomp (ms) | Size (B) | Ratio |
|---|---|---:|---:|---:|---:|
| text-1MiB | packit | 2.34 | 0.54 | 3,685 | 0.35% |
| text-1MiB | zippy | 1.31 | 0.85 | 3,637 | 0.35% |
| random-1MiB | packit | 2.94 | 0.05 | 1,048,676 | 100.01% |
| random-1MiB | zippy | 16.20 | 0.58 | 1,048,661 | 100.01% |
| zeros-1MiB | packit | 2.63 | 0.09 | 1,078 | 0.10% |
| zeros-1MiB | zippy | 1.52 | 0.18 | 1,033 | 0.10% |

```bash
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_compare.nim
```

## ZIP end-to-end — packit vs zip2-rs (single run each)

`benchmarks/bench_zip_compare.nim` (packit) and
`benchmarks/zip2bench_main.rs` (Rust `zip = 2`, `--release`):

| Case | Impl | Write (ms) | Read (ms) | Archive (B) |
|---|---|---:|---:|---:|
| 1KiB x 100 deflate | packit | 10.07 | 1.12 | 17,702 |
| 1KiB x 100 deflate | zip2-rs | 11.90 | 1.01 | 17,702 |
| 64KiB x 20 deflate | packit | 4.98 | 0.43 | 8,062 |
| 64KiB x 20 deflate | zip2-rs | 5.01 | 0.68 | 8,062 |
| 1MiB x 5 deflate | packit | 10.57 | 1.04 | 18,887 |
| 1MiB x 5 deflate | zip2-rs | 12.16 | 3.36 | 18,692 |
| 1MiB x 5 store | packit | 3.06 | 2.25 | 5,243,382 |
| 1MiB x 5 store | zip2-rs | 2.51 | 1.33 | 5,243,382 |

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
# zip2: build benchmarks/zip2bench_main.rs in a cargo project with
# zip = { version = "2", default-features = false, features = ["deflate"] }
```

## CRC32 (unchanged by Task A1)

16 MiB, median of 7: own PCLMULQDQ/SSE4.1 folding CRC 1.17 ms vs
libdeflate 0.79 ms (**1.49x**); the <=1.2x threshold is not met.

## Memory usage — text.nim.md L6 single decode

Peak RSS (`VmHWM`) for one separate process per implementation; input
compressed payload (1.6 MB) + decoded output (6.4 MB) included; baseline
reads input and allocates output without decoding.

| Process | Peak RSS (KB) | Delta vs baseline |
|---|---:|---:|
| baseline (input + output only) | 10,224 | - |
| packit integrated known-size (`inflateInto`) | 11,976 | +1,752 KB |
| inflate_fast2 direct (`inflateFast2Into`) | 11,856 | +1,632 KB |
| old `inflate_fast` path | 11,976 | +1,752 KB |
| libdeflate | 10,360 | +136 KB |
| zippy (output allocated internally) | 20,484 | +10,260 KB |

Packit/fast2 overhead is dominated by the zero-padded compressed-input
copy required by the fast2 contract (compressed size) plus ~45 KB of
reusable decode tables.

## Current limitations

- Task A1 covers the known-size whole-buffer path only
  (`inflateInto(..., expectedSize)` and `DeflateCodec` with
  `opts.expectedSize`). Incremental `InflateStream`, sink/streaming paths,
  and unknown-size `inflateConsumed` still use the previous
  `inflate_fast.nim` implementation.
- ARM measurements are pending; do not treat the x86_64 figures as final
  threshold proof.
- Compression, CRC32 and the remaining roadmap items are tracked in
  `STATUS.md`; their detailed history and experiments are in
  `PERFORMANCE_HISTORY.md`.
