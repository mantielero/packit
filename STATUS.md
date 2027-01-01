# packit status

Last updated: 2027-01-01

This file tracks roadmap progress. See `AGENTS.md` for the phases and
`README.md` for user-facing capabilities.

## Summary

| Phase | Status |
| --- | --- |
| 0. Foundation (packaging, CI, reproducible benchmarks) | Done |
| 1. Correctness + cheap performance | Done on x86_64 (ARM repetition pending; compile-time backend choice is by design) |
| 2. Architecture, streaming, ZIP64 | Done |
| 3. Compatibility (metadata, gzip/tar, encryption, zstd) | Mostly done |
| 4. Parallelism / optional C backends | Done (opt-in libdeflate + per-entry parallelism) |
| XZ / LZMA_Alone (pure Nim) | Implemented (levels 0-9, checks, filters, streaming, `.lzma`, streaming `.tar.xz`, `xzStreamInfo` metadata); X0 liblzma comparison, X1 fast decoder, X2 encoder ratio, X3 block parallelism, X4 CRC64/SHA-256 acceleration, X5 integrations and X6 robustness/fixtures done; X7 ARM pending |

**Default deflate backend:** pure-Nim (`deflate.nim`). System libdeflate
is opt-in with `-d:packitLibdeflate` (legacy alias
`-d:packitLibdeflateSystem`), and zippy with `-d:packitZippyDeflate`.
Precedence: libdeflate > zippy > pure; `-d:packitPure` is a legacy no-op.

## Phase 0 - foundation

- [x] `packit.nimble` with `test` and `bench` tasks
- [x] CI matrix: Linux/Windows/macOS, ORC + ARC, Nim 2.2.x
- [x] Reproducible benchmark (`benchmarks/bench_baseline.nim`) with median/CSV
- [x] Committed baseline artifact (`benchmarks/baseline_release_orc.csv`)
- [x] `PERFORMANCE.md` current snapshot (methodology/history in
      `PERFORMANCE_HISTORY.md`)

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
- [x] Default-backend policy documented (pure Nim by default; libdeflate
      and zippy opt-in via explicit flags)

- [x] Task 0 (plan v3): deterministic real-data corpus builder
      (`benchmarks/make_corpus.nim`, >= 8 MB, gitignored output) and
      corrected real-corpus benchmark (`benchmarks/bench_real_corpus.nim`):
      libdeflate reference uses exact-size + preallocated output
      (`decompressInto`), packit uses `inflateInto` with known `maxOut`;
      per-file/per-class (geo mean) reporting, joint time+size gate,
      median of 9. Direct inflate reference bench
      (`benchmarks/bench_inflate_direct.nim`) and incremental stream
      corpus bench (`benchmarks/bench_inflate_stream_corpus.nim`) added.
      `benchmarks/profile.sh` (callgrind) added. Synthetic benches remain
      stress-only (not acceptance).
- [x] Task 2.1 (superseded by rewritten encoder): direct len/dist code
      tables, 32-bit bit-writer flush, `int32` match tables, packed
      `uint64` token. The earlier real-corpus measurements were comp
      2.17x/1.15x/0.49x, size 1.040x/1.046x/1.060x (L1/L6/L9); the
      rewritten `deflate_huff`/`deflate_mf`/`deflate_enc` encoder now
      gives comp 1.10x/1.12x/1.13x with size 1.000x (byte-identical to
      libdeflate) on 2026-12-18.
- [x] Initial fast-inflate baseline (`inflate_fast.nim`) was superseded
      by fast2/A1/A2 below. Historical measurements remain in
      `PERFORMANCE_HISTORY.md`; `inflate_fast.nim` and the reference
      decoder remain fallback/oracle.
