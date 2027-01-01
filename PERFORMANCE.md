# PERFORMANCE.md

Current measured performance snapshot for `packit`. This file is the quick
comparison of packit with **libdeflate**, **zippy**, **miniz_oxide** and
**zip2-rs**.
Historical detail, methodology, experiment evolution and reproduction
notes live in `PERFORMANCE_HISTORY.md`; do not add historical logs here.

## Environment

Measured 2026-12-18 (deflate/miniz_oxide comparison refreshed 2026-12-31)
on Linux x86_64:

- CPU: AMD Ryzen 7 5800H (Zen3), 8 cores / 16 threads, 16 MiB L3 cache
- RAM: 13 GiB; kernel `7.3.4-arch1-1`
- Nim 2.2.14, `-d:release --mm:orc`, median of 9 runs unless noted
- References: system libdeflate 1.26 (opt-in with
  `-d:packitLibdeflate`), zippy 0.10.20, miniz_oxide 0.9.1 (Rust helper
  `benchmarks/miniz_oxide_ref`, `--release`), zip2-rs 2.6.1 (`zip = 2`,
  `--release`), system libzstd 1.5.7

Real corpus: `benchmarks/make_corpus.nim` (>= 8 MB deterministic corpus).
Ratios are time ratios (lower is better); size ratios are output bytes /
libdeflate output bytes.

Packit's default deflate backend is the own pure-Nim codec
(`deflate.nim` / `inflate_fast2`); system libdeflate is opt-in with
`-d:packitLibdeflate` (legacy alias `-d:packitLibdeflateSystem`).

## Unified real-corpus comparison vs libdeflate

All numbers below are measured on `benchmarks/corpus` (median 9 for raw
DEFLATE; single run for ZIP end-to-end). Ratios are time/output ratios
against libdeflate = 1.00x; lower is better; **bold** marks the best
implementation in that column. L1/L6/L9.

### Times (ratio vs libdeflate)

| Implementation | Deflate compress L1/L6/L9 | Deflate decompress L1/L6/L9 | ZIP write/read L6 |
|---|---:|---:|---:|
| libdeflate (reference / `-d:packitLibdeflate`) | 1.00 / **1.00** / **1.00** | **1.00 / 1.00 / 1.00** | **1.00 / 1.00** |
| packit own codec (default) | 1.11 / 1.10 / 1.09 | 1.13 / 1.13 / 1.15 | - |
| zippy | **0.64** / 1.58 / 1.14 | 2.09 / 1.92 / 1.91 | - |
| miniz_oxide 0.9.1 | 1.21 / 2.95 / 1.86 | 2.24 / 2.14 / 2.10 | - |
| zip2-rs | - | - | 2.88 / 2.16 |

ZIP times use packit with the libdeflate backend (`-d:packitLibdeflate`)
as the libdeflate row. zip2-rs is a ZIP container (no raw-codec row);
raw-codec benchmarks are packit own, libdeflate, zippy and miniz_oxide.
miniz_oxide and zippy decompression times include allocating the output
because their one-shot APIs have no known-size/preallocated variant.

### Compression efficiency (output bytes / libdeflate bytes)

| Implementation | Deflate L1/L6/L9 | ZIP archive L6 |
|---|---:|---:|
| libdeflate (reference / `-d:packitLibdeflate`) | **1.000 / 1.000 / 1.000** | **1.000** |
| packit own codec (default) | **1.000 / 1.000 / 1.000** | - |
| zippy | 1.122 / 1.050 / 1.059 | - |
| miniz_oxide 0.9.1 | 1.186 / 1.003 / 1.012 | - |
| zip2-rs | - | 1.004 |

The own deflate encoder is byte-identical to libdeflate over the 54
corpus/level cells.

### Memory (peak RSS, KB; lower is better)

