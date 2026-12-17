# AGENTS.md

## Project Purpose
This repository defines a **Nim** library designed to provide a unified interface for working with **archive containers** (`.zip`, and in later phases `.tar`, `.7z`, and single-stream wrappers) and **compression algorithms** (`store`, `deflate`, and in later phases `zstd`, `lzma`, `lz4`, etc.).

## Roadmap / Scope
**Current implemented baseline (ZIP MVP):**
- `.zip` container with `store` (0) and `deflate` (8).
- Read/list/extract/create, CRC32 verification, path-safety checks, ZIP64 read support, lazy file-backed reads.

**Planned phases (priority order):**
1. **Phase 0 (foundation):** `packit.nimble` packaging, CI (Linux/Windows/macOS, ARC/ORC), reproducible benchmarks (median/CSV, varied corpus).
2. **Phase 1 (correctness + cheap perf):** fix known ZIP correctness issues, add name index, faster CRC32/SIMD path, reduce copies, make deflate backend selectable (`zippy` backend optional; decision on default backend is explicit, not hidden).
3. **Phase 2 (architecture + streaming + ZIP64):** split ZIP module, unify parser/reader, streaming read/write APIs, ZIP64 write, constant-memory large-file handling.
4. **Phase 3 (compatibility):** metadata/timestamps/attrs/CP437, append/raw-copy, gzip/zlib/tar.gz, encryption (AES/ZipCrypto via vetted crypto libs), zstd, symlinks.
5. **Phase 4 (performance beyond baseline):** parallel per-entry compress/extract, optional C backend (`libdeflate`), own-deflate work only when justified.

## Work plan (current)
This plan supersedes the previous policy wherever they conflict (including the vendored backend being the default).

1. **Goal:** own DEFLATE and CRC32 codecs in Nim, with speed and output size close to libdeflate. No linked or compiled C library (compiler intrinsics, system calls and Nim dependencies declared in `packit.nimble` are allowed). Do not use zippy as a default/intermediate backend (reference in benchmarks only).
2. **Transition:** libdeflate stays the default backend until the own codec meets the defined thresholds (decompression <= 1.2x, compression <= 1.3x, size <= 1.02x, CRC32 <= 1.2x vs libdeflate; same conditions). libdeflate remains only in CI tests/benchmarks once retired.
3. **Tasks in order:** Task 0 base (source-relative `{.compile.}` paths, `third_party` inside `src`, external-consumer CI, fixed median/CSV benchmark, docs); Task A own decompressor; Task B output size; Task C compression speed; Task D own CRC32 and libdeflate removal; Task E AES (nimcrypto) and zstd (evaluate zimstd), independent.
4. **Rules:** one commit/PR per step with `nimble test` green (ARC/ORC); no performance change without before/after figures; publish with `-d:release` (danger as reference only) and repeat on ARM before declaring a threshold met; input data is untrusted (packit errors, not `doAssert`/compiler checks); never relax size limits or path/symlink validation; do not hand-roll crypto; do not lower thresholds.

### Progress (2026-12-17)