- [x] Plan v3.1 Task 1a-1d + A1 (fast2 module and whole-buffer known-size
      integration):
      `codecs/inflate_fast2.nim` implements the zero-padded/64-bit
      contract with per-call reusable tables, table entries carrying
      extra-bit counts + flags, libdeflate-style fast loop (preloaded
      litlen entry, up to 3 fast literals per refill) and unrolled match
      copies. `inflateInto(input,dst,maxOut,expectedSize)` dispatches to
      `inflateFast2Into` when expectedSize is known, and
      `DeflateCodec.decompress`/`decompressInto` use `opts.expectedSize`
      (reference decoder remains fallback/oracle; no module-global table
      state; size mismatch is a codec error, configured limits checked
      up front). Validation: `tests/test_inflate_fast2.nim` (ORC+ARC,
      release/checks-enabled, pure mode), full `nimble test` ORC, ARC
      decoder suites, and differential fuzz vs libdeflate/reference
      through the integrated path (valid, truncations, 4000 mutations,
      3000 junk) in release/debug; CI runs the test in the default pure
      mode and with the libdeflate backend.
      Performance (median 9, release/ORC, integrated known-size path,
      2026-12-18): direct bench 1.15-1.28x at L6 vs libdeflate;
      real-corpus overall geo mean dec 1.13x/1.14x/1.13x (L1/L6/L9);
      per-class 1.02-1.19x integrated (direct 1.03-1.20x, text L6 at the
      1.20x boundary) so the 1.2x meta is **not declared met** per
      class/ARM. Memory (text L6 VmHWM): 12,100 KB vs baseline 10,516 /
      libdeflate 10,528 / zippy 26,960. Current snapshot in
      `PERFORMANCE.md`; detail in `PERFORMANCE_HISTORY.md`.
- [x] Plan v3.1 Task 1c incremental/sink integration (A2): persistent
      resumable `codecs/inflate_state.nim` core drives `InflateStream`,
      `inflateToSinkConsumed` and unknown-size `inflateInto`; the
      `fastSymbols` path brings `bench_inflate_stream_corpus` geo mean
      to 2.13x (from 4.79x persistent core / 6.60x old block core) on
      2026-12-18. Remaining: ARM repetition and final A thresholds.
- [x] Declared-size allocation hardening: validate `maxDecompressedSize`
      and DEFLATE max expansion (~1032x) before allocating in libdeflate,
      pure/fast2 and zippy codecs; use `newSeqUninit` for exact-size
      buffers; validate zstd frame content size against limits/expansion
      and streaming fallback; guard tar size/sparse segment bounds and zip
      ratio multiplication; gzip ISIZE only verified post-decode (no
      preallocation); parallel ZIP flows through the hardened codecs.
      Regression tests: forged central-directory 2.5 GB size (sequential,
      codec-level and parallel) and forged zstd frame content size.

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
- [x] Task D: own CRC with PCLMULQDQ/SSE4.1, VPCLMULQDQ/AVX2
      (256-bit) and VPCLMULQDQ/AVX-512VL (512-bit), runtime detection,
      and slicing-by-8 fallback (`codecs/crc32_fast.nim`, used by
      `crc32`/`crc32Update` in the default pure build too).
      2026-12-18: 1.15x libdeflate on the 9.6 MB real corpus and 1.07x
      on 16 MiB; the ≤1.2x threshold is met on these runs (SSE-only was
      1.49x), pending ARM repetition. The default build does not link
      libdeflate; the system libdeflate backend remains opt-in.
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
- [x] tar / tar.gz / tar.xz container (USTAR read/write, GNU `L` written when
      the name cannot fit ustar, pax `path`/`linkpath`/`mtime`/`size`
      read+write, tar.gz/tar.xz helpers) + Python fixtures and interop check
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
      (pure-Nim `nimcrypto` dependency in the default build; method 99)
- [x] zstd codec (own pure-Nim, levels 1-9, ZIP method 93; optional `-d:packitZstd` = system libzstd)
- [x] XZ stream format (pure-Nim LZMA/LZMA2 encoder+decoder, Delta/BCJ
      filters, None/CRC32/CRC64/SHA-256 checks, streaming, multi-block,
      concatenation/padding, limits) + standalone `.lzma` (LZMA_Alone)
      container + `.tar.xz` helpers + xz CLI interop tests