| Implementation | Workload | Peak RSS (KB) | Delta vs input+output baseline | Best |
|---|---|---:|---:|---|
| libdeflate | raw decode text L6 | 10,528 | +12 | **decoder** |
| packit integrated | raw decode text L6 | 12,100 | +1,584 | |
| zippy | raw decode text L6 | 26,960 | +16,444 | |
| packit ZIP (`-d:packitLibdeflate`) | ZIP write+read real corpus | 40,660 | - | |
| zip2-rs | ZIP write+read real corpus | 20,956 | - | **ZIP** |

Raw-decode baseline (compressed input + decoded output only) is 10,516 KB;
packit's extra RSS is dominated by the required padded compressed-input
copy. ZIP memory includes all 9.6 MB of corpus input files loaded in the
process (Linux `/proc/self/status` VmHWM; packit benchmark prints
`vmhwm_kb`, zip2 Rust benchmark prints `vmhwm_kb`).

Best per axis: **libdeflate** for raw-deflate compression/decompression
time and decoder memory; **packit own** ties libdeflate for compression
size and is the fastest pure-Nim codec at L6/L9 (1.09-1.10x vs
libdeflate), while **zippy** is faster at L1 (0.64x vs 1.11x, but
produces ~12% larger output); **miniz_oxide** is the slowest compressor
at L6/L9 (2.95x/1.86x) and its one-shot decoder is 2.1-2.2x slower than
libdeflate, with L6/L9 output close to libdeflate (1.003x/1.012x) but
~19% larger at L1; **packit ZIP with libdeflate backend** for ZIP
write/read time and archive size; **zip2-rs** for ZIP process memory.

## Deflate decompression — real corpus (packit / libdeflate)

Geometric mean per file class, integrated whole-buffer known-size path
(`inflateFast2` via `inflateInto(..., expectedSize)`), same exact-size
preallocated-output conditions as libdeflate (`benchmarks/bench_real_corpus.nim`):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.14x | 1.14x | 1.16x |
| binary | 1.16x | 1.17x | 1.18x |
| json-csv | 1.13x | 1.12x | 1.17x |
| tar | 1.12x | 1.13x | 1.14x |
| compressed | 1.09x | 1.08x | 1.09x |
| **overall geo mean** | **1.13x** | **1.13x** | **1.15x** |

The direct-fast2 benchmark (`benchmarks/bench_inflate_fast2.nim`, same corpus
and median 9) measured per class 1.08x-1.17x and overall
**1.12x / 1.15x / 1.14x** (L1/L6/L9). The 1.6x milestone is met; all
integrated class cells are <=1.18x and all direct cells <=1.17x on this run,
so the 1.2x meta is met on this x86_64 run but is **not declared met** until
ARM repetition (see XZ/ARM notes). ARM repetition is pending.

Zippy reference (whole-buffer pure-Nim API; its timing includes allocating
the output because it has no known-size/preallocated inflate):
fast2/zippy was 0.44x-0.78x per class and **0.54x / 0.60x / 0.60x overall**
(L1/L6/L9); directly against libdeflate on the same real corpus, zippy was
**2.09x / 1.92x / 1.91x** slower.

miniz_oxide reference (`benchmarks/miniz_oxide_ref`, one-shot API; its timing
also includes allocating the output): fast2/miniz_oxide was 0.47x-0.69x per
class and **0.50x / 0.54x / 0.54x overall** (L1/L6/L9); directly against
libdeflate on the same corpus, miniz_oxide was
**2.24x / 2.14x / 2.10x** slower. The direct benchmark
(`benchmarks/bench_inflate_direct.nim`, four corpus files at L6) measured
miniz_oxide at 2.34x-2.48x libdeflate and packit at 1.13x-1.17x.

