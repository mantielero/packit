# PERFORMANCE_HISTORY.md

Historical performance log, methodology, detailed experiments and evolution
of `packit`. For the current concise comparison snapshot (packit,
libdeflate, zippy, zip2-rs), see `PERFORMANCE.md`.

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

## Real-data compression (Task 0, plan v3) — median of 9

Corpus: `benchmarks/make_corpus.nim` (9.6 MB total: Nim/Markdown/C/H
text, a compiled executable, derived JSON/CSV, a sources tar, and a
gzip-compressed file). Same machine as above, `-d:release --mm:orc`,
Nim 2.2.14, libdeflate vendored 1.26 in the same process. Command:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
```

The benchmark uses the SAME conditions for both sides: libdeflate
decompression is called with known `expectedSize` and a preallocated
output buffer (`decompressInto`, no size-estimation retries); packit
uses `inflateInto` with known `maxOut` and a preallocated buffer.
Ratios are reported per file and per class (geometric mean); the gate
is per class and requires time+size to pass together for a level.

Per-file (median of 9, 2026-12-17, this machine):

| File | class | L1 comp/size/dec | L6 comp/size/dec | L9 comp/size/dec |
|---|---|---:|---:|---:|
| already.gz | compressed | 0.30x / 1.001x / 1.56x | 0.19x / 1.001x / 1.53x | 0.18x / 1.001x / 1.51x |
| binary.bin | binary | 3.16x / 1.039x / 2.97x | 1.93x / 1.074x / 2.98x | 0.83x / 1.081x / 2.97x |
| data.csv | json-csv | 3.37x / 1.047x / 3.39x | 1.63x / 1.056x / 3.31x | 0.58x / 1.077x / 3.15x |
| data.json | json-csv | 3.45x / 1.043x / 3.55x | 1.52x / 1.063x / 3.36x | 0.24x / 1.093x / 3.10x |
| sources.tar | tar | 3.21x / 1.053x / 3.50x | 1.62x / 1.038x / 3.57x | 0.65x / 1.053x / 3.44x |
| text.nim.md | text | 3.00x / 1.058x / 3.33x | 1.59x / 1.046x / 3.37x | 1.03x / 1.056x / 3.29x |

Per-class geometric mean (gate, section 7): all classes OVER (no class
meets dec <= 1.2x; comp/size also miss on real classes). Overall geo
mean (per-file): comp `2.17x / 1.15x / 0.49x`, size `1.040 / 1.046 / 1.060`,
dec `2.94x / 2.91x / 2.81x` (L1/L6/L9).

Reading: the corrected (direct, exact-size) measurement shows the real
decompression gap is ~3.0-3.6x on real data classes (not the ~1.3-1.7x
reported before plan v3, which used the libdeflate adapter's
size-estimation path and under-measured the reference). L9 compression
time is below libdeflate but size is worse (no real lazy/level scaling
yet), so it does not satisfy the joint time+size threshold. Synthetic
cases below remain stress tests only.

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

# inflate_fast2 direct real-corpus decompression (plan v3.1 Task 1)
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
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
(test oracle and big-endian fallback). `inflateInto`/`inflateFastInto`
decompress into a caller-preallocated buffer (used by the v3 bench).

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_fast.nim
```

> **Note (plan v3):** the synthetic 1/8 MiB cases below are stress/micro
> numbers, not acceptance criteria (they previously suggested ≤1.2x).
> The acceptance measurement is the real-corpus direct benchmark
> (`bench_inflate_direct.nim`) with exact-size preallocated output on
> both sides. Real-corpus result (2026-12-17, this machine, median 9):
> `text.nim.md` 3.39x, `binary.bin` 2.99x, `data.json` 3.41x,
> `sources.tar` 3.60x vs libdeflate. Task A (≤1.2x on real data) is **not met**.

Median of 5, `-d:release --mm:orc`, same machine (2026-12-14, synthetic):

| Case | fast (ms) | reference (ms) | libdeflate (ms) | fast/libdeflate | fast/ref |
|---|---:|---:|---:|---:|---:|
| text 1MiB | 0.71 | 2.24 | 0.76 | 0.94 | 0.31 |
| repetitive 1MiB | 0.26 | 2.24 | 0.48 | 0.54 | 0.11 |
| binary 1MiB (stored) | 0.07 | 0.46 | 0.80 | 0.09 | 0.15 |
| text 8MiB | 3.49 | 19.69 | 6.25 | 0.56 | 0.18 |

