# packit status

Last updated: 2026-12-15

This file tracks roadmap progress. See `AGENTS.md` for the phases and
`README.md` for user-facing capabilities.

## Summary

| Phase | Status |
| --- | --- |
| 0. Foundation (packaging, CI, reproducible benchmarks) | Done |
| 1. Correctness + cheap performance | Done (see leftovers; compile-time backend choice is by design) |
| 2. Architecture, streaming, ZIP64 | Done |
| 3. Compatibility (metadata, gzip/tar, encryption, zstd) | Mostly done |
| 4. Parallelism / optional C backends | Done (libdeflate + per-entry parallelism) |

## Phase 0 - foundation

- [x] `packit.nimble` with `test` and `bench` tasks
- [x] CI matrix: Linux/Windows/macOS, ORC + ARC, Nim 2.2.x
- [x] Reproducible benchmark (`benchmarks/bench_baseline.nim`) with median/CSV
- [x] Committed baseline artifact (`benchmarks/baseline_release_orc.csv`)
- [x] `PERFORMANCE.md` explaining methodology and the `Ratio` metric

## Phase 1 - correctness + cheap performance

- [x] Unsupported compression method no longer blocks listing; extraction of
      that entry fails with a clear error (`ccUnknown`)
- [x] Local/central compressed-size mismatch rejected (when no data descriptor)
- [x] Duplicate entry names rejected on write
- [x] Default per-entry decompression limit (1 GiB)
- [x] Name index (`ZipArchive.nameIndex`) for O(1) lookups
- [x] Deflate `hash3` uses high bits of the multiplicative hash
- [x] CRC32 slicing-by-8
- [x] zippy adapter avoids extra copies (`ptr + len` overloads)
- [x] Regression tests (`tests/test_phase1_regressions.nim`)
- [x] Default-backend policy documented (pure Nim by default; zippy opt-in)

- [x] Task 0 (plan v2): deterministic real-data corpus builder
      (`benchmarks/make_corpus.nim`, >= 8 MB, gitignored output) and
      real-corpus compression benchmark with thresholds
      (`benchmarks/bench_real_corpus.nim`, per-file + aggregate,
      median of 7, libdeflate roundtrip check, CSV/gate). Synthetic
      benches remain stress-only (not acceptance).
- [x] Task 2.1 (partial): direct len/dist code tables, 32-bit
      bit-writer flush, `int32` match tables, packed `uint64` token.
      Real-corpus aggregate (same machine, release/ORC): L1 2.49x /
      1.033 size, L6 1.48x / 1.029, L9 0.68x / 1.034 vs libdeflate
      (was 3.57x/1.90x/0.88x). Final section-6 thresholds not met.
- [x] Real-corpus decompression baseline measured (same bench): 1.84x /
      2.09x / 2.01x (L1/L6/L9) vs libdeflate; improved to ~1.53x/1.67x/
      1.63x after margin-guarded literal stores and an inlined
      match-copy fast path (noisy, ~1.5-1.7x across runs). Task 1
      (<=1.2x) not met.

### Phase 1 leftovers

- [x] zippy decompression limit: zippy 0.10.20 exposes no bounded
      inflate, so `uncompress` still allocates before the check (zippy
      limitation, documented in the adapter). `decompressToSink` now
      re-checks the limit before *each* sink chunk, so streaming
      callers never receive more than the cap.
- [x] CRC32 SIMD evaluated with measurements: slicing-by-8 runs at
      ~1.7 GB/s here; slicing-by-16 measured *slower* (~1.5 GB/s,
      cache pressure) and zlib's ~3 GB/s needs asm/PCLMUL. No change
      merged without a measured, portable win.
- [x] Task D (partial): own PCLMULQDQ/SSE4.1 folding CRC with
      runtime detection + slicing-by-8 fallback (`codecs/crc32_fast.nim`,
      now used by `crc32`/`crc32Update`). Measured 1.49× libdeflate on
      16 MiB (was 12.2× with slicing); the ≤1.2× threshold is **not
      met** and not lowered. libdeflate picks VPCLMULQDQ/AVX2 here;
      porting that variant is the remaining step. Removing libdeflate
      entirely waits on Tasks A–C.
- [ ] Deflate backend selection still compile-time only (by design for now)

## Phase 2 - architecture, streaming, ZIP64

- [x] Split ZIP into `zip_format.nim` / `zip_reader.nim` / `zip_writer.nim`
      with `zip.nim` as the public facade