Reproduce:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
```

## Incremental streaming (Task A2) — InflateStream vs libdeflate

`benchmarks/bench_inflate_stream_corpus.nim`, 64 KiB input chunks, median 9,
release/ORC, real corpus, same machine (2026-12-18). Ratio is InflateStream
time over direct libdeflate known-size preallocated decompress (lower is
better):

| File | Now |
|---|---:|
| text.nim.md | 2.41x |
| already.gz | 1.86x |
| binary.bin | 1.93x |
| data.csv | 2.11x |
| data.json | 2.37x |
| sources.tar | 2.18x |
| **geo mean** | **2.13x** |

The persistent resumable `inflate_state` core (exact chunk-aware 64-bit
reader, symbol-boundary suspend/resume, one compacted input tail) drives
`InflateStream`; the `fastSymbols` path decodes whole symbols while at
least 8 real input bytes remain and falls back to the exact path at a
symbol-boundary snapshot for anything unusual. Earlier snapshots measured
6.60x (old block core) and 4.79x (persistent core before `fastSymbols`) on
the previous machine. Whole-input and 1-byte/4 KiB feeds improve much more.
Covered by `tests/test_inflate_incremental.nim`. Known-size whole-buffer
fast2 is unchanged (~1.13-1.15x). ARM and the final per-class/meta
thresholds are pending.

## Deflate compression — real corpus (packit, zippy and miniz_oxide vs libdeflate)

Median of 9, release/ORC, same corpus files and levels for all four codecs
(`benchmarks/bench_real_codec_compare.nim`), every compression output
round-trip checked. Cells are ratios against libdeflate (lower is better);
packit is the pure-Nim codec (`newDeflateCodec`), zippy is 0.10.20 and
miniz_oxide is 0.9.1 (Rust helper). Measurements refreshed 2026-12-31.

Time ratio (packit / zippy / miniz_oxide):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.21x / 0.95x / 1.27x | 1.07x / 1.73x / 2.99x | 1.10x / 1.07x / 1.95x |
| binary | 1.10x / 0.80x / 1.19x | 1.10x / 1.95x / 3.85x | 1.10x / 2.96x / 3.01x |
| json-csv | 1.07x / 1.11x / 1.37x | 1.09x / 1.37x / 2.90x | 1.10x / 0.56x / 1.30x |
| tar | 1.06x / 1.06x / 1.47x | 1.11x / 1.50x / 2.87x | 1.10x / 1.45x / 1.84x |
| compressed | 1.17x / 0.07x / 0.76x | 1.13x / 1.61x / 2.36x | 1.01x / 1.54x / 2.22x |
| **overall geo mean** | **1.11x / 0.64x / 1.21x** | **1.10x / 1.58x / 2.95x** | **1.09x / 1.14x / 1.86x** |

Size ratio (packit / zippy / miniz_oxide):

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.000x / 1.193x / 1.289x | 1.000x / 1.052x / 1.006x | 1.000x / 1.057x / 1.013x |
| binary | 1.000x / 1.097x / 1.105x | 1.000x / 1.106x / 1.017x | 1.000x / 1.110x / 1.020x |
| json-csv | 1.000x / 1.137x / 1.224x | 1.000x / 1.056x / 1.001x | 1.000x / 1.076x / 1.018x |
| tar | 1.000x / 1.177x / 1.302x | 1.000x / 1.032x / 0.993x | 1.000x / 1.039x / 1.004x |
| compressed | 1.000x / 1.001x / 1.000x | 1.000x / 1.001x / 1.000x | 1.000x / 1.001x / 1.000x |
| **overall geo mean** | **1.000x / 1.122x / 1.186x** | **1.000x / 1.050x / 1.003x** | **1.000x / 1.059x / 1.012x** |

Compression thresholds are **met** on this corpus: overall time geo mean
1.11x/1.10x/1.09x (<=1.3x at L6/L9, <=1.5x L1 gate) and size 1.000x
(byte-identical to libdeflate). The current encoder is the rewritten
level-table compressor (`deflate_huff`/`deflate_mf`/`deflate_enc`: fastest,
greedy and lazy/lazy2 parsers with hash chains / row hash, exact stored /
fixed / dynamic choice, length-limited Huffman). ARM repetition is pending.

```bash
nim c -r benchmarks/make_corpus.nim
cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_real_codec_compare.nim
```

## ZIP end-to-end — real corpus (packit vs zip2-rs, single run each)

`benchmarks/bench_zip_compare.nim` (packit with `-d:packitLibdeflate`,
system libdeflate) and `benchmarks/zip2bench_main.rs` (Rust
`zip = 2`, `--release`). Both archives contain all 6 non-empty
`benchmarks/corpus` files.

| Case | Impl | Write (ms) | Read (ms) | Archive (B) | Entries |
|---|---|---:|---:|---:|---:|
| real corpus deflate-6 | packit | 96.28 | 10.48 | 3,701,537 | 6 |
| real corpus deflate-6 | zip2-rs | 277.41 | 22.65 | 3,714,664 | 6 |
| real corpus store | packit | 5.57 | 6.64 | 9,596,652 | 6 |
| real corpus store | zip2-rs | 4.86 | 5.39 | 9,596,652 | 6 |

Peak RSS for the same runs (`VmHWM`): packit 40,660 KB, zip2-rs 20,956 KB.

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_zip_compare.nim
# zip2: build benchmarks/zip2bench_main.rs in a cargo project with
# zip = { version = "2", default-features = false, features = ["deflate"] },
# run from the repository root.
```

