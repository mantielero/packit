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

## Current status (early MVP)

`packit` is in an early but functional state.

### Implemented

- **ZIP container (read/write, Phase 1 MVP)**
  - create ZIP archives
  - open ZIP from bytes or file
  - list entries
  - read/extract entries
  - extract all entries to disk
  - `extractAll` copies stored entries in chunks (constant memory)
  - stream a single entry to a destination stream (`readEntryTo`) or file
    (`extractEntryTo`); deflate output is emitted in chunks with a 32 KiB
    history window instead of buffering the whole entry
  - stream an entry from a source stream when writing (`addEntryFromStream`)
  - stream an entry of unknown size with `startEntry` / `writeEntry` /
    `finishEntry` (data descriptor; works on non-seekable output streams)
  - raw-copy entries between ZIPs without recompressing (`readEntryRaw`,
    `readEntryRawTo`, `addRawEntry`, `copyEntriesTo`)
  - append by safe rewrite (`newZipRewriteWriter`, `openZipRewriteWriter`,
    `appendToZipFile`, `appendZipFile`)
  - true in-place append by splicing at the central directory
    (`openZipAppendWriter`, `appendInPlace`; existing local entries are
    preserved byte-for-byte, not crash-safe)
- **Compression methods**
  - `store` (no compression)
  - `deflate` (vendored libdeflate 1.26 by default; pure Nim with
    `-d:packitPure`, zippy with `-d:packitPure -d:packitZippyDeflate`)
  - `zstd` (own pure-Nim codec, levels 1-9; ZIP method 93; `-d:packitZstd` selects system libzstd instead)
- **Single-stream wrappers**
  - gzip (`gzipCompress`/`gzipDecompress`), CRC32 + ISIZE verified
  - zlib (`zlibCompress`/`zlibDecompress`), Adler-32 verified
  - gzip supports concatenated members; gzip/zlib provide sink/stream helpers and incremental `Stream` overloads for compression/decompression
- **TAR container (read/write)**
  - create and read uncompressed tar archives (`newTarWriter`,
    `openTarBytes`/`openTarFile`)
  - add files, directories, and entries from memory or disk (or stream payloads with `addEntryFromStream`)
  - read entry payloads lazily from disk or from memory
  - extract all entries with path-safety checks and mtime restoration
  - tar.gz via `openTarGzBytes`/`openTarGzFile` and `newTarGzFileWriter`
  - reads/writes USTAR names plus GNU `L` long names and pax
    `path`/`linkpath`/`mtime`/`size` records
- **ZIP features currently supported**
  - central directory parsing
  - local header parsing
  - data descriptor flag handling (basic support)
  - ZIP64 read support (EOCD locator/record + ZIP64 extra fields)
  - ZIP64 write support (basic: large sizes/offsets/>65535 entries)
  - UTF-8 filename flag handling
  - CP437 decoding for legacy names/comments when the UTF-8 flag is clear
  - CRC32 verification
  - path normalization/safety checks on extraction
  - modification-time restoration on extraction (`preserveTimestamps`)
- **Performance-oriented groundwork**
  - file-backed ZIP open reads EOCD + central directory, mmaps the file
    read-only and hands payloads to codecs without copying
  - parallel per-entry batches (bounded in-flight memory, linear scaling)
  - reproducible benchmark scripts and baseline results (`PERFORMANCE.md` current snapshot, `PERFORMANCE_HISTORY.md` detail/history)
- **Deflate backends (explicit, documented in AGENTS.md)**
  - default: vendored libdeflate 1.26 compiled statically (no system package)
  - `-d:packitLibdeflateSystem`: link the system `-ldeflate` instead
  - vendored sources live under `src/packit/third_party/libdeflate` (compiled via relative `{.compile.}` paths)
  - `-d:packitPure`: pure-Nim deflate; add `-d:packitZippyDeflate` for zippy

### Safety/robustness

- path traversal / absolute path / drive-prefix rejection for extraction
- symlink extraction policy: `reject` (default), `skip`, or `create`
  (absolute and escaping targets are rejected)
- opt-in Unix permission restoration (setuid/setgid/sticky bits never restored)
- decompression limits (per-entry / total / compression ratio guards)
- ZIP encryption: ZipCrypto (pure Nim) and WinZip AES (optional
  `-d:packitAes` + the pure-Nim `nimcrypto` package, no C library) via `encryption`/`password` options
- parallel per-entry batches (`addEntriesParallel` /
  `readAllEntriesParallel`, `workers` option, `--threads:on`)
- explicit unsupported-method/format errors for unsupported ZIP features
- imported ZIP fixture corpus from `zip-rs/zip2` for interoperability/regression testing

## Not implemented yet

- full ZIP feature coverage (all extra fields, Unix owner/group restoration, etc.)
- note: incremental deflate streaming write applies to the pure-Nim
  backend (level > 0); vendored libdeflate/zippy buffer until `finishEntry`
- additional containers (`7z`, ...)
- tar sparse write beyond in-header GNU map (4 segments) / non-aligned holes
- additional codecs (`lzma`, `lz4`, etc.)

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

# tar.gz works the same way with newTarGzFileWriter / openTarGzFile
```

## Build / test

```bash
nimble test            # runs the full suite (ORC)
# or a single suite, e.g.:
nim c -r tests/test_tar.nim
nim c -r tests/test_single_stream.nim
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

Direct decompression reference (exact-size, preallocated, same as plan v3):

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_direct.nim
```

Incremental stream decompression over the real corpus:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_stream_corpus.nim
```

## Repository layout

```text
src/
├── packit.nim
└── packit/
    ├── errors.nim
    ├── types.nim
    ├── io.nim
    ├── names.nim
    ├── fsutil.nim
    ├── cp437.nim
    ├── codecs/
    │   ├── codec_base.nim
    │   ├── registry.nim
    │   ├── store.nim
    │   └── deflate.nim
    ├── containers/
    │   ├── zip_format.nim
    │   ├── zip_reader.nim
    │   ├── zip_extract.nim
    │   ├── zip_writer.nim
    │   ├── zip_stream_writer.nim
    │   ├── gzip.nim
    │   ├── zlib.nim
    │   └── tar.nim
    └── backends/
tests/
├── data/                    # fixtures (organized by container/source)
├── helpers/
└── test_*.nim
benchmarks/
```

## Test data provenance

ZIP test fixtures under `tests/data/containers/zip/zip2/` are imported from the `zip-rs/zip2` project (including preserved upstream README/license files). See `tests/data/README.md` for details.

## License

MIT (see `LICENSE`).