- [x] XZ X0-X4 performance work: real-corpus liblzma comparison baseline
      (X0), fast memory decoder core + preallocation (X1, dec time geo mean
      1.43x/1.34x/1.18x, dec mem 0.24-0.32x), BT4 optimal encoder with
      level-1 lazy parser (X2, comp time 1.37x/1.43x/1.09x and size
      1.019x/1.017x/1.017x at L1/L6/L9, all gates OK), opt-in parallel
      block encoding/decoding (X3, 4-worker encode 2.98x/3.32x/3.08x and
      decode 3.69x/3.70x/3.62x at L1/L6/L9 on 4 physical cores; bytes
      identical to sequential), and runtime CLMUL/SHA-NI checksum
      acceleration (X4: CRC64 0.965x liblzma `lzma_crc64`, SHA-256 0.998x
      `hashlib`, scalar baselines 6.945x/8.493x), and X5 integrations
      (streaming `.tar.xz` writer with 24,248 KB vs 186,804 KB buffered
      `VmHWM` on a 32 MiB entry and byte-identical output, public
      `xzStreamInfo` block/index metadata parser, explicit unsupported
      errors for ZIP methods 14/95) and X6 robustness/fixtures
      (`test_xz_robustness.nim` differential `xz` CLI validation/mutation
      fuzz, RISC-V 5.6+ and unsupported-feature fixtures, forged-index/limit
      regressions). X7 (ARM) remains pending (no ARM host available).

## XZ stream format (Phase X)

- [x] wire format: stream header/footer, block headers, index, canonical
      varints, reserved bits/padding/CRC checks (`xz_format`, `xz_varint`)
- [x] checksums: own CRC64 and incremental SHA-256 with runtime x86_64
      CLMUL/SHA-NI acceleration and portable fallback (`crc64_fast`,
      `sha256_fast`); incremental check state for None/CRC32/CRC64/SHA-256
      (`crc64`, `sha256`, `xz_common`)
- [x] standalone LZMA decoder core with range coder, dictionary and LZMA2
      chunk-state preservation; LZMA2 raw fixtures decoded
- [x] XZ decoder: multi-block, concatenated streams and 4-byte stream
      padding, all checks, output/memory/ratio limits, `verifyChecks`,
      `allowConcatenatedStreams`, structured format/checksum/limit/unsupported
      errors (`xz_dec`, `xz_input`)
- [x] filters: Delta (distances 1..256) and BCJ x86/PowerPC/IA64/ARM/
      ARMThumb/SPARC/ARM64/RISC-V with start offsets and streaming tails
      (`lzma_delta`, `lzma_bcj`, `xz_filters`); validated against xz fixtures
      and chunk-boundary tests
- [x] own LZMA/LZMA2 encoder and XZ writer: levels 0-9, range coder, hash
      chain match finder, LZMA2 compressed/uncompressed fallback with model
      rollback, configurable block size/dictionary/check/filter chain,
      multi-block and streaming `Stream` output (`lzma_*`, `xz_enc`)
- [x] public API: `xzCompress`, `xzCompressToStream`, `xzDecompress`,
      `xzDecompressToSink`, `xzDecompressToStream` (memory + `Stream`)
      exported from `packit` (`containers/xz.nim`)
- [x] standalone `.lzma` (LZMA_Alone) container/API: 13-byte header
      (properties, dictionary, known/unknown size), end-marker streams,
      streaming writer with bounded chunk state, stream/sink decoder,
      `lzmaCompress`/`lzmaDecompress` memory + `Stream` overloads,
      output/memory/ratio limits (`lzma_alone`, `containers/lzma`)
- [x] `.tar.xz` streaming writer: `newTarXzFileWriter` feeds tar headers and
      payloads incrementally into `XzStreamWriter` (bounded memory, finish on
      `close`), `openTarXzBytes`/`openTarXzFile` with XZ options/limits
- [x] public `xzStreamInfo` block/index metadata parser (`xz_index.nim`);
      validates headers/index/footer/concatenation/padding without decoding
      and exposes per-block offsets, sizes, filters and checks
- [x] tests/fixtures: `tests/data/xz/` fixtures from xz CLI (all checks,
      multi-block, raw LZMA2, all filters/start offsets/chains, recent-xz
      RISC-V and unsupported-feature fixtures); suites
      `test_xz_checks`, `test_xz_checks_hw`, `test_xz_format`,
      `test_xz_filters`, `test_xz_decoder`, `test_xz_encoder`,
      `test_xz_robustness` including malformed/truncated/mutation fuzz,
      differential `xz` CLI validation and optional `xz` CLI interop;
      `tests/data/lzma/`
      xz-generated fixtures and `test_lzma` (known/unknown headers,
      streaming, cross-chunk state, limits, fuzz, xz CLI interop)
- [x] reproducible baseline benchmark: `benchmarks/bench_xz.nim`
      (deterministic mixed data, median CSV; pure baseline)
