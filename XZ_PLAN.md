# Pure-Nim XZ format support: plan and status

Goal: complete pure-Nim support for the XZ stream format (`.xz`) in Packit —
stream framing, checks, filters, own LZMA/LZMA2 codec, streaming, limits and
interoperability — without a mandatory C library. XZ is a top-level stream
format, not a ZIP codec; LZMA/LZMA2 modules remain reusable independently.

## Scope

- XZ wire format: stream header/footer, block headers, index, canonical
  variable-length integers, reserved bits/padding/CRC validation.
- Checks: None, CRC32 (existing), CRC64 and SHA-256 (own portable
  implementations with runtime x86_64 CLMUL/SHA-NI acceleration and scalar
  fallback).
- Codec: LZMA decoder/encoder core and LZMA2 chunk framing. LZMA2 state and
  dictionary reset rules are preserved across chunks; compressed chunks are
  capped at 64 KiB compressed / 2 MiB uncompressed; fallback to uncompressed
  chunks when compression does not fit.
- Filters: Delta (distances 1..256) and BCJ x86, PowerPC, IA64, ARM,
  ARMThumb, SPARC, ARM64, RISC-V, including start-offset properties and
  buffered instruction tails across chunks.
- Decoder: multi-block and concatenated streams, 4-byte stream padding,
  configurable output/memory/ratio limits, optional checksum verification,
  optional concatenation toggle, structured `PackitError` subclasses, no
  assertions on untrusted input.
- Encoder: levels 0-9, configurable block size, dictionary size, check and
  filter chain, multi-block output, bounded-memory `Stream` writer.
- Public API: `xzCompress`, `xzCompressToStream`, `xzDecompress`,
  `xzDecompressToSink`, `xzDecompressToStream` (bytes and `Stream` overloads)
  and `xzStreamInfo` block/index metadata from `packit`.
- Standalone LZMA_Alone (`.lzma`): 13-byte header (properties, dictionary,
  known/unknown size), end-marker streams for unknown size, bounded-chunk
  streaming writer and stream/sink decoder; `lzmaCompress`, `lzmaCompressToStream`,
  `lzmaDecompress`, `lzmaDecompressToSink`, `lzmaDecompressToStream`,
  configurable lc/lp/pb/dictionary and output/memory/ratio limits.
- `.tar.xz` streaming writer (`newTarXzFileWriter`) feeding tar headers and
  payloads incrementally into `XzStreamWriter`, plus `openTarXzBytes` /
  `openTarXzFile` readers.

## Realisation (2026-12-22)

| Area | Modules | Status |
|---|---|---|
| Checksums | `crc64*.nim`, `sha256*.nim` | Done (+ X4 hardware acceleration) |
| Wire format | `xz_varint.nim`, `xz_common.nim`, `xz_format.nim`, `xz_index.nim` | Done (+ X5 metadata API) |
| LZMA core | `lzma_common.nim`, `lzma_range.nim`, `lzma_dict.nim`, `lzma_dec.nim` | Done |
| LZMA2 | `lzma2_dec.nim`, `lzma2_enc.nim`, `lzma_mf.nim`, `lzma_enc.nim` | Done |
| Filters | `lzma_delta.nim`, `lzma_bcj.nim`, `xz_filters.nim` | Done |
| Stream decoder/encoder | `xz_input.nim`, `xz_dec.nim`, `xz_enc.nim` | Done |
| Public API | `containers/xz.nim`, `containers/lzma.nim`, exported from `packit.nim` | Done |
| Standalone `.lzma` | `lzma_alone.nim`, `containers/lzma.nim` | Done |
| `.tar.xz` helpers | `containers/tar.nim` (`newTarXzFileWriter`, `openTarXz*`) | Done (streaming writer, X5) |
| Tests | `tests/test_xz_{checks,checks_hw,format,filters,decoder,encoder,parallel,index,robustness}.nim`, `tests/test_lzma.nim`, `tests/test_tar.nim` | Done |
| Fixtures | `tests/data/xz/`, `tests/data/lzma/` (xz CLI generated) | Done |
| Benchmark | `benchmarks/bench_xz.nim` | Baseline done |
| Optimization/parallelism | `lzma_dec_core.nim`, `lzma_mf.nim`, `lzma_enc_opt.nim`, `xz_parallel*.nim`, `crc64_fast.nim`, `sha256_fast.nim` | X0-X4 done on x86_64; X5 integrations and X6 robustness/fixtures done; X7 ARM pending |

## Tests and safety evidence

- `test_xz_checks.nim`: CRC64/SHA-256 standard vectors and incremental
  updates, canonical varints, check byte order/state, LZMA/LZMA2 properties.
