# AGENTS.md

## Project Purpose
This repository defines a **Nim** library designed to provide a unified interface for working with **archive containers** (`.zip`, and in later phases `.tar`, `.7z`, and single-stream wrappers) and **compression algorithms** (`store`, `deflate`, and in later phases `zstd`, `lzma`, `lz4`, etc.).

**Current Scope (Phase 1 - MVP):**
- Full functional support in this phase focuses on the **`.zip`** container and the **`store` (0)** and **`deflate` (8)** compression methods.
- Architecture, types, interfaces, and directory layout must already be designed for multi-container and multi-algorithm extensibility, **without** implementing full support for other containers or algorithms unless explicitly requested.

---

## Architecture Principles
1. **Strict Separation Between Container and Codec:**
   - A **Codec** compresses or decompresses bytes/streams according to an algorithm and configuration (`level`, etc.).
   - A **Container** manages entries (paths/names, sizes, timestamps/attributes, `CRC32`, flags, directories), headers/indices, and reading/writing entry payloads.
   - Never mix `.zip`-specific header logic inside a codec, and never couple a container to a single concrete compression implementation.

2. **Dual I/O Support (Buffers and Streams):**
   - Maintain clear APIs for both in-memory buffers (`string` / `seq[byte]`) and incremental chunked reading/writing (*streams*), avoiding unnecessary copies on hot paths.

3. **Pure Nim by Default, Modular Backends:**
   - Prioritize a clean, compilable pure-Nim core compatible with **ARC/ORC**.
   - Isolate external adapters or bindings (C/Rust/system CLI tools) behind submodules or compile-time flags (`-d:...`), never as hidden requirements in the core library.

4. **Modularity and File Size:**
   - Keep modules cohesive and focused (ideally around **400–600 lines** per file where practical; split modules early rather than creating large monolithic files that are difficult to audit and test).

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
    │   └── deflate.nim        # DEFLATE / ZLIB / GZIP (initial support for ZIP)
    ├── containers/
    │   ├── container_base.nim # Common container interface
    │   └── zip.nim            # .zip container (reading, listing, extraction, creation)
    └── backends/
        └── pure_nim.nim       # Base pure-Nim implementation
tests/
├── test_zip_roundtrip.nim     # Compression, extraction, and CRC32/integrity verification
├── test_zip_edge_cases.nim    # Empty files, directories, paths, levels, corrupt inputs
└── test_limits.nim            # Size limits / protection against decompression bombs
benchmarks/
└── bench_zip.nim              # Reproducible benchmarks by level, size, and entry count
