# AGENTS.md

## Project Purpose
This repository defines a **Nim** library designed to provide a unified interface for working with **archive containers** (`.zip`, `.tar`/`.tar.gz`/`.tar.xz`, single-stream gzip/zlib, XZ `.xz`, standalone `.lzma`; future `.7z`) and **compression algorithms** (`store`, `deflate`, own pure-Nim `zstd`, own pure-Nim LZMA/LZMA2/LZMA_Alone; future `lz4`, etc.).

## Roadmap / Scope
**Current implemented baseline:**
- ZIP container (read/write, ZIP64, streaming, raw-copy, append, parallel batches, ZipCrypto/WinZip AES)
- TAR, tar.gz and tar.xz containers (USTAR/GNU/pax, sparse read/write, path-safety validation)
- gzip/zlib single-stream wrappers
- XZ stream format: own pure-Nim LZMA/LZMA2 encoder+decoder, stream header/footer/block/index, concatenation/padding, block/index metadata API (`xzStreamInfo`), streaming `.tar.xz` writer, Delta + BCJ filters, None/CRC32/CRC64/SHA-256 checks (CRC64/SHA-256 runtime CLMUL/SHA-NI acceleration with portable fallback), memory/stream/sink APIs, limits
- standalone `.lzma` (LZMA_Alone) container/API: 13-byte header, known/unknown sizes, end marker, streaming writer/decoder, limits
- Deflate: pure-Nim codec by default; optional system libdeflate (`-d:packitLibdeflate`) or zippy (`-d:packitZippyDeflate`)
- Zstd: own pure-Nim codec levels 1-9 (ZIP method 93), optional system libzstd (`-d:packitZstd`)
- Path-safety checks, declared-size/limit hardening, fuzz tests, real-corpus benchmarks

**Roadmap phases (status):**
1. **Phase 0 (foundation):** `packit.nimble` packaging, CI (Linux/Windows/macOS, ARC/ORC), reproducible benchmarks (median/CSV, varied corpus) - Done.
2. **Phase 1 (correctness + cheap perf):** ZIP correctness fixes, name index, hardware CRC32, own pure-Nim deflate codec and decompression/encoder performance - Done on x86_64 (ARM repetition pending).
3. **Phase 2 (architecture + streaming + ZIP64):** split ZIP modules, unified parser/reader, streaming read/write APIs, ZIP64 write, constant-memory large-file handling - Done.
4. **Phase 3 (compatibility):** metadata/timestamps/attrs/CP437, append/raw-copy, gzip/zlib/tar.gz, encryption (AES/ZipCrypto via vetted crypto libs), zstd, symlinks - Mostly done.
5. **Phase 4 (performance beyond baseline):** parallel per-entry compress/extract, optional C backend (`libdeflate`), own-deflate work - Done (libdeflate remains opt-in; per-entry parallelism done).

## Work plan (current)
1. **Goal:** own DEFLATE and CRC32 codecs in Nim, with speed and output size close to libdeflate. Default builds compile no C library (compiler intrinsics, system calls and Nim dependencies declared in `packit.nimble` are allowed). Do not use zippy as a default/intermediate backend (reference in benchmarks only).
2. **Default backend:** the pure-Nim deflate codec is the default build. System libdeflate remains opt-in via `-d:packitLibdeflate` (legacy alias `-d:packitLibdeflateSystem`) for comparison/fallback; zippy is opt-in via `-d:packitZippyDeflate`. `-d:packitPure` is a legacy no-op. ARM repetition of the thresholds is still pending.
3. **Tasks in order:** Task 0 base (source-relative paths, external-consumer CI, fixed median/CSV benchmark, docs); Task A own decompressor; Task B output size; Task C compression speed; Task D own CRC32; Task E AES (nimcrypto) and zstd, independent.
4. **Rules:** one commit/PR per step with `nimble test` green (ARC/ORC); no performance change without before/after figures; publish with `-d:release` (danger as reference only) and repeat on ARM before declaring a threshold met; input data is untrusted (packit errors, not `doAssert`/compiler checks); never relax size limits or path/symlink validation; do not hand-roll crypto; do not lower thresholds.

