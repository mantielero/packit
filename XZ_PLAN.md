# Pure-Nim XZ format support: plan and status

Goal: complete pure-Nim support for the XZ stream format (`.xz`) in Packit —
stream framing, checks, filters, own LZMA/LZMA2 codec, streaming, limits and
interoperability — without a mandatory C library. XZ is a top-level stream
format, not a ZIP codec; LZMA/LZMA2 modules remain reusable independently.

## Scope

- XZ wire format: stream header/footer, block headers, index, canonical
  variable-length integers, reserved bits/padding/CRC validation.
- Checks: None, CRC32 (existing), CRC64 (own slicing-by-8), SHA-256 (own
  incremental implementation).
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
  exported from `packit`.
- Standalone LZMA_Alone (`.lzma`): 13-byte header (properties, dictionary,
  known/unknown size), end-marker streams for unknown size, bounded-chunk
  streaming writer and stream/sink decoder; `lzmaCompress`, `lzmaCompressToStream`,
  `lzmaDecompress`, `lzmaDecompressToSink`, `lzmaDecompressToStream`,
  configurable lc/lp/pb/dictionary and output/memory/ratio limits.
- `.tar.xz` wrapper helpers reusing the XZ stream API (`newTarXzFileWriter`,
  `openTarXzBytes`, `openTarXzFile`).

## Realisation (2026-12-22)

| Area | Modules | Status |
|---|---|---|
| Checksums | `crc64.nim`, `sha256.nim` | Done |
| Wire format | `xz_varint.nim`, `xz_common.nim`, `xz_format.nim` | Done |
| LZMA core | `lzma_common.nim`, `lzma_range.nim`, `lzma_dict.nim`, `lzma_dec.nim` | Done |
| LZMA2 | `lzma2_dec.nim`, `lzma2_enc.nim`, `lzma_mf.nim`, `lzma_enc.nim` | Done |
| Filters | `lzma_delta.nim`, `lzma_bcj.nim`, `xz_filters.nim` | Done |
| Stream decoder/encoder | `xz_input.nim`, `xz_dec.nim`, `xz_enc.nim` | Done |
| Public API | `containers/xz.nim`, `containers/lzma.nim`, exported from `packit.nim` | Done |
| Standalone `.lzma` | `lzma_alone.nim`, `containers/lzma.nim` | Done |
| `.tar.xz` helpers | `containers/tar.nim` (`newTarXzFileWriter`, `openTarXz*`) | Done |
| Tests | `tests/test_xz_{checks,format,filters,decoder,encoder}.nim`, `tests/test_lzma.nim`, `tests/test_tar.nim` | Done |
| Fixtures | `tests/data/xz/`, `tests/data/lzma/` (xz CLI generated) | Done |
| Benchmark | `benchmarks/bench_xz.nim` | Baseline done |
| Optimization/parallelism | — | Future work |

## Tests and safety evidence

- `test_xz_checks.nim`: CRC64/SHA-256 standard vectors and incremental
  updates, canonical varints, check byte order/state, LZMA/LZMA2 properties.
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
- `test_tar.nim` (tar.xz section): writer/readback, XZ options/checks,
  extract-options overloads and optional `xz` CLI verification when available.
- `benchmarks/bench_xz.nim`: deterministic in-memory mixed data, release/ORC,
  median wall time and CSV columns for levels 0/1/3/6/9. It is a pure baseline;
  comparison against liblzma and parallel block encoding remain future work.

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

- Single-threaded block encoding; parallel multi-block encoding has not been
  implemented yet.
- Standalone `.lzma` is a single LZMA1 stream container (no concatenation or
  multi-stream padding); `.tar.xz` helpers assemble the tar in memory on
  `close`, matching the existing tar.gz wrapper.
- Performance has not been tuned or compared against liblzma; run
  `benchmarks/bench_xz.nim` before/after any performance change.
- `.xz` and `.lzma` are exposed as top-level stream APIs, not as ZIP
  compression methods.

## Performance work plan status (X0-X7)

The implementation/format/audit/streaming work above is complete. The
following tracks the self-contained XZ performance plan starting after
commit `cbaee71`.

| Step | State | Evidence |
|---|---|---|
| X0 measurements | Done | `benchmarks/bench_xz_compare.nim` + `benchmarks/bench_xz_liblzma.py` (same CSV schema, real corpus, levels 1/6/9, isolated processes for `VmHWM` minus data-only baseline, per-file + geometric-mean ratios, joint time/size gate). |
| X1 fast decoder | Pending | Profile: `getByteAtDistance` 25%, `copyMatch` 20%, `seq` growth 27%, `crc64Feed` 9%, `decodeBit` 6.5% (plan section 2). |
| X2 encoder ratio | Pending | Current size ratios L1/L6/L9 = 1.085x/1.148x/1.141x vs liblzma. |
| X3 block parallelism | Pending | Blocks are currently encoded/decoded sequentially. |
| X4 CRC64/SHA-256 acceleration | Pending | Own CRC64 is scalar slicing-by-8; SHA-256 is own portable incremental implementation. |
| X5 integrations | Pending | `.tar.xz` buffers in memory on close; ZIP XZ/LZMA methods and block index API not added. |
| X6 robustness | Pending | Existing truncation/mutation fuzz is present; differential fuzzing/docs/high-xz-version RISC-V fixtures still to extend. |
| X7 ARM | Pending | x86_64 only so far. |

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