- [x] Central-directory entry parsing deduplicated (`readCentralDirEntry`)
- [x] EOCD parsing unified (`parseEocdAt`)
- [x] ZIP64 EOCD record parsing unified (`parseZip64EocdRecord`)
- [x] ZIP64 write (large sizes/offsets, >65535 entries) + round-trip test
- [x] Streaming write from a source stream (`addEntryFromStream`, store) +
      test
- [x] Streaming read to a destination stream (`readEntryTo`) and single-entry
      extraction (`extractEntryTo`)
- [x] Bounded-memory deflate *decompression* output (`inflateToSink`, 32 KiB
      history window)
- [x] Incremental deflate *compression* on write (`DeflateCompressor`,
      32 KiB circular window; pure-Nim backend, level > 0)
- [x] Streaming write with unknown size (`startEntry` / `writeEntry` /
      `finishEntry`, data descriptor)
- [x] ZIP64 data descriptors in streaming write (64-bit descriptor and
      central-directory extra; >4 GiB covered by opt-in heavy test)
- [x] Extraction moved to `zip_extract.nim` (module size budget)
- [x] `extractAll` streams stored entries chunk by chunk (constant memory)

## Phase 3 - compatibility

- [x] gzip (RFC 1952) single-stream wrapper
- [x] zlib (RFC 1950) single-stream wrapper
- [x] Interop fixtures generated with Python `gzip`/`zlib`
- [x] Restore file modification times on extraction
- [x] Unix permission restoration on extraction (opt-in; setuid/setgid/sticky
      bits never restored)
- [x] Symlink creation on extraction (`spCreate`; absolute/escaping targets
      rejected) for ZIP and TAR, plus symlink writing helpers
- [x] tar / tar.gz container (USTAR read/write, GNU `L` written when the
      name cannot fit ustar, pax `path`/`linkpath`/`mtime`/`size` read+write,
      tar.gz helpers) + Python fixtures and interop check
- [x] CP437 filename decoding for legacy archives (UTF-8 flag respected)
- [x] ZIP extended timestamps (0x5455): UT mtime parsed on read
      (overrides DOS), written whenever `modified` is set
- [x] gzip concatenated-member decompression (RFC 1952, pure-Nim deflate path)
- [x] gzip/zlib streaming-style APIs (`*ToSink` / `*ToStream` / from `Stream` for
      compression and decompression; compressed input still buffered)
- [x] ZIP raw-copy helpers (`readEntryRaw`, `readEntryRawTo`, `addRawEntry`,
      `copyEntriesTo`) for no-recompression copies (streaming payload copy path)
- [x] Append-by-rewrite helpers (`newZipRewriteWriter`, `openZipRewriteWriter`,
      `appendToZipFile`, `appendZipFile`) that preserve existing entries via raw copy
- [x] True in-place ZIP append (`openZipAppendWriter`, `appendInPlace`):
      splices at the central-directory offset without rewriting existing
      local entries; refuses non-clean layouts (junk before the CD)
- [x] encryption: ZipCrypto (pure Nim, default) + WinZip AES
      (optional `-d:packitAes` + system libcrypto; method 99)
- [x] zstd codec (optional, `-d:packitZstd` + system libzstd; ZIP method 93)

## Known limitations

- Deflate *write* streaming is incremental for the pure-Nim backend
  (level > 0): compressed output is emitted per chunk with a 32 KiB
  window retained. Other deflate backends (zippy) and level 0 still
  buffer until `finishEntry`. Read/extract streams deflate output in
  chunks with a 32 KiB history window, although the compressed input
  is still read into memory.
- ZIP64 streaming above 4 GiB is covered by the heavy opt-in test
  (`-d:packitZip64BigTest`, writes 4.4 GB; excluded from default CI
  by design, validated locally against `unzip -t`/`7z t`).
- ZIP append comes in two forms: true in-place splice
  (`openZipAppendWriter`/`appendInPlace`, existing locals untouched,
  not crash-safe) and safe rewrite+replace (`appendZipFile`, raw-copied
  entries via temp file). Raw-copy write also has a stream overload to
  avoid holding compressed payloads in memory.
- Abandoning a streaming entry (`abortEntry`) leaves the archive inconsistent;
  callers should discard it.
- Gzip decompression supports concatenated members (pure-Nim inflate path).
  Compression and decompression from `Stream` are incremental
  (`*CompressToStream` / `InflateStream` cursor, bounded memory).