### Progress (2026-12-18, re-measured on AMD Ryzen 7 5800H x86_64)

| Task | State | Evidence |
|---|---|---|
| 0 base | Done | Source-relative compile paths (consumer compile from an empty dir verified); fixed median/CSV codec baseline (`benchmarks/bench_codec_baseline.nim` + `baseline_codec_release_orc.csv`); external-consumer CI step. Vendored third-party sources were removed once pure Nim became the default and libdeflate became a system opt-in. |
| 0 real-corpus (plan v3) | Done | Deterministic >= 8 MB corpus builder (`benchmarks/make_corpus.nim`, output gitignored under `benchmarks/corpus/`) and corrected real-corpus benchmark (`benchmarks/bench_real_corpus.nim`, median 9, per-file/per-class geo mean, joint time+size gate): libdeflate reference uses exact-size + preallocated output (`decompressInto`), packit uses `inflateInto` with known `maxOut`. Added `benchmarks/bench_inflate_direct.nim` (direct inflate reference), `benchmarks/bench_inflate_stream_corpus.nim` (InflateStream over real corpus), `benchmarks/profile.sh` (callgrind). Property test `tests/test_limited_lengths_property.nim`. Synthetic benches remain stress-only. |
| A initial fast inflate (superseded) | Superseded by fast2/A1/A2 | `inflate_fast.nim` was the initial fast core; its earlier real-corpus baseline (~2.9x vs libdeflate) is superseded by fast2/A1/A2 below. `inflate_fast.nim` and the reference decoder remain fallback/oracle. |
| A fast2 (plan v3.1 T1 1a-1d, A1 integrated) | Whole-buffer known-size path integrated and validated; 1.6x milestone met, 1.2x meta not declared per class/ARM; incremental/sink covered by A2 | `src/packit/codecs/inflate_fast2.nim` (`inflateFast2`/`inflateFast2Into`, known output size) wired into `inflateInto(input,dst,maxOut,expectedSize)` and `DeflateCodec.decompress/decompressInto` when `opts.expectedSize > 0`; reference decoder remains fallback/oracle; tables are per-call/gcsafe. Core: zero-padded input, 64-bit LSB reader, reusable tables, entries with extra-bit counts + flags, libdeflate-style fast loop (preloaded litlen, 3 fast literals/refill), unrolled match copies, doubling table fill, local checks pragma with explicit Packit validations. Integrated real-corpus bench `bench_inflate_fast2`/`bench_inflate_direct`/`bench_real_corpus` (median 9, release/ORC, exact-size preallocated both sides; zippy reference included, 2026-12-18): overall geo mean dec 1.13/1.14/1.13x (L1/L6/L9), per-class 1.02-1.19x integrated (direct 1.03-1.20x, text L6 at 1.20x boundary, so 1.2x meta not declared per class/ARM); direct bench 1.15-1.28x at L6. Callgrind text 8.73 Ir/B (0.066 Bcm/B) vs libdeflate 7.08/0.062; binary 13.87/0.126 vs 10.74/0.116. Memory (text L6 VmHWM): 12,100 KB vs baseline 10,516 / libdeflate 10,528 / zippy 26,960. Validation: `tests/test_inflate_fast2.nim` (ORC+ARC, release/checks-enabled, default pure), full `nimble test` ORC, ARC decoder suites, integrated differential fuzz vs libdeflate/reference (valid, truncations, 4000 mutations, 3000 junk) in release/debug; CI runs the test in the default pure mode and with the libdeflate backend. Current snapshot in `PERFORMANCE.md`, history in `PERFORMANCE_HISTORY.md`. |
| A2 incremental inflate_fast2 integration | Done on x86_64; ARM/thresholds pending | New persistent resumable exact core `src/packit/codecs/inflate_state.nim` reusing fast2 tables/builder/entry encoding/match copy: exact chunk-aware 64-bit reader (real-bit refill; NeedInput suspend vs malformed PackitError), persistent `pos`/`buf`/`cnt` + reusable `Fast2Tables` + one contiguous 32 KiB history/pending window with amortized sink flush, symbol-boundary snapshot/resume (no whole-block re-decode, no per-block full input copy, no input pointer retained across calls), stored/fixed/dynamic + BFINAL/stream-end, unknown-size growable output. Wired into `InflateStream`, `inflateToSinkConsumed` and unknown-size `inflateInto`; gzip/zlib stream+sink and ZIP extraction flow through those. Known-size `inflateFast2Into` (A1) is untouched; `inflate_fast.nim` + reference remain fallback/oracle. New `tests/test_inflate_incremental.nim`: 1-byte/odd chunks, two-feed resume after every byte cut, prefix-only truncation, bit/block-type transitions, history/matches across flush boundaries, empty/final blocks, output limits, mutation/junk differential vs reference; full `nimble test` ORC and ARC key decoder/stream/fuzz suites green. Committed `bench_inflate_stream_corpus.nim` (64 KiB chunks, median 9, release/ORC, vs libdeflate): InflateStream geo ratio 6.60x -> 4.79x after the persistent core; after the `fastSymbols` path (whole-symbol decode while >= 8 real input bytes remain, symbol-boundary snapshot fallback) it is **2.13x** on this machine (text 2.41x, already.gz 1.86x, binary 1.93x, data.csv 2.11x, data.json 2.37x, sources.tar 2.18x). 1-byte/4 KiB/whole-input feeds improve much more (block rollback and per-block copy removed; covered by the new tests). Known-size fast2 stays ~1.13-1.15x vs libdeflate (no A1 regression). ARM and final A per-class/meta thresholds still pending. |
| Security: declared-size hardening | Done | Validate configured limits and DEFLATE max expansion (1032x + slack) before allocating in libdeflate/pure/fast2/zippy; exact buffers use `newSeqUninit`; zstd forged content size checked/streamed; tar sparse/segment and zip ratio-overflow guards; tests include forged 2.5 GB central-directory entry (sequential, codec-level, parallel) and forged zstd header. Gzip ISIZE is not used for preallocation. |
| B output size | Done on x86_64 real corpus | Rewritten `deflate_dyn.nim` on top of `deflate_huff`/`deflate_mf`/`deflate_enc` (fastest/greedy/lazy/lazy2, hash chains + row hash, exact stored/fixed/dynamic, length-limited Huffman): output is byte-identical to libdeflate over all 54 real-corpus file/level cells, size geo mean 1.000x (L1/L6/L9). ARM repetition pending. |
| C speed | Met on x86_64 real corpus | Rewritten encoder (2026-12-18, release/ORC, median 9): overall comp time geo mean **1.10x / 1.12x / 1.13x** (L1/L6/L9) with size **1.000x**; per-class time 1.06x-1.21x (max already.gz L1). Every class/level passes the joint gate on this machine. ARM repetition pending. |
| D CRC32 | Met on x86_64 real corpus | `crc32_fast.nim`: PCLMULQDQ/SSE4.1 plus VPCLMULQDQ/AVX2 (256-bit) and VPCLMULQDQ/AVX-512VL (512-bit) kernels with runtime detection, and slicing-by-8 fallback; `crc32`/`crc32Update` use it in the default pure build too. 2026-12-18: real corpus 9.6 MB 0.346 vs 0.300 ms (**1.15x**), 16 MiB 0.692 vs 0.650 ms (**1.07x**); <=1.2x met on these runs (SSE-only was 1.49x), ARM pending. |
| E AES | Done (declared `nimcrypto` dependency, no compile flag) | `zip_aes.nim` uses pure-Nim `nimcrypto` 0.7.3 (AES, SHA-1, HMAC, PBKDF2), declared in `packit.nimble`; no OpenSSL. WinZip AES is available in the default build without a compile-time flag. Interop checked with 7-Zip both ways (AES-256, deflate + store; 7-Zip fixtures committed under `tests/data/zip_aes/`); wrong password and tampering raise `PackitAuthError`. Tests green release/ORC, ARC, pure/ORC. Throughput ~23-25 MB/s (bitsliced constant-time AES, one block per call), far below AES-NI/OpenSSL; AES-128/192 verified only by roundtrip, no external fixture. |
| E zstd | Own codec integrated (default for `ccZstd`); thresholds not fully met | Decision: own pure-Nim zstd codec (plan in `ZSTD_PLAN.md`), zimstd not adopted (its encoder is 1.3x-9.7x larger than libzstd). Re-measured 2026-12-18 against the system Linux libzstd 1.5.7 build (faster than the earlier Windows DLL): decoder `zstd_{common,fse,huf,seqtab,block,dec}.nim` geo mean 1.46x-1.49x at L1/3/5/9 (1.48x overall), single cells 1.02x-1.68x (not met; earlier Windows run was 1.12x-1.16x). Encoder `zstd_{fse_enc,huf_enc,seqstore,seq_enc,mf,enc}.nim`: 54 cells, time geo mean **1.201x**, size geo mean **1.0058x**; per-level geo L1/L2 1.49x; above threshold `already.gz` L1/L2 time (3.05x/3.18x), `binary.bin` L1/L3/L4 (1.33x-1.37x), `data.csv` L1/L2 (1.43x/1.36x), `data.json` L1/L2 size (1.023x/1.022x). `zstd_pure.nim` wires both into the `Codec` interface and ZIP method 93 (interop with Python 3.14 `zipfile`); `-d:packitZstd` still selects the libzstd FFI codec. Tests: `tests/test_zstd{,_dec,_enc}.nim` (libzstd oracle via runtime `dynlib` `PACKIT_LIBZSTD`, skipped when absent) green release/ORC, ARC, default pure build. Stream methods still buffer whole inputs (Z4); ARM unverified; `.tar.zst` not implemented. |
| XZ | Pure-Nim XZ implemented (stream/filters/checks/LZMA2); X0-X6 done on x86_64, X7 ARM pending | Plan/status in `XZ_PLAN.md`. Own modules: `crc64_fast.nim`, `crc64.nim`, `sha256_fast.nim`, `sha256.nim`, `xz_{varint,common,format,input,filters,dec,enc,index}.nim`, `lzma_{common,range,dict,dec,enc,mf,delta,bcj,alone}.nim`, `lzma2_{dec,enc}.nim`, `containers/{xz,lzma}.nim`. Stream header/footer/block/index, concatenated streams + 4-byte padding, None/CRC32/CRC64/SHA-256, Delta + all 8 BCJ filters with start offsets/streaming tails, levels 0-9, multi-block, memory/stream/sink APIs, output/memory/ratio limits and public `xzStreamInfo` block/index metadata parsing (`xz_index.nim`). Standalone `.lzma` (LZMA_Alone): 13-byte header with properties/dictionary/size, known-size and unknown-size/end-marker streams, bounded-chunk streaming writer and stream/sink decoder, memory/`Stream` overloads and limits. `.tar.xz` streaming writer in `tar.nim` (`newTarXzFileWriter` feeds `XzStreamWriter` incrementally; `openTarXzBytes`/`openTarXzFile` readers). ZIP methods 14/95 explicitly unsupported with `PackitUnsupportedError` on read. Fixtures under `tests/data/xz/` (main xz CLI cases) and `tests/data/lzma/` (xz `--format=lzma`); suites `tests/test_xz_{checks,checks_hw,format,filters,decoder,encoder,parallel,index,robustness}.nim`, `tests/test_tar.nim` and `tests/test_lzma.nim` cover metadata validation, malformed/truncated/mutation fuzz, differential `xz` CLI validation and optional `xz` CLI interop; fixtures provenance in `tests/data/xz/README.md`; `benchmarks/bench_xz.nim` records the reproducible pure baseline and `bench_xz_checks.nim` + `bench_xz_checks_ref.py` the CRC64/SHA-256 comparison. X0 baseline (`3255724`), X1 fast decoder (`f1d4906`), X2 optimal encoder (`c39aeb1`; BT4 optimal parser, L1 lazy parser; 2026-12-30 gate comp time 1.37/1.43/1.09x, size 1.019/1.017/1.017x, dec time 1.31/1.40/1.27x at L1/L6/L9), X3 opt-in parallel blocks (`xz_parallel*.nim`, `bench_xz_parallel.nim`, `test_xz_parallel.nim`; 2026-12-30 4 physical cores, 32 MiB / 8 MiB blocks, median 7 runs: encode 2.98/3.32/3.08x, decode 3.69/3.70/3.62x at L1/L6/L9, bytes identical to sequential; L1 encode 2.93-3.36x under host multi-core clock scaling), X4 checksum acceleration (`crc64_fast.nim`, `sha256_fast.nim`; 2026-12-30 release/ORC real corpus median 9 runs: CRC64 0.965x vs liblzma `lzma_crc64` from 6.945x scalar, SHA-256 0.998x vs `hashlib` from 8.493x scalar; `test_xz_checks_hw.nim` differential oracle suite green ORC/ARC/debug/release + clang) and X5 integrations (2026-12-31 streaming `.tar.xz` 32 MiB entry `VmHWM` 24,248 KB vs 186,804 KB buffered, byte-identical; `xzStreamInfo` index/metadata API with truncation/CRC/padding/record fuzz; ZIP 14/95 explicit unsupported) and X6 robustness/fixtures (bidirectional `xz` CLI differential checks, deterministic mutation/truncation fuzz, recent-xz RISC-V and unsupported Check ID/filter fixtures, forged-index/limit regressions across memory/`Stream`/sink; `test_xz_robustness` probes `xz --riscv` and skips only RISC-V CLI cases on older XZ Utils such as 5.4.5) are done on x86_64. A 2027-01-01 output-preserving L1 follow-up (`hcFindBest`/`hcInsertRange`/`matchLensForReps`, bulk appends, inlined range-coder ops under documented checks-off proofs) kept compressed bytes identical to X2 and measured comp time geo **1.11x** (repeats 1.05-1.06x), size **1.020x**, dec time **1.25x** at L1 (full L1/L6/L9 gate OK; callgrind compression Ir -18.0% binary / -22.9% text); full ORC `nimble test`, ARC key suites and threaded XZ parallel tests green. Remaining X7 ARM (no ARM host available). |