Before/after of the fast core (same machine): the previous pure
decompressor took ~2.2 ms (1MiB text) / ~19.7 ms (8MiB); now
0.71 / 3.49 ms (~3.1× / ~5.6×). On synthetic cases the core is fast;
on the real corpus the structural gap remains (~3-3.6x), so T1 needs
the structural decode pass (plan v3).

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

## Plan v3.1 Task 1a-1d — isolated `inflate_fast2` (known-size API)

`src/packit/codecs/inflate_fast2.nim` started as a parallel decoder
(isolated during 1a-1d; integrated into the whole-buffer known-size path
in Task A1 below) with the plan-v3.1 contract: zero-padded
input (+64 B), 64-bit LSB bit buffer, overread checked at block/stream
boundaries, table entries carrying extra-bit counts and
exceptional/literal flags, libdeflate-style fast loop (preloaded litlen
entry, up to three fast literals per refill, unconditional refill at the
loop boundary), unrolled match copies (5-word loop, RLE for distance 1,
stepped stores for 2..7), reusable preallocated tables filled by
incremental doubling with a byte-reverse table, and explicit Packit
validations for all untrusted-input conditions. Compiler bound/overflow
checks are disabled locally via a `push` pragma around the module's
explicit checks.

Reproduce (median of 9 per file, release/ORC, same known-size
preallocated-output conditions on both sides, per-class geometric
means):

```bash
nim c -r benchmarks/make_corpus.nim   # if benchmarks/corpus is missing
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
```

The benchmark also times zippy as a pure-Nim whole-buffer reference.
zippy has no known-size/preallocated inflate API, so its timing includes
allocating the output; it is not a gate. In the same runs fast2/zippy was
0.50-0.76x per class and 0.57x/0.59x/0.58x overall (L1/L6/L9).

Two consecutive runs, 2026-12-17, this machine (Nim 2.2.14), run A / run B:

| Class | L1 | L6 | L9 |
|---|---:|---:|---:|
| text | 1.17x / 1.19x | 1.18x / 1.15x | 1.17x / 1.17x |
| binary | 1.18x / 1.15x | 1.22x / 1.17x | 1.21x / 1.17x |
| json-csv | 1.15x / 1.19x | 1.23x / 1.17x | 1.16x / 1.05x |
| tar | 1.16x / 1.17x | 1.19x / 1.12x | 1.16x / 1.15x |
| compressed | 1.06x / 1.04x | 1.03x / 1.02x | 1.00x / 1.01x |
| **overall geo mean** | **1.15x / 1.15x** | **1.18x / 1.13x** | **1.14x / 1.10x** |

Reading: the 1.6x milestone (T1 1d) is met everywhere on the direct
whole-buffer corpus; the 1.2x meta is at the timing-noise boundary
(overall 1.10-1.18x, run A had three per-class cells at 1.21-1.23x)
and is **not yet declared met** per class/ARM. The incremental corpus
measurement is pending incremental integration; whole-buffer integration
followed in Task A1 below.

Callgrind (`--branch-sim=yes`, 1 iteration minus 0, text L6 / binary L6;
per output byte):

| | Ir/B | Bcm/B |
|---|---:|---:|
| `inflate_fast2` text | 8.73 | 0.066 |
| libdeflate text | 7.08 | 0.062 |
| `inflate_fast2` binary | 13.87 | 0.126 |
| libdeflate binary | 10.74 | 0.116 |

Before this pass the same direct text case was ~23.4 Ir/B and 3.36x.
Validation: `tests/test_inflate_fast2.nim` (ORC+ARC, release and
checks-enabled), full `nimble test`, and a differential fuzz harness
against libdeflate (valid streams at levels 0/1/6/9 and edge sizes,
truncation at every/sampled cut, 4000 byte mutations, 3000 random junk
inputs) in release, debug and checks-enabled builds. Reserved fixed
symbols 286/287 are rejected (matching zlib/reference) where libdeflate
is lenient; truncated streams raise a clean Packit error
(`PackitCodecError` or `PackitLimitError` depending on where zero
padding is hit).