## CRC32 — real corpus

Concatenated corpus bytes (9,596,056 B), median of 9, same
`bench_real_codec_compare` run: own VPCLMULQDQ folding CRC (512-bit
AVX-512VL when available, else 256-bit AVX2) 0.346 ms vs libdeflate
0.300 ms (**1.15x**); the <=1.2x threshold is met on this run (the
SSE4.1 path was 2.01x before the 256-bit kernel). ARM repetition is
pending.

## Memory usage — text.nim.md L6 single decode

Peak RSS (`VmHWM`) for one separate process per implementation; input
compressed payload (1.6 MB) + decoded output (6.4 MB) included; baseline
reads input and allocates output without decoding.

| Process | Peak RSS (KB) | Delta vs baseline |
|---|---:|---:|
| baseline (input + output only) | 10,516 | - |
| packit integrated known-size (`inflateInto`) | 12,100 | +1,584 KB |
| inflate_fast2 direct (`inflateFast2Into`) | 12,096 | +1,580 KB |
| old `inflate_fast` path | 12,176 | +1,660 KB |
| libdeflate | 10,528 | +12 KB |
| zippy (output allocated internally) | 26,960 | +16,444 KB |

Packit/fast2 overhead is dominated by the zero-padded compressed-input
copy required by the fast2 contract (compressed size) plus ~45 KB of
reusable decode tables.

## Zstd - real corpus (own pure-Nim codec / libzstd 1.5.7)

`benchmarks/bench_zstd_enc.nim` and `benchmarks/bench_zstd_dec.nim`, release/ORC,
median 9 after warm-up, Ryzen 7 5800H (Zen3), x86_64 only (ARM pending).
Reference is the system libzstd 1.5.7 build (`libzstd.so.1`). Own encoder
runs with the checksum off to match libzstd's default. Every frame is
accepted by libzstd and by the own decoder.

Compression time (own / libzstd), geo mean over 54 cells: **1.201x**
(threshold 1.3x; per-level geo mean L1 1.49x, L2 1.49x, L3 1.22x, L4 1.15x,
L5 1.08x, L6 1.13x, L7 1.10x, L8 1.08x, L9 1.15x).

| file | L1 | L2 | L3 | L4 | L5 | L6 | L7 | L8 | L9 |
|---|---|---|---|---|---|---|---|---|---|
| already.gz | 3.05 | 3.18 | 1.20 | 1.14 | 1.15 | 1.14 | 1.00 | 0.97 | 1.05 |
| binary.bin | 1.33 | 1.28 | 1.33 | 1.37 | 1.02 | 1.08 | 1.11 | 1.11 | 1.24 |
| data.csv | 1.43 | 1.36 | 1.28 | 1.07 | 1.22 | 1.17 | 1.16 | 1.17 | 1.23 |
| data.json | 1.28 | 1.26 | 1.24 | 1.19 | 1.02 | 1.15 | 1.12 | 1.08 | 1.13 |
| sources.tar | 1.24 | 1.25 | 1.22 | 1.16 | 1.09 | 1.20 | 1.18 | 1.13 | 1.20 |
| text.nim.md | 1.21 | 1.27 | 1.06 | 0.99 | 1.01 | 1.04 | 1.05 | 1.04 | 1.06 |