### Next steps (planned)

1. **Task A/B/C/D on x86_64 (next: ARM repetition):** tasks A1/A2 (known-size fast2 and persistent incremental `inflate_state` with `fastSymbols`), B/C (rewritten deflate encoder: byte-identical output, time geo 1.10/1.12/1.13x) and D (PCLMULQDQ/SSE4.1 + VPCLMULQDQ/AVX2 + VPCLMULQDQ/AVX-512VL CRC: 1.15x real corpus / 1.07x 16 MiB on this host) meet their thresholds on this machine except the 1.2x decoder boundary (text L6 1.19-1.20x). Remaining: repeat A/B/C/D figures on ARM before declaring thresholds met. `inflate_fast.nim` and the reference decoder stay as fallback/oracle.
2. **Task E:** AES done. Own zstd codec integrated; remaining: close the cells above threshold on the current Linux libzstd reference (`already.gz` L1/L2, `binary.bin` L1/L3/L4, `data.csv` L1/L2 time; `data.json` L1/L2 size; decoder 1.46-1.49x), constant-memory streaming (Z4), `.tar.zst`, ARM figures.
3. **XZ follow-ups:** pure-Nim XZ format/encoder/decoder, standalone `.lzma` (LZMA_Alone) API, streaming `.tar.xz` writer and block-index metadata API (`xzStreamInfo`) are complete and tested; X0-X6 (liblzma baseline, fast decoder, optimal encoder gate, opt-in parallel block encode/decode, CLMUL CRC64 + SHA-NI SHA-256 with CRC64 <=1.3x met at 0.965x, integrations/ZIP decision, robustness/fixtures/differential fuzz) are done on x86_64. Remaining: X7 ARM (no ARM host available; see `XZ_PLAN.md`). Keep `nimble test` green and rerun the XZ/checksum benchmarks before/after performance changes.