- `test_xz_checks_hw.nim`: hardware CRC64/SHA-256 vs independent portable
  byte-at-a-time/word-at-a-time references across lengths 1..300000,
  alignments, seeded states, incremental chunk boundaries (1-byte, growing,
  every two-way split) and standard NIST vectors; skips cleanly when a path is
  unavailable.
- `test_xz_format.nim`: headers/footer/block/index builders and parsers,
  CRC/reserved/padding/filter-property validation, unsupported IDs.
- `test_xz_filters.nim`: all Delta/BCJ filters and chains roundtrip across
  chunk boundaries including short-input tails.
- `test_xz_decoder.nim`: xz-generated fixtures for every check, multi-block,
  all filters/start offsets/chains and raw LZMA2; concatenation/padding;
  limits; checksum/header/footer/index corruption; unsupported check ID;
  malformed raw LZMA2; truncation at every byte; mutation/random fuzz that
  only allows `PackitError`.
- `test_xz_encoder.nim`: levels and payload shapes, checks, write-chunk
  independence, exact block splitting, stream/sink overloads, custom filter
  chains, multi-chunk state/dictionary preservation, option validation,
  lifecycle errors, and optional `xz` CLI interoperability (skipped when
  `xz` is unavailable).
- `test_lzma.nim`: LZMA_Alone header encode/parse, known/unknown sizes,
  end markers, cross-chunk state with wrapping dictionary, writer chunking
  independence, memory/`Stream`/sink overloads, limits/options, truncation/
  trailing-data/mutation fuzz, xz-generated fixtures and bidirectional `xz`
  CLI interop.
- `test_xz_index.nim`: `xzStreamInfo` metadata across checks, multi-block
  streams, custom filters, concatenated streams and 4-byte padding; rejects
  empty/padding-only input, every truncation, footer/index/block CRC
  corruption, non-zero padding and header-vs-index size mismatches with
  structured errors; exercises ZIP method 14/95 explicit unsupported errors.
- `test_xz_robustness.nim`: bidirectional `xz` CLI differential checks of
  encoder output (levels 0/1/6/9, all checks, multi-block, Delta+RISC-V+LZMA2,
  concatenated streams/padding) and CLI-generated streams (checks, block
  sizes, Delta/BCJ/RISC-V start offsets, multi-block) decoded through
  memory/`Stream`/sink APIs; deterministic mutation/truncation/insert/delete
  differential fuzz against `xz -dc` (outcome and bytes must match, valid
  base/padding/concatenation cases included); RISC-V 5.6+ fixture metadata;
  unsupported Check ID 2 and unknown filter ID fixtures raise structured
  `PackitUnsupportedError`; forged 1 TiB index uncompressed size rejected
  without preallocation; exact/overflow output, ratio and dictionary-memory
  limit regressions across memory/`Stream`/sink decode paths.
- `test_tar.nim` (tar.xz section): writer/readback, XZ options/checks,
  incremental streaming to disk (header written at open, data emitted before
  `close`, decompressed tar equals the in-memory writer layout, invalid
  options clean up the partial file), extract-options overloads and optional
  `xz` CLI verification when available.
- `benchmarks/bench_xz.nim`: deterministic in-memory mixed data, release/ORC,
  median wall time and CSV columns for levels 0/1/3/6/9. It is a pure baseline;
  `bench_xz_compare.nim` holds the real-corpus liblzma comparison,
  `bench_xz_parallel.nim` the sequential-vs-parallel block benchmark and
  `bench_xz_checks.nim` (+ `bench_xz_checks_ref.py`) the real-corpus
  CRC64/SHA-256 comparison against `lzma_crc64`/`hashlib`.
- `test_xz_parallel.nim`: sequential/parallel byte identity across levels,
  checks, block sizes (tiny/exact/oversized/overflowing), filters and streams,
  streaming overloads, concatenation/padding, checksum/index corruption,
  limits/options, truncation at every byte and deterministic mutation fuzz
  compared against sequential outcomes. It runs both with and without
  `--threads:on` (CI covers both; `workers > 1` falls back to sequential
  without threads).

### Baseline (2026-12-22, x86_64 AMD Ryzen 7 5800H, release/ORC)

`benchmarks/bench_xz.nim --size:4194304 --runs:5`:

| Level | Compressed | Ratio | Compress ms | Decompress ms | Compress MB/s | Decompress MB/s |
|---|---:|---:|---:|---:|---:|---:|
| 0 | 4,194,560 | 1.0001 | 15.63 | 8.70 | 256.00 | 459.58 |
| 1 | 708,236 | 0.1689 | 125.92 | 67.38 | 31.77 | 59.36 |
| 3 | 701,364 | 0.1672 | 166.26 | 67.73 | 24.06 | 59.06 |
| 6 | 694,456 | 0.1656 | 237.87 | 67.98 | 16.82 | 58.84 |
| 9 | 694,844 | 0.1657 | 349.25 | 68.00 | 11.45 | 58.83 |

These are pure-Nim baseline figures only (default CRC64 check, single
thread); they are not a comparison against liblzma.

## Known limitations / follow-ups

- Block parallelism is opt-in via `XzOptions.workers` / `XzDecodeOptions.workers`
  (default 0 = sequential) and requires `--threads:on`; values > 1 are clamped
  to the block count and online CPUs, and without threads the same API falls
  back sequentially with identical bytes. Parallel memory decoding is limited
  to the memory-buffer APIs (`xzDecompress`, `xzDecompressToSink` on bytes);
  the `Stream` decoder stays sequential. Parallel streaming compression works
  in bounded waves of `workers * blockSize` bytes. Parallelism in this plan is
  tracked in X3 below.
- Standalone `.lzma` is a single LZMA1 stream container (no concatenation or
  multi-stream padding). `.tar.xz` writes incrementally through
  `XzStreamWriter` (bounded memory; `workers > 1` uses the sequential
  streaming path and emits the same bytes). `.tar.gz` still assembles the
  tar in memory on `close`.
- Performance is tracked against liblzma by `benchmarks/bench_xz_compare.nim`
  (X0 baseline, X1 fast decoder, X2 encoder ratio) and by
  `benchmarks/bench_xz_parallel.nim` (X3 block parallelism) and
  `benchmarks/bench_xz_checks.nim` (X4 checksum acceleration); X5
  integrations are complete and documented in `PERFORMANCE.md`; X6
  robustness/fixtures are complete; ARM validation (X7) remains open because
  no ARM host is available in this environment. Run the relevant benchmark
  before/after any performance change.
- `.xz` and `.lzma` are exposed as top-level stream APIs, not as ZIP
  compression methods. ZIP methods 14 (LZMA) and 95 (XZ) are not implemented;
  reading such an entry raises `PackitUnsupportedError` with an explicit
  message (use `.lzma`/`.xz` streams instead), while writing exposes only
  store/deflate/zstd.

## Performance work plan status (X0-X7)

The implementation/format/audit/streaming work above is complete. The
following tracks the self-contained XZ performance plan starting after
commit `cbaee71`.