- [x] X0 liblzma comparison baseline: `benchmarks/bench_xz_compare.nim`
      + `benchmarks/bench_xz_liblzma.py` (real corpus, L1/L6/L9, isolated
      child processes, `VmHWM` minus data-only baseline, per-file +
      geometric-mean ratios, joint time/size gate). 2026-12-29: size
      1.085x/1.148x/1.141x, compress time 0.95x/0.38x/0.40x, decompress
      time 3.35x/3.70x/3.30x (L1/L6/L9). See `XZ_PLAN.md` and
      `PERFORMANCE.md`.
- [x] X1 fast decoder (reserved output/pointer writes, memory-to-memory
      dictionary, 8-byte match copies, local range-coder state, chunked
      CRC64, differential fuzzing; target <=1.5x liblzma, stretch <=1.25x).
      2026-12-29 release/ORC real corpus: decompress time geo mean
      1.43x/1.34x/1.18x at L1/L6/L9 (from 3.35x/3.70x/3.30x), decoder
      memory delta 0.25x/0.24x/0.32x of liblzma; L6 text 216 KB vs
      12,544 KB. Shared `lzma_dec_core.nim` memory/ring core, direct
      output-as-dictionary path, bounded footer/index preallocation and
      pointer/slicing-by-8 `crc64Feed`; unchecked core indices have a
      written safety proof. <=1.5x met on geo mean; <=1.25x stretch not
      met at L1/L6. Key suites green ORC release + ARC debug; differential
      fuzz vs `xz` CLI (62 streams + 500 mutations/truncations).
- [x] X2 encoder ratio (parameter parity, lazy, BT4, optimal parse;
      target size <=1.02x L6/L9 and <=1.05x L1 with time <=1.5x). 2026-12-30
      release/ORC real corpus: comp time 1.37x/1.43x/1.09x, size
      1.019x/1.017x/1.017x at L1/L6/L9; all joint gates OK on x86_64.
      The 2027-01-01 output-preserving level-1 fast-mode follow-up
      (`hcFindBest`/`hcInsertRange`/`matchLensForReps`, bulk appends and
      inlined range-coder ops) kept compressed bytes byte-identical and
      measured comp time 1.11x (repeat 1.05-1.06x), size 1.020x, dec time
      1.25x at L1; full L1/L6/L9 gate OK (L6 1.40x/1.017x/1.32x, L9
      1.04x/1.017x/1.19x). Callgrind compression-only instructions dropped
      -18.0% (binary) / -22.9% (text); full ORC, ARC key suites and threaded
      XZ parallel tests green.
- [x] X3 parallel block encoding/decoding (`XzOptions.workers` /
      `XzDecodeOptions.workers`, default 0 = sequential; requires
      `--threads:on`, sequential fallback otherwise). 2026-12-30 pinned to 4
      physical cores, 32 MiB / 8 MiB blocks, release/ORC median 7 runs:
      encode 2.98x/3.32x/3.08x and decode 3.69x/3.70x/3.62x at L1/L6/L9,
      compressed bytes byte-identical (`xz_parallel*.nim`,
      `bench_xz_parallel.nim`, `test_xz_parallel.nim`). L1 encode is
      marginally below 3x due to multi-core clock scaling on this host
      (2.93-3.36x across runs); decode and L6/L9 encode pass >=3x. ARM
      pending.
- [x] X4 CRC64/SHA-256 acceleration (CRC64 <=1.3x liblzma). 2026-12-30
      release/ORC real corpus median 9 runs: CRC64 **0.965x** liblzma
      (`lzma_crc64`) from a 6.945x scalar baseline, SHA-256 **0.998x**
      Python `hashlib` from 8.493x scalar; all digests matched.
      `perf stat` 8 MiB text: CRC64 35.0M -> 3.96M instructions, SHA-256
      752.9M -> 20.9M. Differential oracle suite `test_xz_checks_hw` green
      ORC/ARC/debug/release and clang; full `nimble test` ORC green. See
      `XZ_PLAN.md`/`PERFORMANCE.md`.
- [x] X5 `.tar.xz` streaming, ZIP method decision (14/95 explicit
      unsupported errors; top-level streams only), XZ block index API:
      2026-12-31 streaming `.tar.xz` 32 MiB entry `VmHWM` 24,248 KB vs
      186,804 KB buffered/byte-identical; `test_xz_index.nim` covers
      multi-block/checks/filters/concatenation/padding and malformed
      metadata; full ORC, ARC key suites and threads tests green
