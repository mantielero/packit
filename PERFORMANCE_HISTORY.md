# PERFORMANCE_HISTORY.md

Historical performance log, methodology, detailed experiments and evolution
of `packit`. For the current concise comparison snapshot (packit,
libdeflate, zippy, zip2-rs), see `PERFORMANCE.md`.

Performance baseline for `packit`, updated to the current state
(pure-Nim deflate by default, system libdeflate opt-in with
`-d:packitLibdeflate`, zero-copy mmap reads, per-entry parallelism).

> **Real-data criterion (plan v2).** The synthetic tables below are
> stress/micro cases and are **not** acceptance criteria. The
> acceptance benchmark is `benchmarks/bench_real_corpus.nim` over the
> deterministic corpus built by `benchmarks/make_corpus.nim` (>= 8 MB
> of real sources, a compiled binary, derived JSON/CSV, a tar, and an
> already-compressed file). Numbers below in that section are the
> ones to use for threshold decisions.

> Numbers from earlier sessions were measured on the machine noted in
> each section; the current snapshot (2026-12-18, AMD Ryzen 7 5800H) was
> re-measured with the commands shown and supersedes earlier values for
> the current code. The official versioned artifact is
> `benchmarks/baseline_release_orc.csv` (libdeflate baseline,
> median of 5).

## Environment (current session)

- Date: 2026-12-18
- OS/CPU: Linux x86_64, AMD Ryzen 7 5800H (Zen3), 8 cores / 16 threads,
  16 MiB L3, 13 GiB RAM; kernel `7.3.4-arch1-1`
- Nim: `2.2.14`
- Flags: `-d:release --mm:orc` (+ `--threads:on` where noted)
- Deflate backends: pure Nim (default) · `-d:packitLibdeflate`
  (system libdeflate 1.26; `-d:packitLibdeflateSystem` legacy alias) ·
  zippy 0.10.20 (`-d:packitZippyDeflate`)
- Zstd reference: system libzstd 1.5.7 (`libzstd.so.1`)
- Rust reference: `zip = 2` (zip-rs 2.6.1) via `benchmarks/zip2bench_*.rs`, `cargo --release`

## Real-data compression (Task 0, plan v3) — median of 9

Corpus: `benchmarks/make_corpus.nim` (9.6 MB total: Nim/Markdown/C/H
text, a compiled executable, derived JSON/CSV, a sources tar, and a
gzip-compressed file). Same machine as above, `-d:release --mm:orc`,
Nim 2.2.14, libdeflate 1.26 in the same process (system opt-in backend
when rebuilding with `-d:packitLibdeflate`). Command:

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

Per-file (median of 9, 2026-12-18, this machine):

| File | class | L1 comp/size/dec | L6 comp/size/dec | L9 comp/size/dec |
|---|---|---:|---:|---:|
| already.gz | compressed | 1.21x / 1.000x / 1.04x | 1.13x / 1.000x / 1.02x | 1.08x / 1.000x / 1.03x |
| binary.bin | binary | 1.11x / 1.000x / 1.14x | 1.10x / 1.000x / 1.16x | 1.14x / 1.000x / 1.16x |
| data.csv | json-csv | 1.10x / 1.000x / 1.12x | 1.11x / 1.000x / 1.16x | 1.11x / 1.000x / 1.16x |
| data.json | json-csv | 1.06x / 1.000x / 1.16x | 1.11x / 1.000x / 1.14x | 1.13x / 1.000x / 1.14x |
| sources.tar | tar | 1.09x / 1.000x / 1.13x | 1.12x / 1.000x / 1.17x | 1.13x / 1.000x / 1.14x |
| text.nim.md | text | 1.08x / 1.000x / 1.18x | 1.11x / 1.000x / 1.19x | 1.11x / 1.000x / 1.16x |

Per-class geometric mean (gate, section 7): all classes OK on this
x86_64 run (comp <= 1.21x, size 1.000x byte-identical, dec <= 1.19x).
Overall geo mean (per-file): comp `1.11x / 1.11x / 1.12x`,
size `1.000 / 1.000 / 1.000`, dec `1.13x / 1.14x / 1.13x` (L1/L6/L9).

Reading: the current rewritten encoder matches libdeflate output byte for
byte and stays within 1.06-1.21x of its compression time; decompression
is 1.02-1.19x per class. Earlier snapshots on the previous machine had
deflate comp `2.17x / 1.15x / 0.49x` with size `1.040 / 1.046 / 1.060`
and dec `2.94x / 2.91x / 2.81x`; those are superseded by the rewritten
encoder (Tasks B/C) and `inflate_fast2` (Task A1). Synthetic cases below
remain stress tests only.