| Step | State | Evidence |
|---|---|---|
| X0 measurements | Done | `benchmarks/bench_xz_compare.nim` + `benchmarks/bench_xz_liblzma.py` (same CSV schema, real corpus, levels 1/6/9, isolated processes for `VmHWM` minus data-only baseline, per-file + geometric-mean ratios, joint time/size gate). |
| X1 fast decoder | Done on x86_64 (ARM pending) | `lzma_dec_core.nim` shared chunk core with memory/ring writers, local range-coder state, branchless bit decode, overlap-safe match copies and direct-to-output dictionary; footer/index output-size preallocation; pointer/slicing-by-8 `crc64Feed`. 2026-12-29 release/ORC real corpus: decompress time geo mean **1.43x/1.34x/1.18x** (L1/L6/L9) vs X0 3.35x/3.70x/3.30x; dec mem delta **0.25x/0.24x/0.32x** of liblzma; L6 `text.nim.md` 216 KB vs liblzma 12,544 KB. Stretch 1.25x not met at L1/L6; compression-size gate remains X2. Key suites green ORC release + ARC debug; differential fuzz vs `xz` CLI (62 valid streams with all checks/filters, concatenation/padding, 500 mutations/truncations). |
| X2 encoder ratio | Done on x86_64 (ARM pending) | BT4 binary-tree + hash2/hash3 Pareto match finder (`lzma_mf.nim`), forward-DP optimal parser with epoch stamps/rate-limited prices (`lzma_enc_opt.nim`), shared model/symbol emitters (`lzma_enc_base.nim`), price tables (`lzma_price.nim`), and a lazy fast parser for level 1. 2026-12-30 release/ORC official gate: comp time geo mean **1.37x/1.43x/1.09x**, comp size geo mean **1.019x/1.017x/1.017x** (L1/L6/L9), all joint time/size gates OK. Key suites green ORC release + ARC debug; full `nimble test` ORC green. |
| X2 L1 follow-up | Done on x86_64 (ARM pending) | Output-preserving fast-mode refactor: `hcFindBest` returns only the best match/distance instead of filling `distForLen`, `hcInsertRange`/`ensureInserted` insert ranges in bulk, `matchLensForReps` avoids temporary tables, `finishChunk` copies the ring tail in at most two bulk copies, `appendBytes` replaces byte loops in LZMA2/XZ/LZMA output, and range-coder bit/direct/shift operations are inlined under documented `{.push checks: off.}` sections. 2027-01-01 release/ORC official gate: L1 comp time geo mean **1.11x** (repeat runs 1.05-1.06x under lighter load; per-file 1.02-1.23x), comp size **1.020x** (max 1.049x), dec time **1.25x**; full L1/L6/L9 gate OK (L6 1.40x/1.017x/1.32x, L9 1.04x/1.017x/1.19x). Compressed bytes are byte-identical to the X2 baseline on all 5 corpus files. Callgrind `--mode:comp --level:1 --runs:1`: binary 811.2M -> 665.7M instructions (-18.0%), text 6.879B -> 5.303B (-22.9%). Full ORC `nimble test`, ARC XZ/LZMA key suites, and threaded XZ parallel tests green. |
| X3 block parallelism | Done on x86_64 (ARM pending) | Opt-in `XzOptions.workers` / `XzDecodeOptions.workers` (`xz_parallel*.nim`): whole-buffer and bounded-wave streaming block encoding, non-destructive footer/index scan plus concurrent per-block memory decoding into disjoint preallocated output slices, sequential fallback for unsupported structure/limits/no threads, structured worker error propagation. 2026-12-30 release/ORC `--threads:on`, 32 MiB payload, 8 MiB blocks, 4 workers pinned to 4 physical cores, median 7 runs: L1/L6/L9 encode **2.98x/3.32x/3.08x**, decode **3.69x/3.70x/3.62x**; compressed bytes byte-identical to sequential. L1 encode is marginally below 3x because the host scales clocks down when 4 cores run concurrently (single 8 MiB block 387 ms alone vs ~500 ms on 4 busy cores); repeated runs ranged 2.93-3.36x. `tests/test_xz_parallel.nim` green ORC + ARC, threads on/off; full `nimble test` ORC green. |
| X4 CRC64/SHA-256 acceleration | Done on x86_64 (ARM pending) | Runtime-detected CLMUL CRC64 (`crc64_fast.nim`, PCLMULQDQ + SSSE3/SSE4.1 folding) and SHA-NI SHA-256 (`sha256_fast.nim`, `sha256rnds2`/`sha256msg1`/`sha256msg2`) with portable fallbacks. 2026-12-30 release/ORC real corpus, median 9 runs: CRC64 **0.965x** liblzma `lzma_crc64` (scalar baseline 6.945x, gate <=1.3x met), SHA-256 **0.998x** Python `hashlib` (scalar baseline 8.493x); every digest matched. `perf stat` 8 MiB text: CRC64 35.0M -> 3.96M instructions, SHA-256 752.9M -> 20.9M instructions. `tests/test_xz_checks_hw.nim` differential oracle tests green ORC/ARC/debug/release + clang; full `nimble test` ORC green. |
| X5 integrations | Done | Bounded-memory streaming `.tar.xz` writer (`newTarXzFileWriter` feeds tar headers/padded payloads into `XzStreamWriter` and finishes on `close`): 2026-12-31 release/ORC 32 MiB entry, fresh-process `VmHWM` 24,248 KB vs 186,804 KB for the old buffered path, byte-identical output. Public `xzStreamInfo` (`xz_index.nim`) parses/validates stream headers, block headers, index, footer, concatenation and 4-byte padding without decoding, exposing `XzBlockInfo` offsets/sizes/filters/checks; `test_xz_index.nim` checks valid streams, every truncation, CRC/padding/index mismatches and malformed records with structured errors. ZIP methods 14/95 are explicitly rejected on read (`PackitUnsupportedError` naming the method) and remain top-level-stream-only; `tests/test_tar.nim`/`test_xz_index.nim` cover streaming, cleanup on invalid options and ZIP decision; full ORC suite, ARC key suites and threads on/off green. |
| X6 robustness | Done | Added `tests/test_xz_robustness.nim`: bidirectional differential validation against `xz` CLI 5.8.5 for encoder output and CLI-generated streams (levels/checks/multi-block/Delta+BCJ+RISC-V start offsets/concatenation), deterministic mutation/truncation/insert/delete differential fuzz over three base streams (including valid base/padding/concatenation cases; accepted/rejected outcomes and bytes must match `xz -dc`), RISC-V 5.6+ fixtures (`filters_riscv_sha256_start.xz` 3-block SHA-256 start=12 and `filters_riscv_delta_start.xz` CRC32 start=4 + Delta dist=8) covered in `test_xz_decoder`/metadata checks, and synthesized unsupported Check ID 2 / unknown filter ID `0x0C` fixtures raising structured `PackitUnsupportedError` while `xz -t` fails. A `xzSupportsRiscv` probe (`xz --riscv=start=4`) lets the CLI differential cases skip only RISC-V commands on older XZ Utils such as 5.4.5, while packit-only fixture/fuzz coverage still runs. Added limit regressions: forged 1 TiB index uncompressed size rejected without preallocation, exact/overflow `maxDecompressedSize`, `maxCompressionRatio` and dictionary `maxMemoryUsage` checked across memory/`Stream`/sink decode paths. Added fixture provenance/regeneration docs in `tests/data/xz/README.md`; full ORC, ARC and threads validation green. |
| X7 ARM | Pending | x86_64 only so far; no ARM host/emulator available in this environment, so ARM benchmark/test repetition cannot be claimed. |

