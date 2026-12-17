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

## Deflate compression — real corpus (packit and zippy vs libdeflate)

Median of 9, release/ORC, same corpus files and levels for all three codecs
(`benchmarks/bench_real_codec_compare.nim`), every compression output
round-trip checked. Cells are ratios against libdeflate (lower is better);
packit is the pure-Nim codec (`newDeflateCodec`), zippy is 0.10.20.
Compression was not changed by Task A1.

Time ratio (packit / zippy):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 2.90x / 1.08x | 1.58x / 1.72x | 0.71x / 1.09x |
| binary | 3.22x / 0.79x | 1.96x / 2.01x | 0.83x / 3.12x |
| json-csv | 3.17x / 1.12x | 1.62x / 1.45x | 0.36x / 0.56x |
| tar | 3.11x / 1.07x | 1.62x / 1.54x | 0.64x / 1.49x |
| compressed | 0.30x / 0.07x | 0.19x / 1.69x | 0.19x / 1.68x |
| **overall geo mean** | **2.11x / 0.65x** | **1.16x / 1.63x** | **0.46x / 1.18x** |

Size ratio (packit / zippy):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.058x / 1.193x | 1.046x / 1.052x | 1.056x / 1.057x |
| binary | 1.039x / 1.097x | 1.074x / 1.106x | 1.081x / 1.110x |
| json-csv | 1.045x / 1.137x | 1.060x / 1.056x | 1.085x / 1.076x |
| tar | 1.053x / 1.177x | 1.038x / 1.032x | 1.053x / 1.039x |
| compressed | 1.001x / 1.001x | 1.001x / 1.001x | 1.001x / 1.001x |
| **overall geo mean** | **1.040x / 1.122x** | **1.046x / 1.050x** | **1.060x / 1.059x** |

Compression time/size thresholds remain **not met** on the real corpus.
A quick single-run real-corpus packit-vs-zippy check is also available via
`benchmarks/bench_compare.nim`.

```bash
nim c -r benchmarks/make_corpus.nim
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_real_codec_compare.nim
```

## ZIP end-to-end — real corpus (packit vs zip2-rs, single run each)

`benchmarks/bench_zip_compare.nim` (packit, default vendored libdeflate) and
`benchmarks/zip2bench_main.rs` (Rust `zip = 2`, `--release`). Both archives
contain all 6 non-empty `benchmarks/corpus` files.

| Case | Impl | Write (ms) | Read (ms) | Archive (B) | Entries |
|---|---|---:|---:|---:|---:|
| real corpus deflate-6 | packit | 97.06 | 13.67 | 3,701,537 | 6 |
| real corpus deflate-6 | zip2-rs | 271.41 | 22.09 | 3,714,664 | 6 |
| real corpus store | packit | 5.64 | 4.07 | 9,596,652 | 6 |
| real corpus store | zip2-rs | 4.75 | 4.97 | 9,596,652 | 6 |

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
# zip2: build benchmarks/zip2bench_main.rs in a cargo project with
# zip = { version = "2", default-features = false, features = ["deflate"] },
# run from the repository root.
```

## CRC32 — real corpus

Concatenated corpus bytes (9,596,056 B), median of 9, same
`bench_real_codec_compare` run: own PCLMULQDQ/SSE4.1 folding CRC
0.642 ms vs libdeflate 0.320 ms (**2.01x**); the <=1.2x threshold is not
met.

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