Compressed size (own / libzstd), geo mean **1.0058x** (threshold 1.02x):

| file | L1 | L2 | L3 | L4 | L5 | L6 | L7 | L8 | L9 |
|---|---|---|---|---|---|---|---|---|---|
| already.gz | 1.000 | 0.996 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 | 1.000 |
| binary.bin | 1.002 | 1.004 | 1.006 | 1.005 | 1.004 | 1.003 | 1.003 | 1.005 | 1.005 |
| data.csv | 1.011 | 1.006 | 1.007 | 1.004 | 1.004 | 1.002 | 1.002 | 1.001 | 1.001 |
| data.json | 1.023 | 1.022 | 1.008 | 1.008 | 1.007 | 1.003 | 1.003 | 1.002 | 1.002 |
| sources.tar | 1.008 | 1.011 | 1.009 | 1.008 | 1.006 | 1.005 | 1.004 | 1.004 | 1.004 |
| text.nim.md | 1.011 | 1.017 | 1.013 | 1.013 | 1.011 | 1.010 | 1.009 | 1.010 | 1.010 |

Not met per cell: time `already.gz` L1 (3.05x) and L2 (3.18x), `binary.bin`
L1/L3/L4 (1.33x-1.37x), `data.csv` L1/L2 (1.43x/1.36x); size `data.json`
L1/L2 (1.023x/1.022x). Decompression (`bench_zstd_dec`): geo mean 1.46x /
1.49x / 1.49x / 1.47x at L1/3/5/9 (1.48x overall), single cells 1.02x-1.68x,
so the 1.2x threshold is **not met**. Earlier 1.12-1.16x (decode) and
1.105x (encode) figures came from a Windows build whose libzstd was slower
on the reference side; the system Linux libzstd 1.5.7 build is faster (for
example `already.gz` L1 ~0.21 ms), so the ratios above are higher. Values
are reported as measured. Streaming compress/decompress still buffers
whole inputs.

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

## XZ — real corpus (packit pure-Nim vs liblzma 5.8.5, X1)

`benchmarks/bench_xz_compare.nim` + `benchmarks/bench_xz_liblzma.py`,
measured 2026-12-29 on Linux x86_64 AMD Ryzen 7 5800H, Nim 2.2.14
`-d:release --mm:orc`, Python 3.14 / liblzma 5.8.5 (`CHECK_CRC64`),
levels 1/6/9. Corpus: the five files `binary.bin`, `data.csv`,
`data.json`, `sources.tar`, `text.nim.md`. Each operation runs in a fresh
child process; median of 3 compression / 5 decompression runs after one
warm-up; outputs are round-tripped and compared byte-for-byte before use.
Ratios are packit / liblzma (lower is better), geometric mean over files:

| Level | Compress time | Compress size | Decompress time | Compress mem delta | Decompress mem delta |
|---|---:|---:|---:|---:|---:|
| 1 | 1.12x | 1.085x | **1.43x** | 1.86x | 0.25x |
| 6 | 0.44x | 1.148x | **1.34x** | 1.75x | 0.24x |
| 9 | 0.41x | 1.141x | **1.18x** | 2.28x | 0.32x |

X1 fast decoder replaces the X0 decoder/CRC path; the X0 decompression
ratios were 3.35x/3.70x/3.30x (L1/L6/L9). Per-file X1 decompression ratios
were 1.29-1.52x at L1, 0.80-1.70x at L6 and 0.74-1.54x at L9 under host
timing noise; the geometric mean meets the <=1.5x target at all levels but
the <=1.25x stretch is not met at L1/L6. Compression time/size are
essentially unchanged from X0 and remain governed by X2 (size 1.085x/
1.148x/1.141x vs limits 1.05x/1.02x/1.02x).

