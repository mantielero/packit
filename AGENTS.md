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

### Progress (2026-12-15)

| Task | State | Evidence |
|---|---|---|
| 0 base | Done | `third_party` moved to `src/packit/third_party`; source-relative `{.compile.}` paths (consumer compile from an empty dir verified); fixed median/CSV codec baseline (`benchmarks/bench_codec_baseline.nim` + `baseline_codec_release_orc.csv`); external-consumer CI step. |
| 0 real-corpus (plan v2) | Done | Deterministic >= 8 MB corpus builder (`benchmarks/make_corpus.nim`, output gitignored under `benchmarks/corpus/`) and real-corpus compression benchmark with gate/CSV (`benchmarks/bench_real_corpus.nim`, median of 7, per-file+aggregate, libdeflate roundtrip check). Synthetic benches remain stress-only. |
| A decompressor | Done on x86_64 (ARM pending) | `inflate_fast.nim` fast core used by whole-buffer and incremental paths. `InflateStream` uses a persistent `FastBlockState` (bit cursor + shared window) with snapshot/rollback per complete block; measured ~1.0-1.1x libdeflate (1 MiB text, release median 5), down from 5.02x. Real-corpus decompression (Task 1 baseline, median 7): 1.84x/2.09x/2.01x aggregate, improved to ~1.53x/1.67x/1.63x after margin-guarded literal stores and an inlined match-copy fast path (noisy, ~1.5-1.7x across runs); <=1.2x not met. ARM repetition pending. |
| B output size | Done on synthetic corpus | `deflate_dyn.nim`: limited-length Huffman (package-merge) + exact stored/fixed/dynamic choice; measured max 1.005x libdeflate at levels 1/6/9. Real-corpus size currently 1.033/1.029/1.034 (L1/L6/L9) — over the 1.02x final threshold. |
| C speed | Partial (real-corpus baseline) | Task 2.1 applied: O(1) len/dist code tables, 32-bit bit-writer flush, `int32` match tables, packed `uint64` token (dist stored as dist-1). Real corpus aggregate (release/ORC, median 7): 2.49x/1.48x/0.68x time and 1.033/1.029/1.034 size (L1/L6/L9) vs libdeflate; was 3.57x/1.90x/0.88x. L6 meets the T2 intermediate time target (<=2.5x); final section-6 thresholds not met. |
| D CRC32 | Partial | `crc32_fast.nim`: own PCLMULQDQ/SSE4.1 folding CRC with runtime detection + slicing-by-8 fallback; `crc32`/`crc32Update` use it (also with `-d:packitPure`). Measured 1.49x libdeflate on 16 MiB (was 12.2x); <=1.2x not met, not lowered. |
| E AES/zstd | Pending | Not started. |

### Next steps (planned)

1. **Task A (next):** reuse the fast core inside the incremental `InflateStream` while preserving its per-block snapshot/rollback contract (resume only at complete block boundaries), then re-run the differential suite and ARM repetition before closing A.
2. **Task C (later):** cost-aware lazy matching with real per-block code prices, and a segment-aware tokenizer that shares state correctly (the naive 16 KiB segmentation measured worse and was reverted).
3. **Task D (later):** AVX2/VPCLMULQDQ variant for CRC32 to reach ≤1.2×; then retire libdeflate once A–C are closed.
4. **Task E:** AES via nimcrypto; evaluate zimstd for zstd.

### Workflow notes (agent sessions)

- Project text (code comments, markdown docs, commit messages) is written in **English**; conversation with the user may be in Spanish.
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
