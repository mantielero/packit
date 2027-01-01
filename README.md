# packit

[![CI](https://github.com/mantielero/packit/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mantielero/packit/actions/workflows/ci.yml)

`packit` is a Nim library for working with **archive containers** and **compression codecs** through a clean, modular API.

The project is designed around a strict separation of concerns:

- **Containers** know archive structure (entries, metadata, central directories, offsets, validation).
- **Codecs** know compression/decompression only (bytes in, bytes out).
- **I/O** is treated as a first-class concern so container/codec code can evolve toward low-copy, streaming-friendly performance.

The long-term goal is to support multiple container formats and compression algorithms (for example ZIP/TAR/7z and deflate/zstd/lzma/lz4) without coupling format logic to a specific codec implementation.

## Project goal

Build a fast, safe, and extensible Nim archive library that:

- supports both in-memory and file/stream workflows,
- scales from small archives to large archives,
- keeps container and codec implementations modular,
- provides clear errors and safe defaults (path validation, limits, integrity checks),
- makes performance work measurable (benchmarks before/after).

## Current status

`packit` is functional and tested on Linux, Windows and macOS (ORC and
ARC). Detailed roadmap progress is in `STATUS.md` and implementation
notes are in `AGENTS.md`.

| Phase | Status |
| --- | --- |
| 0. Foundation (packaging, CI, reproducible benchmarks) | Done |
| 1. Correctness + performance | Done on x86_64 (ARM repetition pending) |
| 2. Architecture, streaming, ZIP64 | Done |
| 3. Compatibility (metadata, gzip/tar, encryption, zstd) | Mostly done |
| 4. Parallelism / optional C backends | Done |

### Implemented

- **ZIP container (read/write)**
  - create, open from bytes/file, list, read and extract entries
  - file-backed open maps the archive read-only and reads payloads lazily
    from ranges (no whole-payload copies on open/extract)
  - ZIP64 read and write (large sizes/offsets, >65535 entries; 64-bit
    streaming data descriptors)
  - streaming read/extract (`readEntryTo`, `extractEntryTo`; `extractAll`
    copies stored entries in chunks), streaming write from a source stream
    (`addEntryFromStream`) and unknown-size entries
    (`startEntry`/`writeEntry`/`finishEntry`, data descriptors)
  - raw-copy entries between ZIPs without recompressing (`readEntryRaw`,
    `readEntryRawTo`, `addRawEntry`, `copyEntriesTo`)
  - append by safe rewrite (`newZipRewriteWriter`, `openZipRewriteWriter`,
    `appendToZipFile`, `appendZipFile`) and true in-place append by
    splicing at the central directory (`openZipAppendWriter`,
    `appendInPlace`; existing local entries preserved byte-for-byte, not
    crash-safe)
  - per-entry parallelism (`addEntriesParallel`, `readAllEntriesParallel`,
    `workers` option, `--threads:on`) with bounded in-flight memory
  - metadata: UTF-8 names, CP437 decoding for legacy names/comments,
    extended timestamps (0x5455), NTFS timestamps, Unix uid/gid,
    modification-time restoration, opt-in Unix permissions and symlinks
    on extraction, symlink writers
  - encryption: ZipCrypto (pure Nim, weak/interop-only) and WinZip AES
    (method 99, pure-Nim `nimcrypto` dependency declared in
    `packit.nimble`, available in the default build, no C library)
- **Compression methods**
  - `store` (no compression)
  - `deflate` — own pure-Nim encoder/decoder by default; opt in to
    system libdeflate with `-d:packitLibdeflate` (legacy alias
    `-d:packitLibdeflateSystem`), or zippy with `-d:packitZippyDeflate`
  - `zstd` — own pure-Nim codec, levels 1-9 (ZIP method 93);
    `-d:packitZstd` selects the system libzstd FFI backend instead
  - pure-Nim deflate internals: rewritten encoder (fastest/greedy/lazy/
    lazy2, exact stored/fixed/dynamic choice), known-size `inflate_fast2`,
    persistent resumable incremental `InflateStream`/sink/unknown-size
    core (`inflate_state` with `fastSymbols`), and own hardware CRC32
    kernels (PCLMULQDQ/SSE4.1, VPCLMULQDQ/AVX2, VPCLMULQDQ/AVX-512VL)
    with slicing-by-8 fallback
- **Single-stream wrappers**
  - gzip (`gzipCompress`/`gzipDecompress`), CRC32 + ISIZE verified,
    concatenated members supported
  - zlib (`zlibCompress`/`zlibDecompress`), Adler-32 verified
  - lzma (`lzmaCompress`/`lzmaDecompress`) standalone `.lzma`
    (LZMA_Alone) container with 13-byte headers, known-size and
    unknown-size/end-marker streams, memory/`Stream`/sink overloads
  - sink/stream helpers and incremental `Stream` overloads for
    compression/decompression
- **XZ stream (`.xz`, pure Nim)**
  - `xzCompress` / `xzCompressToStream` and `xzDecompress` /
    `xzDecompressToSink` / `xzDecompressToStream` (memory and `Stream`
    overloads)
  - `xzStreamInfo` parses validated stream/block/index/footer metadata
    (offsets, sizes, filters, checks, concatenation and padding) without
    decoding payloads
  - stream header/footer, multi-block encoding/decoding, index validation,
    concatenated streams and 4-byte stream padding
  - checks None, CRC32, CRC64 and SHA-256 (own incremental CRC64/SHA-256
    implementations with runtime x86_64 CLMUL/SHA-NI acceleration and
    portable fallback; `verifyChecks` can be disabled for inspection)
  - standalone LZMA_Alone `.lzma` streams share the same LZMA1 core, with
    configurable lc/lp/pb properties, known/unknown sizes and end markers
  - own pure-Nim LZMA/LZMA2 decoder and encoder with bounded chunk and
    dictionary memory; levels 0-9, configurable block/dictionary sizes and
    custom filter chains
  - Delta and BCJ filters (x86, PowerPC, IA64, ARM, ARMThumb, SPARC,
    ARM64, RISC-V) with start-offset properties and state across chunks
  - decompression output/memory/ratio limits, concatenation toggle and
    structured errors; unknown checks/filters raise `PackitUnsupportedError`
  - opt-in block parallelism via `XzOptions.workers` /
    `XzDecodeOptions.workers` (default 0 = sequential; requires
    `--threads:on`): whole-buffer and bounded-wave streaming compression plus
    memory-buffer decoding, byte-identical to sequential output
- **TAR container (read/write)**
  - uncompressed tar (`newTarWriter`, `openTarBytes`/`openTarFile`),
    tar.gz (`newTarGzFileWriter`, `openTarGzBytes`/`openTarGzFile`) and
    tar.xz (`newTarXzFileWriter` streams tar output incrementally into the
    XZ encoder with bounded memory; `openTarXzBytes`/`openTarXzFile`)
  - USTAR names plus GNU `L`/`K` long names and pax
    `path`/`linkpath`/`mtime`/`size` records
  - add files, directories and entries from memory, disk or streams;
    lazy payload reads from disk or memory
  - extraction with path-safety checks and mtime restoration; GNU sparse
    read and in-header sparse write
- **Deflate backends (explicit, documented in AGENTS.md)**
  - default: pure-Nim deflate (`src/packit/codecs/deflate.nim`), no C
    library or system package required
  - `-d:packitLibdeflate`: link system libdeflate (`-ldeflate` /
    `libdeflate.lib`; requires the system headers/library)
  - `-d:packitLibdeflateSystem`: legacy alias for the same system backend
  - `-d:packitZippyDeflate`: zippy backend (add zippy to the path)
  - `-d:packitPure`: legacy no-op (pure Nim is the default)

### Safety and robustness

- path traversal / absolute path / drive-prefix rejection for extraction
- symlink extraction policy: `reject` (default), `skip`, or `create`
  (absolute and escaping targets are rejected)
- opt-in Unix permission restoration (setuid/setgid/sticky bits never
  restored)
- decompression limits (per-entry / total / compression-ratio guards) and
  declared-size expansion checks before allocation
- explicit Packit errors for malformed/untrusted ZIP, TAR, gzip, zlib,
  zstd and XZ input (no compiler assertions on untrusted data);
  deterministic mutation/truncation fuzz tests
- explicit unsupported-method/format errors for unsupported ZIP features
  (including ZIP methods 14/95 LZMA/XZ, which remain top-level stream APIs)
  and for unknown/unsupported XZ check and filter IDs
- imported ZIP fixture corpus from `zip-rs/zip2`, 7-Zip WinZip AES
  fixtures, libzstd/Python zstd fixtures, and xz-generated XZ fixtures
  (including recent-xz RISC-V start-offset/multi-block and synthesized
  unsupported Check ID/filter fixtures) for interop/regression tests;
  bidirectional `xz` CLI differential fuzzing and limit regressions in
  `tests/test_xz_robustness.nim` (the suite probes `xz --riscv` support and
  skips only those CLI comparisons on older XZ Utils such as 5.4.5, while
  packit-only RISC-V fixture coverage still runs)

### Performance status (x86_64, 2026-12-18)

On the real corpus (`benchmarks/corpus`) versus libdeflate, zippy,
miniz_oxide and zip2-rs (the default build uses the own pure-Nim deflate
codec; `-d:packitLibdeflate` selects the system libdeflate backend):

- own deflate encoder: output is byte-identical to libdeflate (1.000x
  size) and compression time is ~1.10-1.13x at L1/L6/L9;
- decompression: ~1.13-1.14x overall (known-size fast2 and incremental
  streams included);
- hardware CRC32: ~1.15x on the 9.6 MB corpus (1.07x on 16 MiB);
- own zstd: 1.201x compression time / 1.0058x size versus system libzstd
  1.5.7; decompression 1.48x (some per-cell thresholds not yet met).

Full tables, memory figures and reproduction commands are in
`PERFORMANCE.md`; methodology and history are in `PERFORMANCE_HISTORY.md`.
ARM repetition is still pending before declaring thresholds met.

## Not implemented yet / roadmap

- repeat the deflate/CRC performance thresholds on ARM; system
  libdeflate remains an optional comparison backend;
- incremental deflate write streaming is currently for the pure-Nim
  backend (level > 0): libdeflate, zippy and level 0 buffer until
  `finishEntry`; gzip/zlib streaming APIs also buffer compressed input;
- zstd: close the remaining per-cell encode/decode threshold gaps
  (`PERFORMANCE.md`), constant-memory streaming (Z4), `.tar.zst`, levels
  >= 10;
- full ZIP feature coverage (remaining extra fields and metadata, such as
  Unix owner/group restoration); ZIP64 streaming above 4 GiB is covered by
  an opt-in heavy test; in-place append is not crash-safe;
- additional containers (`7z`, ...) and codecs (`lz4`, etc.);
- XZ is pure Nim; block parallelism is opt-in through `workers > 1` and
  requires `--threads:on` (the `Stream` decoder remains sequential). The
  real-corpus liblzma comparison and parallel benchmark live in
  `benchmarks/bench_xz_compare.nim` and `benchmarks/bench_xz_parallel.nim`
  (see `PERFORMANCE.md` and `XZ_PLAN.md`); ZIP methods 14/95 stay explicit
  unsupported errors; X6 robustness/fixtures/differential `xz` CLI validation
  are complete, while X7 ARM validation remains pending (no ARM host
  available);
- TAR: tar.gz is assembled in memory on close; tar.xz streams incrementally
  through `XzStreamWriter` (workers > 1 follows the sequential streaming
  path); sparse write is limited to the in-header GNU map (4 segments) and
  aligned holes;
- WinZip AES is available in the default build through the declared
  pure-Nim `nimcrypto` dependency; ZipCrypto is pure Nim but weak
  (interop only); encrypted paths buffer payloads where noted;
- ZIP names/comments without the UTF-8 flag are decoded as CP437 per the
  specification; UTF-8 names stored without the flag will expose mojibake
  names.

## Quick example

```nim
import packit

proc toBytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

# Write
var w = newZipFileWriter("out.zip")
w.addEntry("hello.txt", toBytes("Hello from packit"))
w.addDir("docs/")
w.addEntry("docs/readme.txt", toBytes("content"))
w.close()

# Read
var z = openZipFile("out.zip")
for e in z.getEntries():
  echo e.name

let data = z.readEntryData("hello.txt")
var text = newString(data.len)
if data.len > 0:
  copyMem(addr text[0], unsafeAddr data[0], data.len)
echo text
z.close()
```

Stream a single entry without loading it fully into memory (stored entries):

```nim
import std/streams
import packit

var z = openZipFile("out.zip")
let outStream = newStringStream()
discard z.readEntryTo("hello.txt", outStream)
z.close()

# Or write directly to a file:
# discard z.extractEntryTo("hello.txt", "hello.txt")
```

TAR / tar.gz:

```nim
import packit

# Write an uncompressed tar
var w = newTarFileWriter("out.tar")
w.addEntry("hello.txt", toBytes("Hello from packit"))
w.addDir("docs/")
w.addEntry("docs/readme.txt", toBytes("content"))
w.close()

# Read it back
var t = openTarFile("out.tar")
for e in t.getEntries():
  echo e.name
echo cast[string](t.readEntryData("hello.txt"))
t.extractAll("out_dir")
t.close()

# tar.gz / tar.xz work the same way with newTarGzFileWriter /
# newTarXzFileWriter and openTarGzFile / openTarXzFile
```

XZ stream:

```nim
import packit

let payload = toBytes("Hello from packit")
let compressed = xzCompress(payload)          # default level 6, CRC64
let restored = xzDecompress(compressed)
doAssert restored == payload

# Streaming and options:
# var opts = defaultXzOptions(); opts.level = 1; opts.check = xcSha256
# let n = xzCompressToStream(inputStream, outputStream, opts)
# Parallel blocks (requires --threads:on; default workers = 0 is sequential):
# opts.workers = 4
# var decOpts = defaultXzDecodeOptions(); decOpts.workers = 4
# Block/index metadata without decompressing:
let info = xzStreamInfo(compressed)
echo info.blocks.len, " blocks, ", info.blockInfos[0].filters
```

Standalone `.lzma` (LZMA_Alone):

```nim
import packit

let payload = toBytes("Hello from packit")
var opts = defaultLzmaOptions()
opts.level = 6                 # defaults to an unknown-size/end-marker header
let compressed = lzmaCompress(payload, opts)
doAssert lzmaDecompress(compressed) == payload

# Known-size headers omit the end marker:
# opts.uncompressedSize = uint64(payload.len)
# Streaming: lzmaCompressToStream(inStream, outStream, opts)
#             lzmaDecompressToSink / lzmaDecompressToStream
```

## Build / test

Dependencies (including `nimcrypto` for WinZip AES) are declared in
`packit.nimble`.

```bash
nimble install -y --depsOnly   # install declared dependencies (nimcrypto)
nimble test                    # runs the full suite (ORC)
# or a single suite, e.g.:
nim c -r tests/test_tar.nim
nim c -r tests/test_single_stream.nim
```

Optional extras:

```bash
# System libdeflate backend (headers + libdeflate library required)
nim c -r --mm:orc -d:packitLibdeflate --path:src tests/test_libdeflate.nim

# zstd oracle tests use the system libzstd when present (PACKIT_LIBZSTD);
# they skip oracle checks when the library is not available.
```

## Benchmarks

See `PERFORMANCE.md` for the current comparison snapshot and
`PERFORMANCE_HISTORY.md` for methodology and historical detail. The
acceptance benchmark for the deflate/CRC work is the real-data
corpus (`benchmarks/make_corpus.nim` + `benchmarks/bench_real_corpus.nim`);
synthetic/micro benches are stress tests only.

Reproduce (real corpus, release/ORC):

```bash
nim c -r benchmarks/make_corpus.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
```

Direct decompression reference (exact-size, preallocated, same as plan v3;
also compares zippy and the optional miniz_oxide Rust helper):

```bash
cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_direct.nim
```

Incremental stream decompression over the real corpus:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_stream_corpus.nim
```

Compression/CRC comparison with zippy and miniz_oxide, and ZIP end-to-end
comparison:

```bash
cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_real_codec_compare.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
```

Zstd against the system libzstd oracle:

```bash
nim c -r -d:release --mm:orc --path:src --path:tests/helpers benchmarks/bench_zstd_enc.nim
nim c -r -d:release --mm:orc --path:src --path:tests/helpers benchmarks/bench_zstd_dec.nim
```

Pure-Nim XZ baseline (deterministic in-memory data, median wall time):

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz.nim
```

XZ CRC64/SHA-256 comparison against liblzma/hashlib (real corpus):

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_checks.nim --gate
```

## Repository layout

```text
src/
├── packit.nim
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
├── data/                    # fixtures (xz, zstd, zip_aes, zip2, metadata, ...)
├── helpers/
└── test_*.nim
benchmarks/
```

## Test data provenance

ZIP test fixtures under `tests/data/containers/zip/zip2/` are imported from
the `zip-rs/zip2` project (including preserved upstream README/license
files); see `tests/data/README.md`. Zstd fixtures under
`tests/data/zstd/` are libzstd-compressed frames with `.raw` companions
plus a Python 3.14 `zipfile` method-93 archive. WinZip AES fixtures under
`tests/data/zip_aes/` were created with 7-Zip. XZ fixtures under
`tests/data/xz/` were generated with the `xz` CLI (all check types,
multi-block, raw LZMA2 and every Delta/BCJ filter including start offsets).
LZMA_Alone fixtures under `tests/data/lzma/` were generated with
`xz --format=lzma` (default, custom lc/lp/pb and 64 KiB dictionary).

## License

MIT (see `LICENSE`).