### Workflow notes (agent sessions)

- Project text (code comments, markdown docs, commit messages) is written in **English**; conversation with the user may be in Spanish.
- `PERFORMANCE.md` is the concise current real-corpus snapshot (packit vs libdeflate, zippy, miniz_oxide, zip2); historical detail/methodology/evolution lives in `PERFORMANCE_HISTORY.md`. Synthetic micro-benchmarks are history/stress only, not current comparisons. The optional Rust `miniz_oxide` reference helper lives in `benchmarks/miniz_oxide_ref/` (build with `cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml`; `target/` is gitignored).
- Do not commit build artifacts (`.gitignore` already covers compiled test/bench binaries). `.commandcode/` is local session state and is never committed.
- Commit only validated states: `nimble test` green (ORC) and the ARC key suites green.

Do not claim unsupported features as implemented. When adding a feature, convert relevant fixtures from "expected error" to "correct behavior" with tests.

---

## Architecture Principles
1. **Strict Separation Between Container and Codec:**
   - A **Codec** compresses or decompresses bytes/streams according to an algorithm and configuration (`level`, etc.).
   - A **Container** manages entries (paths/names, sizes, timestamps/attributes, `CRC32`, flags, directories), headers/indices, and reading/writing entry payloads.
   - Never mix `.zip`-specific header logic inside a codec, and never couple a container to a single concrete compression implementation.