## How to reproduce

```bash
# Official baseline (libdeflate backend) -> versioned artifact
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_baseline.nim --runs:5 --csv:benchmarks/baseline_release_orc.csv

# Baseline in default pure mode and with zippy (same corpus)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim --runs:5
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc -d:packitZippyDeflate --path:src --path:"$ZIPPY" benchmarks/bench_baseline.nim --runs:5

# ZIP end-to-end packit vs zip2 (Rust)
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_zip_compare.nim
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_zip_selective.nim
# zip2: copy benchmarks/zip2bench_main.rs (or _selective.rs) into a cargo project and `cargo run --release`

# Parallelism (requires threads; default pure, add -d:packitLibdeflate for libdeflate)
nim c -r -d:release --mm:orc --threads:on --path:src benchmarks/bench_parallel.nim
nim c -r -d:release --mm:orc --threads:on -d:packitLibdeflate --path:src benchmarks/bench_parallel.nim

# Regression vs direct libdeflate (gated in CI, threshold 1.1x/1.2x)
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_regression.nim

# inflate_fast2 direct real-corpus decompression (plan v3.1 Task 1)
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_inflate_fast2.nim
```

## Official baseline (median of 5) — libdeflate (`-d:packitLibdeflate`)

`write` / `read+extract` in ms; `open+list` omitted (sub-ms in every
case). Measured 2026-12-18 on this machine.

| Case | Codec | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| text 1MiB ×1 | store | 0.39 | 0.16 | 1,048,690 |
| text 1MiB ×1 | deflate-6 | 1.84 | 0.14 | 3,793 |
| zeros 1MiB ×1 | deflate-6 | 2.05 | 0.12 | 1,184 |
| random 256KiB ×4 | deflate-6 | 9.32 | 0.15 | 1,049,114 |
| mixed 64KiB ×20 | deflate-6 | 6.66 | 1.48 | 681,542 |
| small 1KiB ×200 | deflate-6 | 2.24 | 0.66 | 37,202 |

Honest note: the `small` case (200 entries × 1 KiB, per-entry deflate
levels through sequential `addEntry`) pays a fixed per-entry cost on
the write path; it is not directly comparable with the single
large-entry cases. The parallel bench covers that profile.

## Same cases, three backends (median of 5, ms)

| deflate-6 case | libdeflate (`-d:packitLibdeflate`) | Pure Nim (default) | zippy |
|---|---:|---:|---:|
| text 1MiB write | 1.84 | 1.77 | 1.29 |
| text 1MiB read | 0.14 | 0.14 | 0.20 |
| zeros 1MiB archive | 1,184 B | 1,184 B | 1,147 B |
| random 256KiB×4 write | 9.32 | 10.73 | 13.72 |
| random 256KiB×4 read | 0.15 | 0.18 | 0.22 |
| mixed 64KiB×20 write | 6.66 | 7.99 | 7.08 |
| mixed 64KiB×20 read | 1.48 | 1.53 | 2.07 |
| mixed 64KiB×20 archive | 681,542 B | 681,542 B | 681,642 B |

Reading: after the rewritten encoder, the pure backend (now the default
build) matches the libdeflate backend in decompression and archive size
(identical output on these cases) and is close in write time; system
libdeflate is opt-in with `-d:packitLibdeflate`. zippy is fastest on the
highly compressible write cases but produces slightly larger archives.

## ZIP end-to-end vs zip-rs/zip2 (synthetic micro-cases, earlier session)

Kept as history; the current real-corpus ZIP comparison is in
`PERFORMANCE.md`.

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

With the libdeflate backend, packit stays within ~1.0–1.2× of zip2 on
deflate writes and ahead on deflate reads for these cases; for
`store` reads it still pays the range-based path against zip2's
direct access (2.06 vs 0.78 ms). One run per case in
`bench_zip_compare`/`zip2bench`: use it as an order-of-magnitude
reference, not as a CI gate. The versioned gate is
`bench_regression` (packit vs direct libdeflate, measured ratios
0.98–1.08, threshold 1.1×).

## Selective ZIP (lazy range reads + mmap)

Earlier session; 1000 entries × 64 KiB deflate:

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
median of 5, 8 cores / 16 threads, 2026-12-18). Notation:
`sequential write → ×8`, `sequential read → ×8`.