- Own fast inflate (Task A, `codecs/inflate_fast.nim`) is the default
  in `inflateConsumed`/`inflateToSinkConsumed`; the bit-by-bit
  reference remains as `*Ref` fallback/oracle. Measured ≤1.2×
  libdeflate decompression on this x86_64 machine (release, median
  of 5; see `PERFORMANCE.md`), pending ARM repetition. The
  incremental `InflateStream` (`deflate_stream.nim`) now decodes one
  complete block at a time through the same fast core with a
  persistent bit-reader state (`FastBlockState`: cursor + shared
  window), keeping its snapshot/rollback contract; measured ~1.0-1.1×
  libdeflate (from 5.0× with the reference cursor). Remaining: ARM
  repetition.
- Own compressor size (Task B, `codecs/deflate_dyn.nim`): one-shot
  path with per-block stored/fixed/dynamic choice and 15-bit-limited
  optimal lengths is the pure codec's `compress` for levels 1..9.
  Measured ≤1.005× libdeflate output on the fixed corpus
  (x86_64, release; see `PERFORMANCE.md`), pending ARM repetition.
  The incremental `DeflateCompressor` still emits fixed blocks;
  porting the dynamic choice there is part of Task C.
- Own compressor speed (Task C, in progress): measured tokenization
  optimizations (word-wise match extension, pre-reversed codes,
  token reserve, chain early-exit, stored early-exit probe, 64-bit
  bit writer, 4-byte hash, 2-way `ht` at level 1) bring text/
  repetitive/large to ~1.1–1.3× and incompressible data to ≤0.6×
  libdeflate, but mixed remains 5×–7× at levels 1/6 — the ≤1.3×
  threshold is **not met** and is not lowered.
  Closing it needs a segment-aware matchfinder for mixed data
  (see `PERFORMANCE.md`).
- TAR write emits USTAR, GNU longname (`L`/`K`) or a pax `x` header when the
  name/link does not fit ustar. Sparse files are read (GNU 'S', holes expanded) and
  can be written as GNU sparse (`S`) when holes/segments fit the in-header map;
  `addEntryFromStream` streams payloads. tar.gz is assembled in memory and gzipped on `close`.
- Unix permissions are restored only when `preservePermissions` is enabled; only
  the 0o777 bits are applied and setuid/setgid/sticky bits are never restored.
- zstd requires `-d:packitZstd` + system libzstd; WinZip AES requires
  `-d:packitAes` + system libcrypto. Without those flags the features
  raise unsupported. ZipCrypto is pure Nim but weak (interop only).
  ZipCrypto streaming write is incremental; WinZip AES and encrypted
  raw-copy paths buffer the payload.
- ZIP names/comments without the UTF-8 flag are decoded as CP437 per the
  specification. Archives that store UTF-8 names but leave the flag unset will
  expose mojibake names.

## Test suites

- `tests/test_zip_roundtrip.nim` - basic write/read/extract round-trips
- `tests/test_zip_edge_cases.nim` - security/corruption cases
- `tests/test_edge_cases.nim` - traversal, corrupt deflate, truncation
- `tests/test_limits.nim` - decompression and ratio limits
- `tests/test_zip2_fixtures.nim` - external/malformed fixtures
- `tests/test_phase1_regressions.nim` - Phase 1 regressions, ZIP64, streaming
  entry read/write
- `tests/test_fuzz_smoke.nim` - deterministic mutation/truncation/random-input
  smoke tests for the parser and inflate path
- `tests/test_single_stream.nim` - gzip/zlib wrappers, interop fixtures, limits
- `tests/test_inflate_fast.nim` - fast inflate differential vs reference/libdeflate, hostile inputs
- `tests/test_deflate_dyn.nim` - size-aware compressor roundtrips (reference/fast/libdeflate)
- `tests/test_tar.nim` - tar roundtrips (files/dirs/binary/long names),
  Python USTAR/GNU/PAX/tar.gz fixtures, checksum and traversal rejection
- `tests/test_metadata.nim` - Unix permission restoration, symlink policies
  (reject/skip/create), escaping-target rejection, symlink writers
- `tests/test_cp437.nim` - CP437 decoder vectors, legacy fixture names,
  UTF-8 passthrough, patched CP437 archive extraction
- `tests/test_encryption.nim` - ZipCrypto round-trip/wrong-password,
  WinZip AES round-trip (with `-d:packitAes`)

Run everything with:

```sh
nimble test
```