### X0 measured baseline (2026-12-29)

Environment: Linux x86_64 AMD Ryzen 7 5800H (16 logical CPUs), Nim 2.2.14,
`-d:release --mm:orc`, Python 3.14 with liblzma 5.8.5 (`CHECK_CRC64`,
preset levels 1/6/9), corpus files `binary.bin`, `data.csv`, `data.json`,
`sources.tar`, `text.nim.md`. Warm-up followed by median of 3 compression
runs and 5 decompression runs in fresh processes; every output was
round-tripped and compared byte-for-byte before use.

Ratios are packit / liblzma (lower is better), geometric mean over the 5
files:

| Level | Compress time | Compress size | Decompress time | Compress mem delta | Decompress mem delta |
|---|---:|---:|---:|---:|---:|
| 1 | 0.95x | 1.085x | 3.35x | 1.73x | 3.77x |
| 6 | 0.38x | 1.148x | 3.70x | 1.73x | 3.47x |
| 9 | 0.40x | 1.141x | 3.30x | 2.28x | 4.72x |

Compression-size ratios reproduce section 2 within <0.2% and compression
time is in the same range (L1 0.95x vs 1.09x, L9 0.40x vs 0.47x; L6 0.38x
vs 0.31x, ~23% higher on this host). Decompression ratios are 3.30-3.70x
here rather than the 2.36-2.67x quoted in section 2 even though the size
ratios match; this host/compiler/liblzma combination is slower relative to
liblzma on the current byte-wise decoder. Values are reported as measured;
the X1 target remains <=1.5x (stretch <=1.25x).

Peak-memory baseline: for compression the baseline process only loads the
uncompressed file; for decompression it loads the original + compressed
bytes and preallocates the decoded output, with no codec state. Peak RSS
is read from `/proc/self/status` `VmHWM` inside each fresh child process
(never `wait4`). At L6 `text.nim.md` the decoder delta is 36,760 KB with an
8 MiB dictionary (above dictionary + 4 MiB), confirming the X1 memory work.