| Case | Backend | Write | Read |
|---|---|---:|---:|
| mixed 64KiB×40 | libdeflate | 13.37 → 1.82 ms (7.3×) | 3.06 → 0.65 ms (4.7×) |
| random 256KiB×16 | libdeflate | 37.17 → 5.16 ms (7.2×) | 0.96 → 1.15 ms (0.8×) |
| text 1MiB×8 | libdeflate | 14.87 → 3.92 ms (3.8×) | 1.20 → 1.77 ms (0.7×) |
| mixed 64KiB×40 | pure | 15.48 → 2.31 ms (6.7×) | 3.20 → 0.75 ms (4.3×) |
| random 256KiB×16 | pure | 41.74 → 6.35 ms (6.6×) | 1.02 → 1.22 ms (0.8×) |
| text 1MiB×8 | pure | 15.04 → 4.23 ms (3.6×) | 1.29 → 1.98 ms (0.7×) |

Linear reader scaling (workers=4): 1,000 entries 3.58 ms (file) /
4.70 ms (mem); 4,000 entries 15.49 ms / 17.72 ms.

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
> both sides. Real-corpus result (2026-12-17, previous machine, median 9):
> `text.nim.md` 3.39x, `binary.bin` 2.99x, `data.json` 3.41x,
> `sources.tar` 3.60x vs libdeflate. Task A (≤1.2x on real data) is **not met**.

Median of 5, `-d:release --mm:orc`, previous machine (2026-12-14, synthetic):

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

Two consecutive runs, 2026-12-17, previous machine (Nim 2.2.14), run A / run B:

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
and is **not yet declared met** per class/ARM. Re-measured on this
machine on 2026-12-18: overall 1.13x / 1.15x / 1.12x (L1/L6/L9), per
class 1.03x-1.20x (text L6 at the 1.20x boundary). The incremental
corpus measurement is covered in Task A2 above; whole-buffer integration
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
  central directory) therefore use fast2 in the default pure build.
- Decode tables and fixed-table construction are local per call (no
  module-global table state), making the path thread-safe/gcsafe.
- Expected-size output overflow is reported as a codec size mismatch
  (`PackitCodecError`); configured `maxDecompressedSize` is checked up
  front (`PackitLimitError`). Historical empty-input success and empty
  output semantics are preserved.
- Incremental `InflateStream`, sink/streaming, and unknown-size
  `inflateConsumed` are deliberately unchanged.

Before/after on the direct benchmark (`bench_inflate_direct.nim`, median 9,
text/binary/json/tar at L6, 2026-12-18): old `inflate_fast` ratios on the
previous session were **3.41x / 3.06x / 3.37x / 3.82x** vs libdeflate;
fast2 now measures **1.15x / 1.16x / 1.28x / 1.12x** (data.json is a
~0.17 ms decode and noisy). Real-corpus overall geometric mean
decompression ratio moved from **2.94x / 2.91x / 2.81x** (L1/L6/L9) to
**1.13x / 1.14x / 1.13x**; per-class integrated results are in
`PERFORMANCE.md`. The largest integrated class cell is text L6 1.19x and
the direct-fast2 run reaches 1.20x on text L6, so the 1.2x target is at
the boundary and is not declared met per class/ARM.

Memory (text L6, one decode per separate process, `VmHWM`, input+output
included, 2026-12-18): baseline 10,516 KB; integrated packit 12,100 KB;
fast2 direct 12,096 KB; old `inflate_fast` 12,176 KB; libdeflate
10,528 KB; zippy 26,960 KB. The packit delta is dominated by the padded
compressed-input copy plus ~45 KB reusable decode tables.

Validation: `tests/test_inflate_fast2.nim` (differential vs reference and
libdeflate, limits/mismatch/truncation/empty/Into), full `nimble test`
(ORC), key ARC suites, release and checks-enabled builds, the default
pure build, and differential fuzz (valid, truncations, 4000 mutations,
3000 junk) through the integrated path in release and debug/checks builds.
CI runs `test_inflate_fast2` in the main matrix (default pure) and with the
libdeflate backend.

Real-corpus benchmark set used for the current snapshot:
`bench_inflate_fast2.nim` (packit fast2 vs libdeflate vs zippy),
`bench_inflate_direct.nim` (integrated known-size path),
`bench_real_corpus.nim` (compression/decompression per class/level),
`bench_real_codec_compare.nim` (real-corpus compression packit/libdeflate/
zippy + CRC32), `bench_zip_compare.nim` + `zip2bench_main.rs` (real-corpus
ZIP end-to-end). The older `bench_compare.nim` synthetic micro-cases and
`RESULTS.md` synthetic tables are kept as history only.

## Task A2 — incremental `inflate_state` core