Peak memory is `VmHWM` from `/proc/self/status` inside each child process,
minus a data-only baseline process (compression baseline loads the input
only; decompression baseline loads original + compressed input and
preallocates the decoded output, no codec state). At L6 `text.nim.md`
the packit decoder delta is now 216 KB with an 8 MiB dictionary (X0:
36,760 KB), below the dictionary + 4 MiB target; liblzma's delta is
12,544 KB. All five files are 0.02-1.13x of liblzma's decoder delta.

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_compare.nim
# optional: --gate --csv:xz_compare.csv --packit-csv:packit.csv --lib-csv:lib.csv
```

## XZ / LZMA2 — real corpus vs liblzma

Measured 2027-01-01 on the same Linux x86_64 host with release/ORC and
isolated-process medians (3 compression / 5 decompression runs), comparing
`packit`'s own pure-Nim XZ codec with liblzma 5.8.5 (Python `lzma` preset
levels 1/6/9, CRC64 check) on the 5-file real corpus. Ratios are
packit / liblzma (lower is better), geometric mean over files; every
compressed output was round-tripped byte-for-byte and decompressed output
verified. Run with `benchmarks/bench_xz_compare.nim --gate`.

| Level | Compress time | Compress size | Decompress time | Decompress mem delta |
|---|---:|---:|---:|---:|
| 1 | 1.11x (repeat 1.05-1.06x) | 1.020x | 1.25x | 0.26x |
| 6 | 1.40x | 1.017x | 1.32x | 0.23x |
| 9 | 1.04x | 1.017x | 1.19x | 0.31x |

The joint compression gate (time <=1.5x and size <=1.05x at L1 / <=1.02x at
L6/L9) and decompression time gate (<=1.5x) pass on this host (X0-X2).
Level 1 compressed bytes are byte-identical to the X2 baseline after the
2027-01-01 output-preserving fast-mode follow-up; callgrind compression-only
instructions dropped 811.2M -> 665.7M (-18.0%) on `binary.bin` and
6.879B -> 5.303B (-22.9%) on `text.nim.md`. The decoder memory target
(<=dictionary + 4 MiB) is met; the encoder uses more process memory than
liblzma because of its BT4 tree links. X3 opt-in block parallelism and
CRC64/SHA-256 hardware acceleration (X4) are implemented (figures below);
X5 integrations are complete (streaming `.tar.xz`, block index metadata API,
ZIP method decision) and X6 robustness/fixtures/differential validation are
complete (the differential CLI suite probes `xz --riscv` and skips only
RISC-V CLI cases on older XZ Utils), while X7 ARM validation remains
pending (no ARM host available); see `XZ_PLAN.md`.

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_compare.nim --gate
```

### XZ block parallelism (X3)

Measured 2026-12-30 on the same x86_64 host, release/ORC, `--threads:on`,
32 MiB deterministic mixed payload, 8 MiB blocks, 4 workers pinned to four
physical cores (`taskset -c 8,10,12,14`), interleaved warm-up and median of 7
runs. Parallel output was verified byte-identical to sequential compression
and round-tripped byte-for-byte before timing.

| Level | Compress ms (1 -> 4 workers) | Encode speedup | Decompress ms (1 -> 4 workers) | Decode speedup |
|---|---:|---:|---:|---:|
| 1 | 1672.9 -> 562.3 | 2.98x | 227.0 -> 61.5 | 3.69x |
| 6 | 4058.3 -> 1222.6 | 3.32x | 205.8 -> 55.7 | 3.70x |
| 9 | 4176.3 -> 1355.9 | 3.08x | 204.7 -> 56.6 | 3.62x |