2. **Dual I/O Support (Buffers and Streams):**
   - Maintain clear APIs for both in-memory buffers (`string` / `seq[byte]`) and incremental chunked reading/writing (*streams*), avoiding unnecessary copies on hot paths.

3. **Modular Backends (pure-Nim default, libdeflate opt-in):**
   - The default deflate backend is the **pure-Nim codec** (`deflate.nim`),
     needing no C library or system package.
   - System libdeflate is opt-in with `-d:packitLibdeflate` (legacy alias
     `-d:packitLibdeflateSystem`): it links `-ldeflate`/`libdeflate.lib`
     and requires the system headers/library.
   - Zippy is selected with `-d:packitZippyDeflate` (+ zippy on the path);
     `-d:packitPure` is accepted as a legacy no-op. Precedence when several
     flags are given: libdeflate > zippy > pure. Selection lives in
     `registry.makeCodec`; containers/codecs stay decoupled.
   - Isolate external adapters or bindings (C/Rust/system CLI tools) behind submodules or compile-time flags (`-d:...`), never as hidden requirements in the core library.
   - External pure-Nim dependencies are allowed only when declared explicitly (e.g. `.nimble`) and kept behind clear module boundaries; default-backend policy changes must be documented.

4. **Modularity and File Size:**
   - Keep modules cohesive and focused (ideally around **400–600 lines** per file where practical; split modules early rather than creating large monolithic files that are difficult to audit and test).

