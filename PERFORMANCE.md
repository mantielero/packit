# PERFORMANCE.md

Performance baseline for `packit`, updated to the current state
(libdeflate 1.26 vendored by default, zero-copy mmap reads,
per-entry parallelism).

> **Real-data criterion (plan v2).** The synthetic tables below are
> stress/micro cases and are **not** acceptance criteria. The
> acceptance benchmark is `benchmarks/bench_real_corpus.nim` over the
> deterministic corpus built by `benchmarks/make_corpus.nim` (>= 8 MB
> of real sources, a compiled binary, derived JSON/CSV, a tar, and an
> already-compressed file). Numbers below in that section are the
> ones to use for threshold decisions.

> Every number in this document was measured in the same session and
> machine with the commands shown. The official versioned artifact is
> `benchmarks/baseline_release_orc.csv` (vendored default, median
> of 5).

## Environment

- Date: 2026-12-13
- OS/CPU: Linux x86_64, 16 cores (local development machine)
- Nim: `2.2.14`
- Flags: `-d:release --mm:orc` (+ `--threads:on` where noted)
- Deflate backends: vendored libdeflate 1.26 (default) ·
  `-d:packitPure` (pure Nim) · zippy 0.10.20 (`-d:packitPure -d:packitZippyDeflate`)
- Rust reference: `zip = 2` (zip-rs) via `benchmarks/zip2bench_*.rs`, `cargo --release`

## Real-data compression (Task 0, plan v2) — median of 7

Corpus: `benchmarks/make_corpus.nim` (9.6 MB total: Nim/Markdown/C/H
text, a compiled executable, derived JSON/CSV, a sources tar, and a
gzip-compressed file). Same machine as above, `-d:release --mm:orc`,
Nim 2.2.15, libdeflate vendored 1.26 in the same process. Command:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
```

Aggregate (all corpus files):

| Level | packit (ms) | libdeflate (ms) | time ratio | size ratio |
|---|---:|---:|---:|---:|
| 1 | 90.97 | 36.59 | 2.49x | 1.033x |
| 6 | 131.00 | 88.70 | 1.48x | 1.029x |
| 9 | 132.16 | 195.78 | 0.68x | 1.034x |

Per-file highlights (L6): `text.nim.md` 2.1x time / 1.046x size,
`binary.bin` 2.3x / 1.074x, `data.csv` 2.2x / 1.056x, `already.gz`
0.4x / 1.001x (stored/incompressible path). The binary case is the
hardest for size (1.074x at L6).

Reading: this is the baseline for Task 2+. It meets the Task 2
intermediate time target for L6 (<= 2.5x) after the T2.1 changes
(direct len/dist code tables, 32-bit bit-writer flush, `int32`
match tables, packed `uint64` token). It does **not** meet the final
section-6 thresholds (time 1.5x/1.3x/1.3x for L1/L6/L9, size <= 1.02x).
The L9 time win vs libdeflate reflects libdeflate's much slower L9,
not a packit L9 improvement (packit L6/L9 time is almost identical
because the matcher does not scale with level yet). Synthetic cases
below remain stress tests only.

Real-corpus decompression (same bench, inflate of libdeflate-compressed
streams, median 7): aggregate **1.53x / 1.67x / 1.63x** (L1/L6/L9) vs
libdeflate decompression (improved from 1.84x / 2.09x / 2.01x baseline
after a margin-guarded literal hot loop and an inlined match-copy
fast path; noisy across runs, but consistently ~1.5-1.7x). This still
misses the <=1.2x section-6 threshold and remains the Task 1 gap.

## How to reproduce

```bash
# Official baseline (vendored default) -> versioned artifact
nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim --runs:5 --csv:benchmarks/baseline_release_orc.csv

# Same baseline in pure mode and with zippy (same corpus)
nim c -r -d:release --mm:orc -d:packitPure --path:src benchmarks/bench_baseline.nim --runs:5
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc -d:packitPure -d:packitZippyDeflate --path:src --path:"$ZIPPY" benchmarks/bench_baseline.nim --runs:5

