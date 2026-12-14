## Core types shared by containers and codecs.
##
## This module is intentionally small and dependency-light so it can be
## imported by both codec and container implementations without cycles.

import std/times

type
  ContainerKind* = enum
    ## Known container kinds. Only `ckZip` is fully implemented in Phase 1.
    ckZip
    ckTar
    ckSevenZip

  CodecKind* = enum
    ## Known codec kinds. Phase 1 implements `ccStore` and `ccDeflate`.
    ccStore
    ccDeflate
    ccZstd
    ccLzma
    ccLz4
    ccUnknown

  CompressionLevel* = distinct int
    ## Codec compression level. Meaning is codec-specific.
    ## For deflate/zip: 0 = store, 1..9 = deflate levels (default 6).

  EntryKind* = enum
    ## Kind of an entry inside a container.
    ekFile
    ekDirectory

  EntryInfo* = object
    ## Metadata for a container entry.
    name*: string              ## Normalized entry name (forward slashes).
    kind*: EntryKind
    size*: uint64              ## Uncompressed size in bytes.
    compressedSize*: uint64    ## Compressed/stored size in bytes.
    crc32*: uint32             ## CRC-32 of uncompressed data (when available).
    modified*: OptionTime      ## Optional modification time.
    codec*: CodecKind          ## Codec used for this entry's payload.
    comment*: string           ## Optional entry comment (zip).
    unixMode*: uint32          ## Unix mode bits (type + permissions), 0 if unknown.
    unixUid*: uint32           ## Unix owner uid from UX extra (0x7875), 0 if unknown.
    unixGid*: uint32           ## Unix group gid from UX extra (0x7875), 0 if unknown.
    linkTarget*: string        ## Symlink/hardlink target when known.

  OptionTime* = object
    ## Lightweight optional time to avoid pulling extra deps into the API.
    hasValue*: bool
    value*: Time

  CodecOptions* = object
    ## Options controlling compression/decompression behavior.
    level*: CompressionLevel
    ## Safety limit for decompression output size (0 = unlimited).
    ## When set, decompression fails with PackitLimitError if exceeded.
    maxDecompressedSize*: uint64
    ## Expected decompressed size when the container knows it (ZIP
    ## central directory). 0 = unknown. Backends that need an exact
    ## output size (libdeflate one-shot) use it to avoid guessing /
    ## retry loops; it is a hint validated against limits, and a
    ## mismatch with the actual stream is an error in those backends.
    expectedSize*: uint64

  EncryptionKind* = enum
    ## ZIP entry encryption. `encNone` (default) stores plaintext;
    ## `encZipCrypto` is traditional PKWARE (weak, interoperable);
    ## `encAes` is WinZip AES (method 99, requires the AES backend).
    encNone
    encZipCrypto
    encAes

  ZipWriteOptions* = object
    ## Options for writing zip containers.
    compression*: CodecKind
    level*: CompressionLevel
    comment*: string
    ## Entry encryption for newly written entries. `encNone` (default)
    ## never encrypts, even when `password` is set.
    encryption*: EncryptionKind
    ## Password for `encryption` (UTF-8 bytes). Ignored when
    ## `encryption == encNone`.
    password*: string
    ## Parallel compression workers for batch writes
    ## (`addEntriesParallel`). 0 (default) means sequential.
    ## Values > 1 require `--threads:on`; otherwise treated as 1.
    workers*: int
    ## Unix owner/group written as UX extra (0x7875) when non-zero.
    ## 0 (default) writes no UX extra.
    unixUid*: uint32
    unixGid*: uint32

  ZipReadOptions* = object
    ## Options for reading/extracting zip containers.
    ## Safety limit for total decompressed bytes across entries (0 = unlimited).
    maxTotalDecompressed*: uint64
    ## Safety limit for a single entry's decompressed size (0 = unlimited).
    maxEntryDecompressed*: uint64
    ## Maximum allowed compression ratio (uncompressed/compressed). 0 = unlimited.
    ## Helps guard against decompression bombs.
    maxCompressionRatio*: uint32
    verifyCrc*: bool
    ## Password for encrypted entries (UTF-8 bytes). Required to read
    ## ZipCrypto/AES entries; empty means "no password supplied".
    password*: string
    ## Parallel decompression workers for batch reads
    ## (`extractAllParallel` / `readAllEntriesParallel`). 0 (default)
    ## means sequential. Values > 1 require `--threads:on`.
    workers*: int
    ## If true, ignore the "encrypted" flag bit when reading entries.
    ## Useful for archives that set the flag incorrectly.
    ignoreEncryptionFlag*: bool
    ## Allow unusual names during parsing/listing (extraction still validates).
    allowWeirdNames*: bool

  SymlinkPolicy* = enum
    ## Policy for symbolic links during extraction.
    spReject   ## Refuse to extract the archive if it contains a symlink.
    spSkip     ## Silently skip symlink entries.
    spCreate   ## Recreate relative symlinks (targets escaping the output dir
               ## are rejected).

  ExtractOptions* = object
    ## Options controlling extraction to the filesystem.
    overwrite*: bool
    symlinkPolicy*: SymlinkPolicy
    maxPathDepth*: int
    ## Restore the entry's modification time on extracted files.
    preserveTimestamps*: bool
    ## Restore Unix permission bits (never setuid/setgid/sticky) on files and
    ## directories. Off by default.
    preservePermissions*: bool

const
  defaultCompressionLevel* = CompressionLevel(6)
  noCompressionLevel* = CompressionLevel(0)

proc someTime*(t: Time): OptionTime =
  ## Build an OptionTime with a value.
  OptionTime(hasValue: true, value: t)

proc noneTime*(): OptionTime =
  ## Build an empty OptionTime.
  OptionTime(hasValue: false)

proc levelInt*(l: CompressionLevel): int {.inline.} =
  ## Extract the integer level.
  int(l)

proc clampDeflateLevel*(l: CompressionLevel): int =
  ## Clamp a level to the deflate range [0, 9].
  let v = int(l)
  if v <= 0: 0
  elif v >= 9: 9
  else: v

proc defaultCodecOptions*(): CodecOptions =
  ## Default codec options (level 6, no size limit).
  CodecOptions(level: defaultCompressionLevel, maxDecompressedSize: 0'u64)

proc defaultZipWriteOptions*(): ZipWriteOptions =
  ## Default zip write options (deflate, level 6, no encryption).
  ZipWriteOptions(compression: ccDeflate, level: defaultCompressionLevel, comment: "",
                  encryption: encNone, password: "", workers: 0)

proc defaultZipReadOptions*(): ZipReadOptions =
  ## Default zip read options with CRC verification enabled.
  ## Decompression limits default to a generous per-entry cap to reduce zip-bomb risk;
  ## set a limit to 0 to disable it explicitly.
  ZipReadOptions(
    maxTotalDecompressed: 0'u64,
    maxEntryDecompressed: 1024'u64 * 1024'u64 * 1024'u64, # 1 GiB per entry
    maxCompressionRatio: 0'u32, # off by default (legit high-ratio data exists)
    verifyCrc: true,
    password: "",
    workers: 0,
    ignoreEncryptionFlag: false,
    allowWeirdNames: true
  )

proc defaultExtractOptions*(): ExtractOptions =
  ## Safe extraction defaults.
  ExtractOptions(
    overwrite: false,
    symlinkPolicy: spReject,
    maxPathDepth: 64,
    preserveTimestamps: true,
    preservePermissions: false
  )