| Task | State | Evidence |
|---|---|---|
| 0 base | Done | `third_party` moved to `src/packit/third_party`; source-relative `{.compile.}` paths (consumer compile from an empty dir verified); fixed median/CSV codec baseline (`benchmarks/bench_codec_baseline.nim` + `baseline_codec_release_orc.csv`); external-consumer CI step. |
| 0 real-corpus (plan v3) | Done | Deterministic >= 8 MB corpus builder (`benchmarks/make_corpus.nim`, output gitignored under `benchmarks/corpus/`) and corrected real-corpus benchmark (`benchmarks/bench_real_corpus.nim`, median 9, per-file/per-class geo mean, joint time+size gate): libdeflate reference uses exact-size + preallocated output (`decompressInto`), packit uses `inflateInto` with known `maxOut`. Added `benchmarks/bench_inflate_direct.nim` (direct inflate reference), `benchmarks/bench_inflate_stream_corpus.nim` (InflateStream over real corpus), `benchmarks/profile.sh` (callgrind). Property test `tests/test_limited_lengths_property.nim`. Synthetic benches remain stress-only. |
| A decompressor | Not met (real data) | `inflate_fast.nim` fast core used by whole-buffer and incremental paths; `inflateInto`/`inflateFastInto` added (caller-preallocated). Plan-v3 direct measurement (exact-size, preallocated, both sides, 2026-12-17): `text.nim.md` 3.39x, `binary.bin` 2.99x, `data.json` 3.41x, `sources.tar` 3.60x vs libdeflate; real-corpus geo mean dec 2.94x/2.91x/2.81x (L1/L6/L9). `InflateStream` real-corpus: 1.56x (already.gz) up to 10.60x (text.nim.md). Previous ~1.0-1.1x/<=1.2x claim was based on synthetic/mis-measured reference and is superseded. Fixed: `inflateFastBlock` applied `maxOut` to total window length (incl. history) instead of new output bytes. Task 1 structural decode pass still required. |
| A fast2 (plan v3.1 T1 1a-1d, A1 integrated) | Whole-buffer known-size path integrated and validated; 1.6x milestone met, 1.2x not declared per class; incremental pending | `src/packit/codecs/inflate_fast2.nim` (`inflateFast2`/`inflateFast2Into`, known output size) wired into `inflateInto(input,dst,maxOut,expectedSize)` and `DeflateCodec.decompress/decompressInto` when `opts.expectedSize > 0`; reference decoder remains fallback/oracle; tables are per-call/gcsafe. Core: zero-padded input, 64-bit LSB reader, reusable tables, entries with extra-bit counts + flags, libdeflate-style fast loop (preloaded litlen, 3 fast literals/refill), unrolled match copies, doubling table fill, local checks pragma with explicit Packit validations. Integrated real-corpus bench `bench_inflate_fast2`/`bench_inflate_direct`/`bench_real_corpus` (median 9, release/ORC, exact-size preallocated both sides; zippy reference included): overall geo mean dec 1.12/1.14/1.15x (L1/L6/L9), per-class 1.02-1.23x (one `tar L9` cell 1.23x, so 1.2x meta not declared per class); direct bench 1.15-1.16x (was 3.06-3.82x); old real-corpus overall 2.94/2.91/2.81x. Callgrind text 8.73 Ir/B (0.066 Bcm/B) vs libdeflate 7.08/0.062; binary 13.87/0.126 vs 10.74/0.116. Memory (text L6 VmHWM): 11,976 KB vs baseline 10,224 / libdeflate 10,360 / zippy 20,484. Validation: `tests/test_inflate_fast2.nim` (ORC+ARC, release/checks-enabled, pure mode), full `nimble test` ORC, ARC decoder suites, integrated differential fuzz vs libdeflate/reference (valid, truncations, 4000 mutations, 3000 junk) in release/debug; CI runs the test and a `-d:packitPure` pass. Incremental `InflateStream`/sink/unknown-size still on `inflate_fast.nim`; ARM and incremental-flow figures pending. Current snapshot in `PERFORMANCE.md`, history in `PERFORMANCE_HISTORY.md`. |
| A2 incremental inflate_fast2 integration | Done on x86_64; ARM/thresholds pending | New persistent resumable exact core `src/packit/codecs/inflate_state.nim` reusing fast2 tables/builder/entry encoding/match copy: exact chunk-aware 64-bit reader (real-bit refill; NeedInput suspend vs malformed PackitError), persistent `pos`/`buf`/`cnt` + reusable `Fast2Tables` + one contiguous 32 KiB history/pending window with amortized sink flush, symbol-boundary snapshot/resume (no whole-block re-decode, no per-block full input copy, no input pointer retained across calls), stored/fixed/dynamic + BFINAL/stream-end, unknown-size growable output. Wired into `InflateStream`, `inflateToSinkConsumed` and unknown-size `inflateInto`; gzip/zlib stream+sink and ZIP extraction flow through those. Known-size `inflateFast2Into` (A1) is untouched; `inflate_fast.nim` + reference remain fallback/oracle. New `tests/test_inflate_incremental.nim`: 1-byte/odd chunks, two-feed resume after every byte cut, prefix-only truncation, bit/block-type transitions, history/matches across flush boundaries, empty/final blocks, output limits, mutation/junk differential vs reference; full `nimble test` ORC and ARC key decoder/stream/fuzz suites green. Committed `bench_inflate_stream_corpus.nim` (64 KiB chunks, median 9, release/ORC, vs libdeflate, before/after same script/machine): InflateStream geo ratio 6.60x -> 4.79x; per file before->after: text 10.72x->5.17x (49.8->24.1 ms), already.gz 6.35x->5.08x, binary 5.88x->4.28x, data.csv 5.40x->4.63x, data.json 6.18x->4.97x, sources.tar 6.21x->4.68x; 1-byte/4 KiB/whole-input feeds improve much more (block rollback and per-block copy removed; covered by the new tests). Known-size fast2 stays ~1.12-1.15x vs libdeflate (no A1 regression). ARM and final A per-class/meta thresholds still pending. |
| Security: declared-size hardening | Done | Validate configured limits and DEFLATE max expansion (1032x + slack) before allocating in libdeflate/pure/fast2/zippy; exact buffers use `newSeqUninit`; zstd forged content size checked/streamed; tar sparse/segment and zip ratio-overflow guards; tests include forged 2.5 GB central-directory entry (sequential, codec-level, parallel) and forged zstd header. Gzip ISIZE is not used for preallocation. |
| B output size | Done on synthetic corpus; not met on real corpus | `deflate_dyn.nim`: limited-length Huffman (package-merge) + exact stored/fixed/dynamic choice; synthetic max 1.005x libdeflate (L1/6/9). Real-corpus v3 size geo mean 1.040/1.046/1.060 (L1/L6/L9), over 1.02x on real classes. |
| C speed | Partial (real-corpus baseline) | Task 2.1 applied: O(1) len/dist code tables, 32-bit bit-writer flush, `int32` match tables, packed `uint64` token (dist stored as dist-1). Real corpus v3 (geo mean, release/ORC): comp 2.17x/1.15x/0.49x, size 1.040x/1.046x/1.060x (L1/L6/L9). L9 fast but larger (no real lazy/level scaling). Final section-7 thresholds not met. |
| D CRC32 | Partial | `crc32_fast.nim`: own PCLMULQDQ/SSE4.1 folding CRC with runtime detection + slicing-by-8 fallback; `crc32`/`crc32Update` use it (also with `-d:packitPure`). Measured 1.49x libdeflate on 16 MiB (was 12.2x); <=1.2x not met, not lowered. |
| E AES/zstd | Pending | Not started. |