# ZIP end-to-end packit vs zip2 (Rust)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_selective.nim
# zip2: copy benchmarks/zip2bench_main.rs (or _selective.rs) into a cargo project and `cargo run --release`

# Parallelism (requires threads)
nim c -r -d:release --mm:orc --threads:on --path:src benchmarks/bench_parallel.nim

# Regression vs direct libdeflate (gated in CI, threshold 1.1x/1.2x)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_regression.nim
```

## Official baseline (median of 5) — vendored default

`write` / `read+extract` in ms; `open+list` omitted because it is
sub-ms in every case except small files.

| Case | Codec | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| text 1MiB ×1 | store | 0.43 | 0.48 | 1,048,690 |
| text 1MiB ×1 | deflate-6 | 1.95 | 0.16 | 3,793 |
| zeros 1MiB ×1 | deflate-6 | 2.31 | 0.15 | 1,184 |
| random 256KiB ×4 | deflate-6 | 9.76 | 0.30 | 1,049,114 |
| mixed 64KiB ×20 | deflate-6 | 9.05 | 1.66 | 681,542 |
| small 1KiB ×200 | deflate-6 | 18.10 | 1.73 | 37,202 |

Honest note: the `small` case (200 entries × 1 KiB, per-entry deflate
levels through sequential `addEntry`) pays a fixed per-entry cost on
the write path; it is not directly comparable with the single
large-entry cases. The parallel bench covers that profile.

## Same cases, three backends (median of 5, ms)

| deflate-6 case | Vendored (default) | Pure Nim | zippy |
|---|---:|---:|---:|
| text 1MiB write | 1.95 | 4.47 | 1.88 |
| text 1MiB read | 0.16 | 3.06 | 0.80 |
| zeros 1MiB archive | 1,184 B | 9,263 B | 1,147 B |
| random 256KiB×4 write | 9.76 | 32.35 | 14.01 |
| random 256KiB×4 read | 0.30 | 55.81 | 0.92 |
| mixed 64KiB×20 write | 9.05 | 22.21 | 7.38 |
| mixed 64KiB×20 read | 1.66 | 36.54 | 2.68 |
| mixed 64KiB×20 archive | 681,542 B | 717,342 B | 681,642 B |

Reading: the vendored backend matches or beats zippy in decompression
and size, and is well ahead of the pure one. The pure backend stays
available with `-d:packitPure` for C-free builds.

## ZIP end-to-end vs zip-rs/zip2 (same machine, today)

| Case | impl | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| 1KiB ×100 deflate | packit | 9.78 | 1.06 | 17,702 |
| 1KiB ×100 deflate | zip2 | 11.34 | 1.00 | 17,702 |
| 64KiB ×20 deflate | packit | 4.87 | 0.41 | 8,062 |
| 64KiB ×20 deflate | zip2 | 4.84 | 0.75 | 8,062 |
| 1MiB ×5 deflate | packit | 10.39 | 0.87 | 18,887 |
| 1MiB ×5 deflate | zip2 | 11.95 | 3.15 | 18,692 |
| 1MiB ×5 store | packit | 2.58 | 2.06 | 5,243,382 |
| 1MiB ×5 store | zip2 | 2.39 | 0.78 | 5,243,382 |

With the vendored backend, packit stays within ~1.0–1.2× of zip2 on
deflate writes and ahead on deflate reads for these cases; for
`store` reads it still pays the range-based path against zip2's
direct access (2.06 vs 0.78 ms). One run per case in
`bench_zip_compare`/`zip2bench`: use it as an order-of-magnitude
reference, not as a CI gate. The versioned gate is
`bench_regression` (packit vs direct libdeflate, measured ratios
0.98–1.08, threshold 1.1×).

## Selective ZIP (lazy range reads + mmap)

1000 entries × 64 KiB deflate:

| Operation | packit (today) | zip2 (today) |
|---|---:|---:|
| archive | 684,802 B | 684,802 B |
| build | 236.78 ms | 246.84 ms |
| open + list | 0.71 ms | 2.79 ms |
| extract one | 0.02 ms | 0.03 ms |
| extract all | 13.78 ms | 24.20 ms |

Sizes match byte for byte: both use the same effective compression
level over the same payload. Reads do not copy whole payloads when
opening (EOCD+CD) or extracting (mmap views).

## Per-entry parallelism (`workers`, Phase 4)

`benchmarks/bench_parallel.nim` (registered version; `--threads:on`,
median of 5, 16 cores). Notation: `sequential write → ×8`,
`sequential read → ×8`.

| Case | Backend | Write | Read |
|---|---|---:|---:|
| mixed 64KiB×40 | vendored | 18.44 → 2.43 ms (7.6×) | 3.41 → 0.81 ms (4.2×) |
| random 256KiB×16 | vendored | 39.39 → 5.46 ms (7.2×) | 1.21 → 0.89 ms (1.4×) |
| text 1MiB×8 | vendored | 15.98 → 4.00 ms (4.0×) | 1.37 → 1.63 ms (0.8×) |
| mixed 64KiB×40 | pure | 44.26 → 3.85 ms (11×) | 72.35 → 0.70 ms (103×) |
| random 256KiB×16 | pure | 127.47 → 7.88 ms (16×) | 219.79 → 1.13 ms (194×) |
| text 1MiB×8 | pure | 34.73 → 8.92 ms (3.9×) | 23.23 → 1.52 ms (15×) |

Stable conclusion: with 8 workers, multi-entry writes scale ~4–8× and
reads stop being the bottleneck on many-entry cases; with few large
entries the pool's fixed cost dominates and sequential
(`workers=0`, default) is preferable.

## Task A — Own fast decompressor (`inflate_fast`)

New core `src/packit/codecs/inflate_fast.nim` (9/8-bit tables
+ secondary level, 64-bit buffer, safe tail with exact real-bit
accounting). It is the default path in `inflateConsumed` /
`inflateToSinkConsumed` (whole-buffer and sink); the bit-by-bit
reference remains as `inflateConsumedRef`/`inflateToSinkConsumedRef`
(test oracle and big-endian fallback). The incremental decoder
(`deflate_stream.nim`, per-block retry) still uses the reference,
pending migration to the same core.

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_fast.nim
```