`src/packit/codecs/inflate_state.nim` is a persistent resumable exact
core reusing the fast2 tables and match copy: exact chunk-aware 64-bit
reader, persistent `pos`/`buf`/`cnt`, one contiguous 32 KiB
history/pending window, symbol-boundary snapshot/resume (no whole-block
re-decode and no per-block full input copy), stored/fixed/dynamic
handling, unknown-size growable output. It drives `InflateStream`,
`inflateToSinkConsumed` and unknown-size `inflateInto`.

`bench_inflate_stream_corpus.nim`, 64 KiB chunks, median 9, release/ORC,
2026-12-18 (ratio over direct libdeflate known-size preallocated decode):
`text.nim.md` 2.41x, `already.gz` 1.86x, `binary.bin` 1.93x,
`data.csv` 2.11x, `data.json` 2.37x, `sources.tar` 2.18x, **geo mean
2.13x**. Earlier snapshots: 6.60x with the old block core and 4.79x
after the persistent core; the `fastSymbols` path (whole-symbol decode
while ≥8 real input bytes remain, with symbol-boundary snapshot fallback)
brought this down further. Known-size fast2 is unchanged (~1.13-1.15x).
ARM and final per-class/meta thresholds pending.

## Task B — Own compressor output size (`deflate_dyn`)

The one-shot path `src/packit/codecs/deflate_dyn.nim` was rewritten on
top of `deflate_huff`, `deflate_mf` and `deflate_enc`: level table
(fastest / greedy / lazy / lazy2), 32 KiB window, hash chains (L2-9) and
row-based hash with 8-bit tags + SSE2 compare for larger windows, exact
per-block stored/fixed/dynamic choice, length-limited Huffman (15 bits),
64-bit bit buffer and pointer-bump sequence store. The default pure
codec uses it at levels 1..9. Output is **byte-identical to
libdeflate** over all 54 real-corpus file/level cells: size ratio 1.000x
at L1/L6/L9 (geo mean 1.000 / 1.000 / 1.000). Task B threshold
(≤1.02x) is met on this x86_64 corpus; ARM repetition pending.