Decode and L6/L9 encode exceed the 3x target on 4 cores; L1 encode is
2.93-3.36x across repeated runs because this shared host scales clocks down
when 4 cores run concurrently (single 8 MiB L1 block 387 ms alone vs ~500 ms
on 4 busy cores). `workers` defaults to 0 (sequential); values > 1 require
`--threads:on` and otherwise fall back sequentially with identical output.

```bash
nim c -d:release --mm:orc --threads:on --path:src \
  -o:/tmp/opencode/bench_xz_parallel benchmarks/bench_xz_parallel.nim
taskset -c 8,10,12,14 /tmp/opencode/bench_xz_parallel \
  --size:32MiB --blocks:8MiB --level:1,6,9 --workers:1,4 --runs:7
```

### XZ checksum acceleration (X4)

Measured 2026-12-30 on the same x86_64 host, release/ORC, real corpus
(`binary.bin`, `data.csv`, `data.json`, `sources.tar`, `text.nim.md`).
`benchmarks/bench_xz_checks.nim` times packit's CRC64 and SHA-256 and
`benchmarks/bench_xz_checks_ref.py` times liblzma 5.8.5 `lzma_crc64` via
ctypes and Python 3.14 `hashlib` SHA-256 with identical per-file iteration
counts (64 MiB CRC64 / 16 MiB SHA-256 target bytes per sample), 2 warm-ups,
median of 9 runs. Every digest was compared between implementations. Ratios
are packit / reference, geometric mean over the five files:

| Check | Scalar baseline | Accelerated | Gate |
|---|---:|---:|---|
| CRC64 | 6.945x | **0.965x** (16.0 GB/s) | <=1.3x met |
| SHA-256 | 8.493x | **0.998x** (2.0 GB/s) | parity |

Per-file accelerated CRC64 ratios were 0.934-0.995x and SHA-256 0.994-1.000x;
scalar CRC64 was 6.74-7.12x and scalar SHA-256 8.46-8.51x. Instruction and
branch counts (`perf stat -r 5`, 1 MiB of `text.nim.md` processed 8 times,
8 MiB total, release/ORC):

| Path | Instructions | Branches | Branch misses |
|---|---:|---:|---:|
| CRC64 scalar slicing-by-8 | 35.0M | 2.17M | 4.5k |
| CRC64 CLMUL folding | 3.96M | 0.20M | 4.5k |
| SHA-256 scalar | 752.9M | 76.7M | 136.0k |
| SHA-256 SHA-NI | 20.9M | 0.20M | 4.6k |

CRC64 uses PCLMULQDQ + SSSE3/SSE4.1 folding (`crc64_fast.nim`) and SHA-256
uses SHA-NI (`sha256_fast.nim`), both runtime-detected with portable
fallbacks; short CRC64 chunks (<16 bytes), final SHA-256 padding blocks and
non-x86/unsupported hosts stay on the scalar path. The end-to-end
`bench_xz_compare.nim --gate` rerun before commit kept all L1/L6/L9
compression and decompression gates OK (see `XZ_PLAN.md`).

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_checks.nim \
  --runs:9 --gate --csv:/tmp/opencode/x4_checks_bench.csv
```

### X5 `.tar.xz` streaming memory

Measured 2026-12-31 on the same x86_64 host, release/ORC, with an ad-hoc
harness in fresh processes reading `VmHWM` from `/proc/self/status` after
writing one 32 MiB file entry at level 1 (dictionary/encoder settings
identical; output compared byte-for-byte). The streaming writer feeds tar
headers and 64 KiB payload chunks directly into `XzStreamWriter`; the
baseline replicates the previous implementation (tar buffered in a
`StringStream`, then `xzCompress` on `close`):

| Path | Peak `VmHWM` |
|---|---:|
| Streaming `newTarXzFileWriter` | **24,248 KB** |
| Old buffered tar + `xzCompress` | 186,804 KB |

Both outputs were byte-identical. The `xzStreamInfo` metadata parser adds
no codec/payload decode and keeps all untrusted sizes checked against input
bounds. ZIP methods 14/95 remain unsupported with explicit errors, so no new
ZIP codec path is introduced.
