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

Do not claim unsupported features as implemented. When adding a feature, convert relevant fixtures from "expected error" to "correct behavior" with tests.

---

## Architecture Principles
1. **Strict Separation Between Container and Codec:**
   - A **Codec** compresses or decompresses bytes/streams according to an algorithm and configuration (`level`, etc.).
   - A **Container** manages entries (paths/names, sizes, timestamps/attributes, `CRC32`, flags, directories), headers/indices, and reading/writing entry payloads.
   - Never mix `.zip`-specific header logic inside a codec, and never couple a container to a single concrete compression implementation.

2. **Dual I/O Support (Buffers and Streams):**
   - Maintain clear APIs for both in-memory buffers (`string` / `seq[byte]`) and incremental chunked reading/writing (*streams*), avoiding unnecessary copies on hot paths.

3. **Modular Backends (vendored libdeflate default):**
   - Default deflate backend is **libdeflate 1.26 vendored** under
     `third_party/libdeflate/` and compiled statically (`{.compile.}`),
     so no system package is required. `-d:packitLibdeflateSystem`
     links the system `-ldeflate` instead.
   - Pure-Nim core remains first-class via explicit opt-in:
     `-d:packitPure` (pure deflate; add `-d:packitZippyDeflate`
     + zippy on the path for zippy). Selection lives in
     `registry.makeCodec`; containers/codecs stay decoupled.
   - Isolate external adapters or bindings (C/Rust/system CLI tools) behind submodules or compile-time flags (`-d:...`), never as hidden requirements in the core library.
   - External pure-Nim dependencies are allowed only when declared explicitly (e.g. `.nimble`) and kept behind clear module boundaries; default-backend policy changes must be documented (see `third_party/libdeflate/VENDORED.md`).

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