The earlier package-merge one-shot backend met ≤1.005x on synthetic
cases but was 1.040-1.060x on the real corpus and had no lazy/level
scaling; its detailed experiment log was superseded by this rewrite.

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
nim c -r -d:release --mm:orc --path:src tests/test_deflate_dyn.nim
```

### Compression speed (Task C — thresholds met on x86_64 real corpus)

Median of 9, `-d:release --mm:orc`, real corpus, this machine
(2026-12-18, `bench_real_codec_compare`). Plan threshold: ≤1.3x
libdeflate at levels 1/6/9 **while meeting the size criterion**. Overall
time geo mean **1.10x / 1.12x / 1.13x** (L1/L6/L9) with size **1.000x**;
per-class time cells 1.06x-1.21x (max is `already.gz` L1). Every
class/level passes the joint gate on this machine. Per-file/class and
zippy comparison tables are in `PERFORMANCE.md`; ARM repetition pending.

Earlier snapshots on the previous machine had comp
`2.17x / 1.15x / 0.49x`, size `1.040 / 1.046 / 1.060`, and mixed data
5-7x at levels 1/6; the rewritten encoder superseded that tokenizer /
package-merge design. Rejected experiments from that era (level-1 fast
block choice without dynamic Huffman, 16 KiB window, hash dedup, shorter
chains, 4-way bucket, narrow 1-step lazy) are kept in commit history.


## Task D — Own hardware CRC32 (`crc32_fast`)

`src/packit/codecs/crc32_fast.nim`: CRC folding with PCLMULQDQ + SSE4.1,
VPCLMULQDQ + AVX2 (256-bit, libdeflate `VL==32`) and VPCLMULQDQ +
AVX-512VL (512-bit, `VL==64`) kernels, port of libdeflate's paths (MIT,
attribution in the module), runtime detection (`__builtin_cpu_supports`)
and slicing-by-8 as fallback. 16-byte..32 KiB prologue paths and an
alignment prologue for >64 KiB inputs.
`crc32`/`crc32Update` use it for ≥16 bytes; they no longer depend on
libdeflate for CRC (it works in the default pure build too).

Real corpus (2026-12-18): concatenated 9,596,056 B, `-d:release --mm:orc`,
median 9 (`bench_real_codec_compare`): own VPCLMULQDQ folding CRC
(512-bit AVX-512VL or 256-bit AVX2) 0.346 ms vs libdeflate 0.300 ms
(**1.15x**). 16 MiB, median of 7
(`bench_codec_baseline`): 0.692 ms vs 0.650 ms (**1.07x**). Plan threshold
≤1.2x is met on these runs; ARM repetition pending. Earlier snapshots:
slicing-by-8 10.47 ms / 12.2x, SSE4.1 folding 1.17 ms / 1.49x on 16 MiB
(the ≤1.2x threshold was not met until the AVX2 kernel). An earlier
alignment attempt for the SSE path was reverted: it broke correctness and
did not improve the time.

Validation: `tests/test_crc32_fast.nim` (both hardware kernels vs
slicing-by-8 for lengths 16..600 at 7 alignments, loop-boundary lengths,
40 misaligned >64 KiB inputs, seeded states and chunked feeding) in
release/checks, ARC/ORC and the default pure build.

## Regression vs direct libdeflate

`benchmarks/bench_regression.nim` (built with `-d:packitLibdeflate`, same
process, same corpus, 2026-12-18):
packit/direct ratios **0.98–1.03** for compression/decompression and
**0.96** for CRC32 on 16 MiB, with identical sizes (all checks OK). CI
thresholds: 1.1× time, 1.2× CRC. Earlier note: default CRC32 ~23 GB/s
measured on 64 MiB; pure slicing-by-8 ~1.7 GB/s.

## Streaming (bounded memory)

- Write: incremental `DeflateCompressor` (32 KiB circular window) for
  the pure backend in `startEntry/writeEntry/finishEntry`; with the
  libdeflate backend, streamed input is buffered per entry in
  `finishEntry` (libdeflate has no incremental API).
- Read: `readEntryTo`/`extractAll` emit in chunks;
  `gzipCompressToStream`/`zlibCompressToStream` compress in chunks.
  Gzip/zlib decompression from a `Stream` reads in chunks but the
  decoder consumes the whole member (no bit cursor yet; see
  STATUS.md).

## Zstd - own codec evolution (decode and encode)

Decode (`bench_zstd_dec`, own / libzstd 1.5.7): first correct version 7.5-11x;
`checks: off` 1.99x; reader rewrite, baked sequence tables, interleaved Huffman
and wild copies: geo mean 1.12-1.16x at L1/3/5/9 on the earlier Windows run
(single cells up to 1.26x). Re-measured 2026-12-18 on this Linux machine
against the system libzstd 1.5.7 build: geo mean 1.46x / 1.49x / 1.49x /
1.47x at L1/3/5/9 (1.48x overall), single cells 1.02x-1.68x — the Linux
libzstd build is faster on the reference side (e.g. already.gz L1 ~0.21 ms
vs ~0.85 ms on the earlier build), so the 1.2x threshold is **not met**
on this reference; values are reported as measured.

Encode (`bench_zstd_enc`, own / libzstd, checksum off on our side):

| Step | Geo mean time | Notes |
|---|---|---|
| first working fast matchfinder (L1-L3) | 1.5-2.8x | per-sequence heap traffic |
| struct-of-records store, locals mirrored in the matchfinders | 1.51x | |
| `__builtin_clz/ctz` instead of `countLeadingZeroBits` | 1.23x | Nim's version was slow on this toolchain |
| checksum off (libzstd default) | 1.08x | L1-L4 only |
| lazy / lazy2 on hash chains (L5-L9) | 1.45x | text.nim.md L6/L9 2.2x, already.gz 2.4-2.9x |
| row-based hash table with 8-bit tags + SSE2 tag compare (windows > 16 KiB) | 1.30x | |
| batched row insertion with prefetch, prefetch of upcoming rows while skipping | 1.105x | earlier Windows run, all levels 1-9, 54 cells |
| current Linux system libzstd 1.5.7 re-measurement (2026-12-18) | **1.201x**, size 1.0058x | per-level geo L1/L2 1.49x; above-threshold cells in `PERFORMANCE.md` |

Rejected experiment: advancing 2 bytes per miss in `fastBlock` (like libzstd's
step) made L1 sizes 1.07-1.12x of libzstd; a gentler step growth
(`shr 6/7`) did not change speed. Dense short matches (`data.csv`) are
dominated by per-sequence work, not by the search.

Small inputs: allocating scratch buffers per block with the real block size cut
a 100-byte compress from 25.8 us to 5.3 us (libzstd 3.0 us).
## Method notes

- Median of N runs (5 unless stated); single machine: do not compare
  absolute numbers across different machines.
- Historical one-run synthetic benches are stress checks only, not
  acceptance references; the real-corpus bench (plan v3) is the
  reference for deflate/CRC work.