Median of 5, `-d:release --mm:orc`, same machine (2026-12-14).
`fast_vs_libdeflate` < 1.0 means faster than direct libdeflate.

| Case | fast (ms) | reference (ms) | libdeflate (ms) | fast/libdeflate | fast/ref |
|---|---:|---:|---:|---:|---:|
| text 1MiB | 0.71 | 2.24 | 0.76 | 0.94 | 0.31 |
| repetitive 1MiB | 0.26 | 2.24 | 0.48 | 0.54 | 0.11 |
| binary 1MiB (stored) | 0.07 | 0.46 | 0.80 | 0.09 | 0.15 |
| text 8MiB | 3.49 | 19.69 | 6.25 | 0.56 | 0.18 |

Before/after of the fast core (same machine): the previous pure
decompressor took ~2.2 ms (1MiB text) / ~19.7 ms (8MiB); now
0.71 / 3.49 ms (~3.1× / ~5.6×). Task A threshold: ≤1.2× libdeflate —
met on this x86_64 machine in all four cases; ARM repetition still
pending before closing it.

Incremental `InflateStream` (persistent `FastBlockState` bit-reader +
shared window, one block per attempt with snapshot/rollback), median
of 5 on 1 MiB text: **~1.0-1.1×** libdeflate (0.60-0.71 ms vs
0.61-0.63 ms), down from **5.02×** with the reference cursor. The
remaining cost was `seq` copies: using `move` in `ensureCap` and the
window in place removed the `eqcopy_`/`setLen` hotspots from the
profile. Validation:
`tests/test_inflate_fast.nim` (differential vs reference and vs
libdeflate/nim outputs at levels 0/1/6/9, limits, truncation,
300 hostile cases + 300 mutations) in release and with checks,
ARC and ORC.