## Task A1 — whole-buffer known-size integration

`inflate_fast2` is wired into the normal whole-buffer path when the
caller knows the exact output size:

- `inflateInto(input, dst, maxOut, expectedSize)` gained the optional
  `expectedSize` argument and dispatches to `inflateFast2Into` when
  `expectedSize > 0` (reference fallback on big-endian/unsupported).
  The unknown-size path remains unchanged (`inflateFastInto`).
- `DeflateCodec.decompress` and `decompressInto` pass
  `opts.expectedSize` through; ZIP entry reads (which set it from the
  central directory) therefore use fast2 under `-d:packitPure`.
- Decode tables and fixed-table construction are local per call (no
  module-global table state), making the path thread-safe/gcsafe.
- Expected-size output overflow is reported as a codec size mismatch
  (`PackitCodecError`); configured `maxDecompressedSize` is checked up
  front (`PackitLimitError`). Historical empty-input success and empty
  output semantics are preserved.
- Incremental `InflateStream`, sink/streaming, and unknown-size
  `inflateConsumed` are deliberately unchanged.

Before/after on the direct benchmark (`bench_inflate_direct.nim`, median 9,
text/binary/json/tar at L6): old `inflate_fast` ratios were
**3.41x / 3.06x / 3.37x / 3.82x** vs libdeflate; integrated known-size
fast2 gives **1.15x / 1.16x / 1.16x / 1.15x**. Real-corpus overall
geometric mean decompression ratio moved from **2.94x / 2.91x / 2.81x**
(L1/L6/L9) to **1.12x / 1.14x / 1.15x**; per-class integrated results are
in `PERFORMANCE.md` (one cell, `tar L9`, was 1.23x in the integrated run,
so the 1.2x target is not declared met per class).

Memory (text L6, one decode per separate process, `VmHWM`, input+output
included): baseline 10,224 KB; integrated packit 11,976 KB; fast2 direct
11,856 KB; old `inflate_fast` 11,976 KB; libdeflate 10,360 KB; zippy
20,484 KB. The packit delta is dominated by the padded compressed-input
copy plus ~45 KB reusable decode tables.

Validation: `tests/test_inflate_fast2.nim` (differential vs reference and
libdeflate, limits/mismatch/truncation/empty/Into), full `nimble test`
(ORC), key ARC suites, release and checks-enabled builds, pure-mode
`-d:packitPure`, and differential fuzz (valid, truncations, 4000 mutations,
3000 junk) through the integrated path in release and debug/checks builds.
CI now runs `test_inflate_fast2` in the main matrix and in pure mode.

Real-corpus benchmark set used for the current snapshot:
`bench_inflate_fast2.nim` (packit fast2 vs libdeflate vs zippy),
`bench_inflate_direct.nim` (integrated known-size path),
`bench_real_corpus.nim` (compression/decompression per class/level),
`bench_real_codec_compare.nim` (real-corpus compression packit/libdeflate/
zippy + CRC32), `bench_zip_compare.nim` + `zip2bench_main.rs` (real-corpus
ZIP end-to-end). The older `bench_compare.nim` synthetic micro-cases and
`RESULTS.md` synthetic tables are kept as history only.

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
sub-blocks. Also reverted 2026-12-17 (isolated Task C1): a level-1
fast block choice that skipped optimal dynamic-Huffman planning and
emitted stored/fixed only. Real-corpus release/ORC median 9
(`bench_real_codec_compare`): L1 time geo 2.14x -> 1.92x but text
absolute was within noise (60.2 -> 59.5 ms), while size regressed
geo 1.040x -> 1.177x (text 1.058x -> 1.245x; binary/json/tar
+0.10-0.19). Dynamic Huffman planning is therefore size-load-bearing
and is not the L1 time bottleneck; the experiment was discarded, not
committed. **Threshold not met on mixed** (levels 1 and 6) — it is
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
- Historical one-run synthetic benches are stress checks only, not
  acceptance references; the real-corpus bench (plan v3) is the
  reference for deflate/CRC work.
