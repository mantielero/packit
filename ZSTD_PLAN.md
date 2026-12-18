# Own Zstandard codec: plan and acceptance

Goal: a pure-Nim Zstandard codec (RFC 8878) that is competitive with libzstd.
No linked or compiled C library in the codec. libzstd is allowed only as a test
and benchmark oracle, loaded at run time (`tests/helpers/zstd_ref.nim`), and
tests that need it skip when it is absent. zimstd is not used (its encoder
produces 1.3x-9.7x larger output than libzstd at the default level).

## Scope

- Levels 1-9 of libzstd 1.5.7 (fast, dfast, greedy/lazy/lazy2). Levels >= 10
  (btlazy2/btopt/btultra) are out of scope until 1-9 meet the thresholds.
- Frames: single and concatenated, skippable, content size, window descriptor,
  content checksum (XXH64). Dictionaries are rejected with a packit error
  (not supported), not ignored.
- Block types: raw, RLE, compressed (Huffman literals with 1 or 4 streams,
  treeless literals, FSE sequences with predefined/RLE/compressed/repeat tables,
  repeat offsets).
- Buffer and incremental (streaming) APIs, like the deflate codec.

## Acceptance thresholds (same as deflate, not to be lowered)

Measured against libzstd 1.5.7 at the same level number, release/ORC, median 9,
real corpus (`benchmarks/corpus`), per-file and geo mean:

| Metric | Threshold |
|---|---|
| Decompression time | <= 1.2x |
| Compression time | <= 1.3x |
| Compressed size | <= 1.02x |

Output need not be byte-identical to libzstd, but every frame must be accepted
by libzstd and the own decoder must accept every libzstd frame. Baseline
numbers: `benchmarks/bench_zstd_ref.nim` (CSV kept in `PERFORMANCE_HISTORY.md`
once the first own measurement exists).

Honest caveat: matching libzstd's ratio at L3-L9 depends on its matchfinder
heuristics (dfast with two hash tables, lazy/lazy2 chains, long windows); that is
the hard part and the size threshold may need several iterations.

## Steps (one validated step at a time, before/after figures each)

| Step | Content | Done when |
|---|---|---|
| Z0 | libzstd oracle helper + baseline bench | CSV baseline recorded |
| Z1 | Decoder: XXH64, FSE, Huffman, frame/block/sequence decode, limits | oracle differential on corpus + mutation fuzz; no non-`PackitError` exceptions |
| Z1b | Decoder speed (reader, table layout, fast sequence loop) | <= 1.2x on all files. **Measured 2026-12-18:** earlier Windows run geo mean 1.12-1.16x (L1/3/5/9); Linux re-measurement against system libzstd 1.5.7 gives 1.46-1.49x (single cells 1.02-1.68x), so **not met** on this reference |
| Z2 | Encoder v1: fast matchfinder, Huffman literals, FSE sequences, cross-block history, repeat offsets | libzstd reads everything; ratio recorded per level. **Done 2026-12-18** (`tests/test_zstd_enc.nim`) |
| Z2b | dfast (L3-4), greedy/lazy/lazy2 (L5-9) | size <= 1.02x, time <= 1.3x. **Linux re-measurement 2026-12-18:** levels 1-9 over the corpus: time geo mean **1.201x**, size geo mean **1.0058x** (earlier Windows run: 1.105x / 1.0068x). Above threshold: time `already.gz` L1/L2 (3.05x/3.18x), `binary.bin` L1/L3/L4 (1.33x-1.37x), `data.csv` L1/L2 (1.43x/1.36x); size `data.json` L1/L2 (1.023x/1.022x). Per-level geo L1/L2 1.49x |
| Z3 | `Codec` wrapper, ZIP method 93, `.zst` single stream, registry/flag decision | **Done 2026-12-18:** `zstd_pure.nim` (`PureZstdCodec`) is the default for `ccZstd`; `-d:packitZstd` still selects the libzstd FFI codec. `tests/test_zstd.nim` green with the own codec (ORC, ARC, default pure build); ZIP method 93 interoperates with Python 3.14 `zipfile` both ways (fixture `tests/data/zstd/python_method93.zip`). A `.zst` file is the bare frame, so no wrapper is needed; `.tar.zst` is not implemented yet |
| Z4 | Streaming encode/decode with constant memory | tests + memory figures |

Modules (each ~400-600 lines): `zstd_common` (tables, XXH64), `zstd_fse`,
`zstd_huf`, `zstd_dec`, `zstd_mf`, `zstd_enc`, `zstd_codec_pure`.
