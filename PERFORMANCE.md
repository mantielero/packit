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

## Unified real-corpus comparison vs libdeflate

All numbers below are measured on `benchmarks/corpus` (median 9 for raw
DEFLATE; single run for ZIP end-to-end). Ratios are time/output ratios
against libdeflate = 1.00x; lower is better; **bold** marks the best
implementation in that column. L1/L6/L9.

### Times (ratio vs libdeflate)

| Implementation | Deflate compress L1/L6/L9 | Deflate decompress L1/L6/L9 | ZIP write/read L6 |
|---|---:|---:|---:|
| libdeflate / packit default backend | 1.00 / **1.00** / 1.00 | **1.00 / 1.00 / 1.00** | **1.00 / 1.00** |
| packit own codec | 2.11 / 1.16 / **0.46** | 1.12 / 1.14 / 1.15 | - |
| zippy | **0.65** / 1.63 / 1.18 | 2.11 / 1.95 / 1.91 | - |
| zip2-rs | - | - | 2.68 / 1.53 |

ZIP times use packit's default libdeflate backend as the libdeflate row.
zip2-rs is a ZIP container (no raw-codec row); raw-codec benchmarks are
packit own, libdeflate and zippy.

### Compression efficiency (output bytes / libdeflate bytes)

| Implementation | Deflate L1/L6/L9 | ZIP archive L6 |
|---|---:|---:|
| libdeflate / packit default backend | **1.000 / 1.000 / 1.000** | **1.000** |
| packit own codec | 1.040 / 1.046 / 1.060 | - |
| zippy | 1.122 / 1.050 / 1.059 | - |
| zip2-rs | - | 1.004 |

### Memory (peak RSS, KB; lower is better)

| Implementation | Workload | Peak RSS (KB) | Delta vs input+output baseline | Best |
|---|---|---:|---:|---|
| libdeflate | raw decode text L6 | 10,360 | +136 | **decoder** |
| packit integrated | raw decode text L6 | 11,976 | +1,752 | |
| zippy | raw decode text L6 | 20,484 | +10,260 | |
| packit ZIP default (libdeflate) | ZIP write+read real corpus | 29,052 | - | |
| zip2-rs | ZIP write+read real corpus | 20,860 | - | **ZIP** |

Raw-decode baseline (compressed input + decoded output only) is 10,224 KB;
packit's extra RSS is dominated by the required padded compressed-input
copy. ZIP memory includes all 9.6 MB of corpus input files loaded in the
process (Linux `/proc/self/status` VmHWM; packit benchmark prints
`vmhwm_kb`, zip2 Rust benchmark prints `vmhwm_kb`).

Best per axis: **libdeflate** for raw-deflate decompression time/size and
decoder memory; **zippy** for L1 compression time (but ~12% larger output);
**packit own** for L9 compression time (but ~6% larger output);
**packit ZIP with libdeflate backend** for ZIP write/read time and archive
size; **zip2-rs** for ZIP process memory.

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
(L1/L6/L9); directly against libdeflate on the same real corpus, zippy was
**2.11x / 1.95x / 1.91x** slower.

Reproduce:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
```

## Incremental streaming (Task A2) — InflateStream vs libdeflate

`benchmarks/bench_inflate_stream_corpus.nim`, 64 KiB input chunks, median 9,
release/ORC, real corpus. Ratio is InflateStream time over direct libdeflate
known-size preallocated decompress (lower is better); before = previous
`inflate_fast` block core, after = persistent resumable `inflate_state`
core, same committed script and machine (2026-12-17).

| File | Before | After |
|---|---:|---:|
| text.nim.md | 10.72x | 5.17x |
| already.gz | 6.35x | 5.08x |
| binary.bin | 5.88x | 4.28x |
| data.csv | 5.40x | 4.63x |
| data.json | 6.18x | 4.97x |
| sources.tar | 6.21x | 4.68x |
| **geo mean** | **6.60x** | **4.79x** |

Whole-input and 1-byte/4 KiB feeds improve much more: the old path re-decoded
an incomplete block on every chunk boundary and re-copied the buffered input
per block; the persistent core suspends/resumes at symbol boundaries and
keeps one compacted input tail. Covered by
`tests/test_inflate_incremental.nim`. Known-size whole-buffer fast2 is
unchanged (~1.12-1.15x). ARM and the final per-class/meta thresholds are
pending.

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
| real corpus deflate-6 | packit | 101.69 | 14.58 | 3,701,537 | 6 |
| real corpus deflate-6 | zip2-rs | 272.40 | 22.35 | 3,714,664 | 6 |
| real corpus store | packit | 5.82 | 4.15 | 9,596,652 | 6 |
| real corpus store | zip2-rs | 4.79 | 5.34 | 9,596,652 | 6 |

Peak RSS for the same runs (`VmHWM`): packit 29,052 KB, zip2-rs 20,860 KB.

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

- Known-size whole-buffer (Task A1, `inflateInto(..., expectedSize)` /
  `DeflateCodec` with `opts.expectedSize`) uses `inflate_fast2`. Task A2
  moved the incremental `InflateStream`, the sink path
  (`inflateToSinkConsumed`) and the unknown-size growable `inflateInto`
  onto the persistent resumable `inflate_state.nim` core (reusing the
  fast2 tables); `inflate_fast.nim` and the bit-by-bit reference remain
  fallback/oracle. The raw `inflateConsumed` seq API still goes through
  the `inflate_fast` fallback engine.
- ARM measurements are pending; do not treat the x86_64 figures as final
  threshold proof.
- Compression, CRC32 and the remaining roadmap items are tracked in
  `STATUS.md`; their detailed history and experiments are in
  `PERFORMANCE_HISTORY.md`.