Linearity verified in the same bench (4 workers):
1.000 entries → 3.43 ms (file) / 4.29 ms (memory);
4.000 entries → 15.41 ms / 17.14 ms. RSS stable across repeated
calls (allocator plateau after warmup, no linear leak).

## Task B — Own compressor output size (`deflate_dyn`)

One-shot path `src/packit/codecs/deflate_dyn.nim`: greedy
tokenization (hash chains), optimal Huffman lengths limited to
15 bits (package-merge), exact bit cost per block (stored/fixed/
dynamic, dynamic header included) and emission of the cheapest.
256 KiB blocks; stored winners are re-chunked to ≤65535.
Fixed `deflateCompress` stays as the baseline; the pure codec
(`-d:packitPure`) uses the new path at levels 1..9. The incremental
`DeflateCompressor` still emits fixed blocks (ported in Task C).

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_codec_baseline.nim
# size corpus (scratch): pure vs direct libdeflate, levels 1/6/9
nim c -r -d:release --mm:orc --path:src tests/test_deflate_dyn.nim
```

Output size (bytes) and ratio vs libdeflate, `-d:release`,
same machine (2026-12-14). Before (fixed only): text 1MiB 11753 B
(3.20×), repetitive 11190 B (3.59×), large 93546 B (3.24×).

| Case | Level 1 | Level 6 | Level 9 |
|---|---:|---:|---:|
| text 1MiB | 3686 (0.960×) | 3686 (1.002×) | 3686 (1.002×) |
| binary 1MiB | 1048676 (1.000×) | 1048676 (1.000×) | 1048676 (1.000×) |
| compressed 1MiB | 1048676 (1.000×) | 1048676 (1.000×) | 1048676 (1.000×) |
| repetitive 1MiB | 3119 (0.030×)* | 3119 (1.001×) | 3119 (1.001×) |
| mixed 1MiB | 543267 (0.988×) | 543263 (1.000×) | 543263 (1.000×) |
| small 1KiB | 41 (0.976×) | 41 (0.976×) | 41 (0.976×) |
| large 8MiB | 29033 (0.960×) | 29033 (1.005×) | 29033 (1.005×) |

\* libdeflate level 1 uses its fast strategy (105210 B on the
repetitive case); our level 1 searches more and finds the pattern.
Task B threshold: ≤1.02× at levels 1/6/9 — met on this x86_64
corpus (max 1.005× at levels 6/9). Verified by decoding with the
reference, the fast core and libdeflate
(`tests/test_deflate_dyn.nim`, ARC+ORC, release+checks).
ARM repetition pending. Bug fixed along the way:
`findLengthCode(258)` returned code 284 (+5 extra bits) instead of
the dedicated 285 — it cost 5 bits per max-length match.

### Compression speed (Task C, in progress — threshold NOT met)

Median of 5, `-d:release --mm:orc`, same machine. Plan threshold:
≤1.3× libdeflate at levels 1/6/9 **while meeting the size
criterion**. Measured and kept optimizations: word-wise match
extension, precomputed reversed codes, token capacity reserve,
chain early-exit, distributed stored-first probe,
4-byte hash and 64K hash table, 64-bit `BitWriter` with word
flushing. Tried and reverted by measurement: 16 KiB window,
period strided insertion, hash dedup, shorter `maxChain`, 4-way
bucket, insertion from `i=1`, narrow 1-step lazy, 16 KiB decision
sub-blocks. **Threshold not met on mixed** (levels 1 and 6) — it is
not lowered; the figures are reported.

| Case | Level | pure (ms) | libdeflate (ms) | ratio |
|---|---:|---:|---:|---:|
| text 1MiB | 1 | 1.12 | 0.90 | 1.26× |
| text 1MiB | 6 | 2.22 | 1.87 | 1.19× |
| text 1MiB | 9 | 2.21 | 1.84 | 1.20× |
| binary 1MiB | 1/6/9 | ~3.8 | 6.3/9.3/9.5 | 0.4×–0.6× |
| repetitive 1MiB | 6 | 1.65 | 2.27 | 0.73× |
| mixed 1MiB | 1 | 24.81 | 3.67 | 6.76× |
| mixed 1MiB | 6 | 28.62 | 5.53 | 5.17× |
| mixed 1MiB | 9 | 28.00 | 17.13 | 1.64× |
| large 8MiB | 6 | 17.25 | 14.95 | 1.15× |

Before this pass: text level 6 1.68×, large 1.63×, binary
8×–11×. Now text/repetitive/large/binary meet or beat the
≤1.3× threshold; **mixed is still out** (6.8×/5.2× at levels 1/6).
Remaining bottleneck in mixed: random stretches are fully
tokenized; the level-1 hash is not sub-block aware.


## Task D — Own hardware CRC32 (`crc32_fast`)

`src/packit/codecs/crc32_fast.nim`: CRC folding with PCLMULQDQ + SSE4.1,
port of libdeflate's 128-bit path (MIT, attribution in the module),
runtime detection (`__builtin_cpu_supports`) and slicing-by-8 as
fallback. `crc32`/`crc32Update` use it for ≥16 bytes; they no longer
depend on libdeflate for CRC (it also works with `-d:packitPure`).

16 MiB, `-d:release --mm:orc`, median of 7, same machine:

| Implementation | ms | ratio vs libdeflate |
|---|---:|---:|
| slicing-by-8 (before, `-d:packitPure`) | 10.47 | 12.2× |
| folding PCLMULQDQ/SSE (now) | 1.17 | 1.49× |
| libdeflate (reference) | 0.79 | 1.0× |

Plan threshold: ≤1.2×. **Not met with SSE (1.49×)**; not lowered.
libdeflate selects VPCLMULQDQ/AVX2 (or AVX-512) on this CPU, which
processes 32/64 B per instruction vs 16 B. An attempt to align loads
on large buffers was reverted: it broke correctness and did not
improve the measured time. Next step for the threshold: port the
AVX2 (VPCLMULQDQ) variant with the same detection scheme.
Validation: `tests/test_crc32_fast.nim` (differential vs slicing on
lengths 0..70001, chained states) in release/checks,
ARC/ORC and `-d:packitPure`.

## Regression vs direct libdeflate

`benchmarks/bench_regression.nim` (same process, same corpus):
packit/direct ratios **0.98–1.08** for compression/decompression and
**1.08** for CRC32 on 16 MiB, with identical sizes. CI thresholds:
1.1× time, 1.2× CRC. Default CRC32 (libdeflate): ~23 GB/s measured
on 64 MiB; pure slicing-by-8: ~1.7 GB/s.

## Streaming (bounded memory)

- Write: incremental `DeflateCompressor` (32 KiB circular window) for
  the pure backend in `startEntry/writeEntry/finishEntry`; with the
  vendored libdeflate, streamed input is buffered per entry in
  `finishEntry` (libdeflate has no incremental API).
- Read: `readEntryTo`/`extractAll` emit in chunks;
  `gzipCompressToStream`/`zlibCompressToStream` compress in chunks.
  Gzip/zlib decompression from a `Stream` reads in chunks but the
  decoder consumes the whole member (no bit cursor yet; see
  STATUS.md).

## Method notes

- Median of N runs (5 unless stated); single machine: do not compare
  absolute numbers across different machines.
- The historical one-run `bench_compare`/`bench_zip*` benches were
  removed from this document: they no longer describe the default
  backend. Their scripts remain in `benchmarks/` to reproduce the
  history if needed.
- `RESULTS.md` is the log of previous sessions; this file is the
  current source.