Reproduce:

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_compare.nim
# optional: --gate --csv:xz_compare.csv --packit-csv:packit.csv --lib-csv:lib.csv
```

### X1 measured decoder (2026-12-29)

Same corpus, host, release/ORC and isolated-process median methodology as X0
(3 compression / 5 decompression runs, byte-for-byte roundtrip checks).
Compression output/time are unchanged from X0 (X2 owns size); the decoder
and default CRC64 check improved as follows:

| Level | Decompress time (X0 -> X1) | Decompress mem delta (X1) | Size gate (X2 pending) |
|---|---:|---:|---:|
| 1 | 3.35x -> **1.43x** | 0.25x | 1.085x (limit 1.05x) |
| 6 | 3.70x -> **1.34x** | 0.24x | 1.148x (limit 1.02x) |
| 9 | 3.30x -> **1.18x** | 0.32x | 1.141x (limit 1.02x) |

Per-file decompression ratios were 1.29-1.52x at L1, 0.80-1.70x at L6 and
0.74-1.54x at L9 under host timing noise; the geometric mean passes the
<=1.5x X1 time target at all levels, while the <=1.25x stretch is not met at
L1/L6. Memory: the L6 `text.nim.md` decoder delta is 216 KB (liblzma 12,544
KB, dictionary 8 MiB), satisfying the dictionary + 4 MiB target; all five
corpus files are 0.02-1.13x of liblzma's decoder delta.

Implementation notes:

- `codecs/lzma_dec_core.nim` is the shared hot chunk core for memory and ring
  writers: range-coder state and repeat distances stay in locals, probability
  tables are accessed through structurally bounded raw pointers (safety proof
  documented next to `{.push checks: off.}`), bit decoding is branchless,
  matches copy in bulk/overlap-safe form and validate length/distance before
  touching output. `lzma_dec.nim` keeps the streaming/end-marker decoder.
- `lzma2_dec.nim` decodes memory-mode blocks directly into the contiguous
  output buffer, which doubles as the dictionary history (bounded by the
  validated dictionary size and dictionary resets). `xz_dec.nim` estimates
  the output size from a non-validating footer/index scan bounded by 64 MiB,
  a 1024x input cap and the configured output/ratio limits; malformed tails
  fall back to growable storage and decoding still validates the whole stream.
- `crc64.nim` uses an unchecked in-bounds 8-byte pointer load and masked
  table indices for the slicing-by-8 loop (explicitly bounded; endian-safe).
- Correctness: key XZ/LZMA suites pass ORC release and ARC debug; the fast
  decoder was differentially checked against the `xz` CLI on 62 generated
  streams (all checks, presets, Delta/BCJ filters, concatenation/padding) and
  500 truncation/mutation/trailing-byte cases.

### X2 measured encoder (2026-12-30)

Same corpus, host, release/ORC isolated-process methodology as X0/X1
(``benchmarks/bench_xz_compare.nim --gate``, 3 compression / 5 decompression
runs, byte-for-byte roundtrip checks before recording VmHWM):

| Level | Compress time (X0 -> X2) | Compress size (X0 -> X2) | Gate (time <=1.5x, size alias) |
|---|---:|---:|---|
| 1 | 0.95x -> **1.37x** | 1.085x -> **1.019x** | OK (<=1.5x, <=1.05x) |
| 6 | 0.38x -> **1.43x** | 1.148x -> **1.017x** | OK (<=1.5x, <=1.02x) |
| 9 | 0.40x -> **1.09x** | 1.141x -> **1.017x** | OK (<=1.5x, <=1.02x) |

Per-file compression time at L6 was 1.40-1.45x and L9 0.85-1.56x under host
timing noise; the geometric means pass with margin on this host. The L1
fast/lazy parser trades a small size margin for speed (sizes 0.984-1.049x).
Decoder numbers are unchanged from X1 (recorded in the same run: dec time
geo mean 1.31x/1.40x/1.27x, dec memory delta 0.30x/0.20x/0.30x). The L6
compression memory delta is 3.64x liblzma because the BT4 tree uses two
4-byte links per dictionary slot plus hash tables; decoder memory remains
below dictionary + 4 MiB. ARM repetition is pending.

Implementation notes:

- `codecs/lzma_mf.nim`: BT4-style binary tree with distance-valued child
  links (links expire with the bounded dictionary window), exact 16-bit
  `hash2` and hashed `hash3` latest-position tables for short matches, and
  the Pareto frontier (`distForLen[len]` = minimum 1-based distance) consumed
  by the parser. The level <=1 path uses a hash-chain insertion/search mode.
- `codecs/lzma_enc_opt.nim`: forward dynamic programming over 4096-position
  blocks with generation-stamped entries (no per-block clearing), price
  tables refreshed at most every 8192 input bytes, literal/short-rep/rep/new
  match relaxations, and a greedy long-match shortcut at ``niceLen`` (64).
  Level 1 uses a one-byte lazy fast parser with rep/new-match selection,
  short rep0 and literals.
- `codecs/lzma_enc_base.nim` holds the shared model, state transitions and
  range-coded symbol emitters; `codecs/lzma_price.nim` holds price tables and
  unchecked price helpers. Unchecked blocks carry explicit safety proofs for
  bounded indices, pointers and candidate positions; no global danger flag
  is used.


### X2 level-1 compression follow-up (2027-01-01)

Same corpus, host, release/ORC and isolated-process methodology as X0/X2.
The follow-up keeps the level-1 parser decisions and compressed bytes
unchanged; only the fast match-finder path, ring tail copies, range-coder
emission and output appends were optimized.

| Level | Compress time (X2 -> follow-up) | Compress size | Decompress time | Gate |
|---|---:|---:|---:|---|
| 1 | 1.37x -> **1.11x** (repeat 1.05-1.06x) | 1.020x (unchanged bytes) | 1.25x | OK |
| 6 | 1.43x -> 1.40x | 1.017x | 1.32x | OK |
| 9 | 1.09x -> 1.04x | 1.017x | 1.19x | OK |

Per-file L1 compression time was 1.02-1.23x and compressed size 0.985-1.049x
(all within the 1.05x L1 size limit). Every compressed output matched the
X2 baseline byte-for-byte and round-tripped through `xz -dc`. Callgrind on
the compression-only mode (`--mode:comp --level:1 --runs:1`, release with
`--debugger:native`) dropped from 811,229,301 to 665,653,567 instructions on
`binary.bin` (-18.0%) and from 6,879,295,658 to 5,303,448,280 on
`text.nim.md` (-22.9%).

Implementation notes:

- `codecs/lzma_mf.nim`: `hcFindBest` searches the same hash2/hash3/HC4
  candidates in the same newest-to-oldest tie order as `hcProcess` but returns
  only the selected length and distance; the chain length is capped to
  `min(niceLen, maxLenLimit)` so arbitrary callers keep `findMatches`
  semantics. `hcInsertRange` performs bulk fast-mode insertion with the same
  hash/prev validity bounds, `matchLensForReps` validates each repeat
  distance before comparing, and `finishChunk` copies the circular ring tail
  with at most two masked contiguous `copyMem` calls.
- `codecs/io.nim`: `appendBytes` performs one `setLen` and one `copyMem` for
  non-aliasing byte-array appends; `lzma2_enc.nim`, `xz_enc.nim` and
  `lzma_alone.nim` use it for chunk/header/body emission while preserving all
  existing size limits and validation before output.
- `codecs/lzma_range.nim` / `codecs/lzma_enc_base.nim`: `encodeBit`,
  `encodeDirectBits` and `shiftLow` are inlined and the internal
  symbol-emitter block uses `{.push checks: off.}` with an explicit safety
  proof covering model indices, lengths, distances and sequence bounds.
- A chain-first candidate-order variant was measured ~4% fewer instructions
  but changed output on `data.csv`/`text.nim.md`; it was not selected.

### X3 measured block parallelism (2026-12-30)

Environment: same Linux x86_64 AMD Ryzen 7 5800H host, Nim 2.2.14
`-d:release --mm:orc --threads:on`, 32 MiB deterministic mixed payload, 8 MiB
blocks (4 blocks), 4 workers pinned to four physical cores
(`taskset -c 8,10,12,14` by default, i.e. one thread per physical core),
interleaved warm-up and timing, median of 7 runs. Every parallel output was
verified byte-identical to sequential compression and round-tripped
byte-for-byte before timing. Reproduce:

```bash
nim c -d:release --mm:orc --threads:on --path:src \
  -o:/tmp/opencode/bench_xz_parallel benchmarks/bench_xz_parallel.nim