### Next steps (planned)

1. **Task A2 incremental integration done on x86_64 (next: ARM + final A thresholds):** the persistent resumable `inflate_state.nim` core now drives `InflateStream`, `inflateToSinkConsumed` and unknown-size `inflateInto`, reusing the fast2 table core; committed `bench_inflate_stream_corpus` geo ratio improved 6.60x -> 4.79x (text 10.72x -> 5.17x), and known-size A1 is unchanged (~1.12-1.15x). Remaining: repeat A1/A2 figures on ARM; declare the 1.2x per-class/meta threshold only if actually met (one `tar L9` cell was 1.23x); then Task C. `inflate_fast.nim` and the reference decoder stay as fallback/oracle.
2. **Task C (later):** matchfinder (hash4 + chains/skip/nice per level) then lazy with real bit-cost and adaptive blocks (plan v3 Tasks 3-4).
3. **Task D (later):** AVX2/VPCLMULQDQ variant for CRC32 to reach ≤1.2×; then retire libdeflate once A–C are closed.
4. **Task E:** AES via nimcrypto; evaluate zimstd for zstd.

### Workflow notes (agent sessions)

- Project text (code comments, markdown docs, commit messages) is written in **English**; conversation with the user may be in Spanish.
- `PERFORMANCE.md` is the concise current real-corpus snapshot (packit vs libdeflate, zippy, zip2); historical detail/methodology/evolution lives in `PERFORMANCE_HISTORY.md`. Synthetic micro-benchmarks are history/stress only, not current comparisons.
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

3. **Modular Backends (vendored libdeflate default, transitional):**
   - Default deflate backend is **libdeflate 1.26 vendored** under
     `src/packit/third_party/libdeflate/` and compiled statically (`{.compile.}`),
     so no system package is required. `-d:packitLibdeflateSystem`
     links the system `-ldeflate` instead.
   - Pure-Nim core remains first-class via explicit opt-in:
     `-d:packitPure` (pure deflate; add `-d:packitZippyDeflate`
     + zippy on the path for zippy). Selection lives in
     `registry.makeCodec`; containers/codecs stay decoupled.
   - Isolate external adapters or bindings (C/Rust/system CLI tools) behind submodules or compile-time flags (`-d:...`), never as hidden requirements in the core library.
   - External pure-Nim dependencies are allowed only when declared explicitly (e.g. `.nimble`) and kept behind clear module boundaries; default-backend policy changes must be documented (see `src/packit/third_party/libdeflate/VENDORED.md`).

4. **Modularity and File Size:**
   - Keep modules cohesive and focused (ideally around **400–600 lines** per file where practical; split modules early rather than creating large monolithic files that are difficult to audit and test).

5. **Performance and Safety Discipline:**
   - No performance PR without before/after measurements.
   - Codec changes must round-trip against other implementations (e.g. zippy/Python zlib) in both directions.
   - Do not weaken path/symlink/limit safety checks for speed; add regression tests for security edge cases.
   - Fuzz ZIP parser/inflate paths for malformed inputs.

---

## Planned Directory Structure
```text
src/
├── packit.nim                 # Public facade and re-exports
└── packit/
    ├── errors.nim             # Custom error types and clear error messages
    ├── types.nim              # Enums (ContainerKind, CodecKind), EntryInfo, options
    ├── io.nim                 # Read/write abstractions and helpers
    ├── codecs/
    │   ├── codec_base.nim     # Common codec interfaces and contracts
    │   ├── store.nim          # Uncompressed method (Store)
    │   └── deflate.nim        # DEFLATE (pure Nim / adapters)
    ├── containers/
    │   ├── container_base.nim # Common container interface
    │   └── zip.nim            # ZIP container (to be split into zip/* as it grows)
    └── backends/
        └── pure_nim.nim       # Base pure-Nim implementation
tests/
├── data/                      # Fixtures by container/source
├── helpers/
└── test_*.nim
benchmarks/
└── bench_*.nim                # Reproducible benchmarks (CSV/median)
```