- [x] X6 robustness/fixtures: `test_xz_robustness.nim` differential
      validation against `xz` CLI 5.8.5 (encoder output and CLI streams across
      levels/checks/filters/RISC-V start offsets/concatenation, deterministic
      mutation/truncation/insert/delete fuzz with matching outcomes/bytes),
      limit regressions across memory/`Stream`/sink paths (forged 1 TiB index
      size, exact/overflow output size, ratio, dictionary memory), recent-xz
      RISC-V fixtures (`filters_riscv_sha256_start.xz`,
      `filters_riscv_delta_start.xz`), unsupported-feature fixtures (Check ID
      2, unknown filter ID `0x0C`) raising structured `PackitUnsupportedError`,
      and `tests/data/xz/README.md` provenance. `test_xz_robustness` probes
      `xz --riscv` support and skips only those CLI comparisons on older XZ
      Utils (validated with a simulated 5.4.5 wrapper); packit-only RISC-V
      fixture coverage still runs. Full ORC, ARC and threads green
- [ ] X7 ARM64 benchmark/test run (no ARM host available in this environment)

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
- Deflate decompression: known-size whole-buffer uses
  `codecs/inflate_fast2.nim` (the default pure build; `inflateInto` with
  `expectedSize` and `DeflateCodec` with `opts.expectedSize`), reaching
  1.13-1.14x overall geo mean vs libdeflate on the real corpus
  (integrated per-class 1.02-1.19x; direct 1.03-1.20x; text L6 at the
  1.20x boundary). Incremental `InflateStream`, sink and unknown-size
  paths use persistent `codecs/inflate_state.nim` (2.13x on the stream
  corpus). `inflate_fast.nim` and the bit-by-bit reference remain
  fallback/oracle. The 1.2x per-class meta and ARM repetition are still
  pending. Current snapshot in `PERFORMANCE.md`, history in
  `PERFORMANCE_HISTORY.md`.
- Own compressor size (Task B, `codecs/deflate_dyn.nim`): rewritten
  encoder (`deflate_huff`/`deflate_mf`/`deflate_enc`: fastest/greedy/
  lazy/lazy2, exact stored/fixed/dynamic choice, 15-bit-limited Huffman)
  is the pure codec's `compress` for levels 1..9. Output is byte-identical
  to libdeflate over all 54 real-corpus cells (1.000x), pending ARM
  repetition.
- Own compressor speed (Task C): the rewritten encoder reaches time geo
  mean 1.10x/1.12x/1.13x at L1/L6/L9 with size 1.000x on the real corpus
  (2026-12-18); every class/level passes the joint gate on this machine.
  ARM repetition pending.
- TAR write emits USTAR, GNU longname (`L`/`K`) or a pax `x` header when the
  name/link does not fit ustar. Sparse files are read (GNU 'S', holes expanded) and
  can be written as GNU sparse (`S`) when holes/segments fit the in-header map;
  `addEntryFromStream` streams payloads. tar.gz is assembled in memory and
  compressed on `close`; tar.xz streams incrementally through
  `XzStreamWriter` with bounded memory (`workers > 1` uses the sequential
  streaming path and emits identical bytes).
- Unix permissions are restored only when `preservePermissions` is enabled; only
  the 0o777 bits are applied and setuid/setgid/sticky bits are never restored.
- Own zstd codec: real-corpus measurements vs system libzstd 1.5.7 are
  1.201x encode time / 1.0058x size and 1.48x decode; some per-cell
  thresholds are not met (`PERFORMANCE.md`). Stream methods still buffer
  whole inputs (Z4), `.tar.zst` is not implemented, and ARM figures are
  pending.
- zstd is pure Nim by default (`-d:packitZstd` uses system libzstd).
  WinZip AES is available in the default build via the declared pure-Nim
  `nimcrypto` dependency. ZipCrypto is pure Nim but weak (interop only).
  ZipCrypto streaming write is incremental; WinZip AES and encrypted
  raw-copy paths buffer the payload.
- ZIP names/comments without the UTF-8 flag are decoded as CP437 per the
  specification. Archives that store UTF-8 names but leave the flag unset will
  expose mojibake names.