taskset -c 8,10,12,14 /tmp/opencode/bench_xz_parallel \
  --size:32MiB --blocks:8MiB --level:1,6,9 --workers:1,4 --runs:7
```

| Level | Compress ms (1 -> 4 workers) | Encode speedup | Decompress ms (1 -> 4 workers) | Decode speedup |
|---|---:|---:|---:|---:|
| 1 | 1672.9 -> 562.3 | 2.98x | 227.0 -> 61.5 | 3.69x |
| 6 | 4058.3 -> 1222.6 | 3.32x | 205.8 -> 55.7 | 3.70x |
| 9 | 4176.3 -> 1355.9 | 3.08x | 204.7 -> 56.6 | 3.62x |

Compressed sizes were identical (5,743,896 / 5,262,000 / 5,262,000 bytes) for
1 and 4 workers at L1/L6/L9. Decode and L6/L9 encode exceed 3x on 4 cores;
L1 encode is 2.93-3.36x across runs on this shared host. Running four
independent 8 MiB L1 encodes simultaneously on the four cores takes about
500 ms each versus 387 ms alone, confirming multi-core clock scaling and host
load account for the gap from the ideal 4x, not per-block overhead. ARM
repetition is pending.

Implementation notes:

- `codecs/xz_parallel_common.nim` holds worker resolution and structured
  error transfer; `xz_parallel_enc.nim` splits input at block boundaries and
  encodes complete independent XZ blocks concurrently (streaming uses bounded
  waves and copies each encoded block into owned shared memory before merging
  in order); `xz_parallel_dec.nim` scans validated footer/index metadata
  non-destructively, allocates the final output once within the same 64 MiB /
  1024x / configured limits as the sequential path, decodes blocks into
  disjoint output slices, verifies per-block declared sizes and checksums,
  and falls back to the sequential decoder for unsupported structure,
  malformed metadata or oversized preallocation.
- Thread safety follows the existing `zip_parallel.nim` pattern: workers
  receive raw pointers and scalar offsets, allocate all codec state
  (filters/options/seqs) locally, never share GC-managed values, and use
  `{.cast(gcsafe).}` only around thread-local codec calls. `xz_enc.nim`
  exports `buildXzEncoderFilters`/`encodeXzBlock` and `xz_dec.nim` exports
  `decodeXzBlockToMem` for block reuse; sequential paths are unchanged.

### X4 measured checksum acceleration (2026-12-30)

Environment: same Linux x86_64 AMD Ryzen 7 5800H host, Nim 2.2.14
`-d:release --mm:orc`, real corpus files `binary.bin`, `data.csv`,
`data.json`, `sources.tar`, `text.nim.md`. `benchmarks/bench_xz_checks.nim`
measures packit CRC64/SHA-256 and `benchmarks/bench_xz_checks_ref.py` measures
system liblzma 5.8.5 `lzma_crc64` / Python 3.14 `hashlib` SHA-256 with the same
per-file iteration counts (64 MiB CRC64 / 16 MiB SHA-256 target per sample),
2 warm-ups and median of 9 runs; every output digest was compared between
implementations before reporting. Ratios are packit / reference (lower is
better), geometric mean over the five files:

| Check | Scalar baseline | Accelerated | Gate |
|---|---:|---:|---|
| CRC64 | 6.945x | **0.965x** (16.0 GB/s) | <=1.3x met |
| SHA-256 | 8.493x | **0.998x** (2.0 GB/s) | parity with `hashlib` |

Per-file accelerated ratios were 0.934-0.995x for CRC64 and 0.994-1.000x for
SHA-256; scalar CRC64 was 6.74-7.12x and scalar SHA-256 8.46-8.51x. The same
run end-to-end `bench_xz_compare.nim --gate` repeated the X2-X3 gates OK on
this host (L1/L6/L9 comp time 1.32x/1.46x/1.09x, size 1.020x/1.017x/1.017x,
dec time 1.25x/1.29x/1.18x).

Instruction/branch evidence (`perf stat -r 5` on 1 MiB of `text.nim.md`
processed 8 times, release/ORC with `--debugger:native`; counts are totals for
8 MiB):

| Path | Instructions | Branches | Branch misses |
|---|---:|---:|---:|
| CRC64 scalar slicing-by-8 | 35.0M | 2.17M | 4.5k |
| CRC64 CLMUL | 3.96M (8.9x fewer) | 0.20M | 4.5k |
| SHA-256 scalar | 752.9M | 76.7M | 136.0k |
| SHA-256 SHA-NI | 20.9M (36.0x fewer) | 0.20M | 4.6k |

Callgrind cannot execute SHA-NI on this Valgrind build (SIGILL), so the
hardware-path evidence above comes from `perf stat`; scalar callgrind counts
match the `perf` instruction totals.

Implementation notes:

- `codecs/crc64_fast.nim`: four-lane 512-bit CLMUL folding adapted from XZ
  Utils `crc_x86_clmul.h` (0BSD attribution in-file), runtime-detected via
  `__builtin_cpu_supports("pclmul"/"ssse3"/"sse4.1")`, `target` attribute so
  the default build needs no `-mpclmul`, and portable slicing-by-8 fallback
  for short (<16 byte), unsupported or non-x86 paths. The C entry uses the
  finalized `lzma_crc64` convention; `crc64Feed` converts raw incremental
  state around it and preserves arbitrary chunk boundaries.
- `codecs/sha256_fast.nim`: SHA-NI block compression adapted from Jeffrey
  Walton's public-domain `sha256-x86.c` (Intel/Sean Gulley miTLS code, based
  on Intel intrinsics), runtime-detected via `__builtin_cpu_supports("sha"/
  "ssse3"/"sse4.1")`. `sha256Update` copies buffered tails with `copyMem` and
  compresses all full 64-byte blocks in one hardware call; padding/final
  blocks and every unsupported/non-x86 target use the portable `compressBlock`.
- Tests: `tests/test_xz_checks_hw.nim` validates hardware/auto paths against
  independent scalar references (byte-at-a-time CRC64 table and a separate
  FIPS 180-4 SHA-256 block reference) over lengths 1..300000, alignments,
  seeded states, every two-way split, 1-byte/growing incremental feeds and
  the 1,000,000-'a' NIST vector; it runs in ORC release/debug and ARC debug,
  and compiled/ran with GCC and Clang.

Reproduce:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_checks.nim \
  --runs:9 --gate --csv:/tmp/opencode/x4_checks_bench.csv
```