5. **Performance and Safety Discipline:**
   - No performance PR without before/after measurements.
   - Codec changes must round-trip against other implementations (e.g. zippy/Python zlib) in both directions.
   - Do not weaken path/symlink/limit safety checks for speed; add regression tests for security edge cases.
   - Fuzz ZIP parser/inflate paths for malformed inputs.

---

## Directory Structure
```text
src/
├── packit.nim                 # Public facade and re-exports
└── packit/
    ├── errors.nim, types.nim, io.nim, names.nim, fsutil.nim, cp437.nim
    ├── codecs/
    │   ├── codec_base.nim, registry.nim, store.nim
    │   ├── deflate*.nim, inflate*.nim, libdeflate_deflate.nim,
    │   │   zippy_deflate.nim, crc32_fast.nim
    │   ├── zstd_*.nim
    │   └── xz_*.nim, lzma*.nim, crc64*.nim, sha256*.nim
    ├── containers/
    │   ├── container_base.nim
    │   ├── zip*.nim, zip_aes.nim, zip_crypto.nim, zip_parallel.nim,
    │   │   zip_ranges.nim
    │   ├── tar.nim, gzip.nim, zlib.nim, xz.nim
    │   └── ...
    └── backends/pure_nim.nim
tests/
├── data/                      # Fixtures (xz, zstd, zip_aes, zip2, metadata, ...)
├── helpers/
└── test_*.nim
benchmarks/
└── bench_*.nim                # Reproducible benchmarks (CSV/median)
```