- XZ is pure Nim. Block parallelism is opt-in (`workers > 1`, requires
  `--threads:on`; without threads it falls back sequentially with identical
  bytes): memory-buffer compression/decoding and bounded-wave streaming
  compression are parallel; the `Stream` decoder stays sequential. For very
  large streams the parallel memory decoder falls back to the sequential
  decoder when preallocation would exceed its 64 MiB / 1024x input caps.
  CRC64/SHA-256 use runtime-detected x86_64 CLMUL/SHA-NI kernels with
  portable fallbacks. Performance versus liblzma is tracked in `XZ_PLAN.md`
  and `PERFORMANCE.md`; X5 integrations are complete (streaming `.tar.xz`,
  `xzStreamInfo` metadata API, ZIP methods 14/95 explicitly unsupported) and
  X6 robustness/fixtures are complete, while X7 ARM validation remains
  pending (no ARM host available).
  Standalone `.lzma` supports single LZMA1 streams (known-size or unknown-size
  with end marker); `.tar.xz` readers/writers reuse the XZ stream API.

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
- `tests/test_inflate_fast2.nim` - known-size fast2 differential, limits, truncation, Into
- `tests/test_inflate_incremental.nim` - persistent incremental inflate: chunks, resume, limits
- `tests/test_deflate_dyn.nim` - deflate compressor roundtrips and size-aware path
- `tests/test_deflate_encoder_diff.nim` - own encoder differential/boundaries, byte-identical oracle
- `tests/test_limited_lengths_property.nim` - Huffman length-limiting property tests
- `tests/test_crc32_fast.nim` - hardware CRC kernels vs slicing-by-8 (alignments, chunking)
- `tests/test_parallel.nim` - parallel ZIP write/read batches, error handling
- `tests/test_tar.nim` - tar/tar.gz/tar.xz roundtrips
  (files/dirs/binary/long names), tar.xz incremental streaming/cleanup,
  Python USTAR/GNU/PAX/tar.gz fixtures, checksum and traversal rejection,
  optional xz CLI interop
- `tests/test_metadata.nim` - Unix permission restoration, symlink policies
  (reject/skip/create), escaping-target rejection, symlink writers
- `tests/test_cp437.nim` - CP437 decoder vectors, legacy fixture names,
  UTF-8 passthrough, patched CP437 archive extraction
- `tests/test_encryption.nim` - ZipCrypto round-trip/wrong-password,
  WinZip AES round-trip and 7-Zip fixtures
- `tests/test_zstd.nim`, `test_zstd_dec.nim`, `test_zstd_enc.nim`,
  `test_zstd_stream.nim` - own zstd codec, libzstd oracle, fixtures, streaming
- `tests/test_xz_checks.nim` - CRC64, SHA-256, XZ varints, check state,
  LZMA/LZMA2 properties
- `tests/test_xz_checks_hw.nim` - hardware CRC64/SHA-256 vs scalar oracles
  across lengths, alignments, seeded states, incremental chunking and vectors
- `tests/test_xz_format.nim` - stream/block header, index, footer and filter
  property validation
- `tests/test_xz_filters.nim` - Delta/BCJ roundtrips and chunk-boundary tails
- `tests/test_xz_decoder.nim` - xz fixtures (checks, multi-block, filters,
  raw LZMA2), concatenation/padding, limits, malformed/truncated/mutation fuzz
- `tests/test_xz_encoder.nim` - levels/checks/streaming/multi-block/filter
  roundtrips, option validation, optional `xz` CLI interop
- `tests/test_xz_parallel.nim` - sequential/parallel byte identity (levels,
  checks, block sizes, filters, streams), streaming overloads, corruption and
  limit errors, truncation/mutation differential; runs with and without
  `--threads:on`
- `tests/test_xz_index.nim` - `xzStreamInfo` metadata for checks/multi-block/
  custom filters/concatenation/padding, truncation/CRC/padding/index/record
  rejection, and ZIP method 14/95 explicit unsupported errors
- `tests/test_xz_robustness.nim` - bidirectional `xz` CLI differential
  validation, deterministic mutation/truncation/insert/delete fuzz,
  RISC-V 5.6+ and unsupported-feature fixtures, and output/ratio/dictionary
  limit regressions across memory/`Stream`/sink decode paths
- `tests/test_lzma.nim` - standalone LZMA_Alone headers, known/unknown
  sizes, streaming/sink APIs, cross-chunk state, limits, malformed/
  truncation/mutation fuzz, xz-generated fixtures and CLI interop

Run everything with:

```sh
nimble test
```
