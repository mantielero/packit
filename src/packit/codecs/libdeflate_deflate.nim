## Deflate codec backend using libdeflate 1.26 (vendored, FFI).
##
## Opt-in backend: select it with `-d:packitLibdeflate` for the vendored
## copy, or `-d:packitLibdeflateSystem` to link the system `-ldeflate`
## instead. The default build uses the pure-Nim deflate codec. Vendored
## sources live under `src/packit/third_party/libdeflate/` and are
## compiled statically with `{.compile.}`, so no system package is
## required. Other deflate flags (see registry):
##   -d:packitZippyDeflate    zippy backend (with zippy on the path)
##
## It does not couple ZIP container logic to libdeflate: the
## container only sees the generic `Codec` interface. See
## `registry.makeCodec` for precedence. The vendored copy also
## provides `libdeflateCrc32` for the ZIP layer (fast CRC path).

import std/os
import ../errors
import ../types
import ./codec_base

when defined(packitLibdeflateSystem):
  when defined(windows):
    {.passL: "libdeflate.lib".}
  else:
    {.passL: "-ldeflate".}
else:
  const libdeflateRoot = currentSourcePath().parentDir() / "../third_party/libdeflate"
  {.passC: "-I" & libdeflateRoot.}
  # NOTE: crc32.c and cpu_features.c are compiled by io.nim (CRC path);
  # compiling them again here would duplicate symbols at link time.
  {.compile: "../third_party/libdeflate/lib/adler32.c".}
  {.compile: "../third_party/libdeflate/lib/deflate_compress.c".}
  {.compile: "../third_party/libdeflate/lib/deflate_decompress.c".}
  {.compile: "../third_party/libdeflate/lib/gzip_compress.c".}
  {.compile: "../third_party/libdeflate/lib/gzip_decompress.c".}
  {.compile: "../third_party/libdeflate/lib/utils.c".}
  {.compile: "../third_party/libdeflate/lib/zlib_compress.c".}
  {.compile: "../third_party/libdeflate/lib/zlib_decompress.c".}

type
  LibdeflateCompressor {.importc: "struct libdeflate_compressor", incompleteStruct, header: "libdeflate.h".} = object
  LibdeflateDecompressor {.importc: "struct libdeflate_decompressor", incompleteStruct, header: "libdeflate.h".} = object

proc cAllocCompressor(level: cint): ptr LibdeflateCompressor
  {.cdecl, importc: "libdeflate_alloc_compressor", header: "libdeflate.h".}
proc cFreeCompressor(c: ptr LibdeflateCompressor)
  {.cdecl, importc: "libdeflate_free_compressor", header: "libdeflate.h".}
proc cDeflateCompress(c: ptr LibdeflateCompressor; inl: ptr byte; inLen: csize_t;
                      outl: ptr byte; outCap: csize_t): csize_t
  {.cdecl, importc: "libdeflate_deflate_compress", header: "libdeflate.h".}
proc cDeflateCompressBound(c: ptr LibdeflateCompressor; inLen: csize_t): csize_t
  {.cdecl, importc: "libdeflate_deflate_compress_bound", header: "libdeflate.h".}
proc cAllocDecompressor(): ptr LibdeflateDecompressor
  {.cdecl, importc: "libdeflate_alloc_decompressor", header: "libdeflate.h".}
proc cFreeDecompressor(d: ptr LibdeflateDecompressor)
  {.cdecl, importc: "libdeflate_free_decompressor", header: "libdeflate.h".}
proc cDeflateDecompress(d: ptr LibdeflateDecompressor; inl: ptr byte; inLen: csize_t;
                        outl: ptr byte; outCap: csize_t; actualOut: ptr csize_t): cint
  {.cdecl, importc: "libdeflate_deflate_decompress", header: "libdeflate.h".}
proc cLibdeflateCrc32(crc: cuint; buf: ptr byte; len: csize_t): cuint
  {.cdecl, importc: "libdeflate_crc32", header: "libdeflate.h".}

proc libdeflateCrc32*(crc: uint32; data: openArray[byte]): uint32 {.gcsafe.} =
  ## CRC32 (IEEE) via libdeflate, continuing from finalized `crc`.
  ## libdeflate uses the same incremental convention as zlib:
  ## pass 0 to start, feed the previous return value to continue.
  let ptrArg = if data.len == 0: nil else: unsafeAddr data[0]
  uint32(cLibdeflateCrc32(cuint(crc), ptrArg, csize_t(data.len)))

const
  LibdeflateSuccess = 0
  LibdeflateBadData = 1
  LibdeflateShortOutput = 2
  LibdeflateInsufficientSpace = 3

type
  LibdeflateCodecObj = object of typeof(default(Codec)[])
    ## Deflate codec backed by libdeflate.
    compCtx: ptr LibdeflateCompressor
    compLevel: cint
    decompCtx: ptr LibdeflateDecompressor
    ##
    ## One instance owns one compressor + one decompressor context,
    ## reused across calls (libdeflate contexts are not thread-safe
    ## for concurrent use; each thread must use its own codec
    ## instance — `makeCodec` per worker, as the parallel reader
    ## does). Reuse avoids alloc/free churn in hot loops.

  LibdeflateCodec* = ref LibdeflateCodecObj

proc `=destroy`(c: LibdeflateCodecObj) =
  ## Release the cached C contexts when the codec is collected (the ZIP
  ## writer creates one codec per entry).
  if c.compCtx != nil:
    cFreeCompressor(c.compCtx)
  if c.decompCtx != nil:
    cFreeDecompressor(c.decompCtx)

proc newLibdeflateCodec*(): LibdeflateCodec =
  LibdeflateCodec(kind: ccDeflate)

proc compressorFor(c: LibdeflateCodec; level: cint;
                     isThrowaway: var bool): ptr LibdeflateCompressor =
  ## Cached compressor for `level`, or a throwaway context the
  ## caller must free when the level differs from the cached one.
  if c.compCtx != nil and c.compLevel == level:
    isThrowaway = false
    return c.compCtx
  let ctx = cAllocCompressor(level)
  if ctx.isNil:
    raise packitCodec("libdeflate compress failed: cannot allocate compressor")
  if c.compCtx == nil:
    c.compCtx = ctx
    c.compLevel = level
    isThrowaway = false
    return ctx
  isThrowaway = true
  ctx

proc decompressorFor(c: LibdeflateCodec): ptr LibdeflateDecompressor =
  if c.decompCtx == nil:
    let ctx = cAllocDecompressor()
    if ctx.isNil:
      raise packitCodec("libdeflate decompress failed: cannot allocate decompressor")
    c.decompCtx = ctx
  c.decompCtx

proc toLibdeflateLevel(opts: CodecOptions): cint =
  ## Map packit levels onto libdeflate levels.
  ##
  ## libdeflate accepts -1 (default 6) .. 12. Packit level 0 means
  ## "store" at the ZIP layer, but for a bare deflate codec it maps
  ## to libdeflate level 0 (valid empty-block stream). Levels above
  ## 9 clamp to 12; the packit default (6) passes through.
  let lvl = int(opts.level)
  cint(clamp(lvl, -1, 12))

method name*(c: LibdeflateCodec): string {.gcsafe.} =
  "deflate+libdeflate"

method compress*(c: LibdeflateCodec; input: openArray[byte];
                 opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  var isThrowaway = false
  let comp = c.compressorFor(toLibdeflateLevel(opts), isThrowaway)
  defer:
    if isThrowaway:
      cFreeCompressor(comp)
  let bound = cDeflateCompressBound(comp, csize_t(input.len))
  if bound == 0:
    raise packitCodec("libdeflate compress failed: compress_bound returned 0")
  result = newSeq[byte](int(bound))
  let srcPtr = if input.len == 0: nil else: unsafeAddr input[0]
  let n = cDeflateCompress(comp, srcPtr, csize_t(input.len),
                           addr result[0], bound)
  if n == 0:
    raise packitCodec("libdeflate compress failed: output buffer too small")
  result.setLen(int(n))

method decompress*(c: LibdeflateCodec; input: openArray[byte];
                   opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  ## Decompress a raw deflate stream.
  ##
  ## Fast path: when `opts.expectedSize` is set (ZIP central
  ## directory always sets it), allocate exactly that and make a
  ## single libdeflate call — no guessing, no retries. Slow path
  ## (bare codec use): size estimate + doubling on
  ## LIBDEFLATE_INSUFFICIENT_SPACE, bounded by the limit.
  if opts.expectedSize > 0'u64:
    let cap = validateDeclaredDeflateSize(input.len, opts.expectedSize,
                                          opts.maxDecompressedSize)
    result = newSeqUninit[byte](cap)
    discard c.decompressInto(input, result, opts)
    return
  var buf: seq[byte] = @[]
  discard c.decompressInto(input, buf, opts)
  buf

method decompressInto*(c: LibdeflateCodec; input: openArray[byte]; dst: var seq[byte];
                       opts: CodecOptions = defaultCodecOptions()): int {.gcsafe.} =
  ## Decompress into caller buffer reusing capacity. With
  ## `expectedSize` set this is one exact libdeflate call; without
  ## it, falls back to estimating + doubling into `dst`.
  let decomp = c.decompressorFor()
  let srcPtr = if input.len == 0: nil else: unsafeAddr input[0]
  if opts.expectedSize > 0'u64:
    let cap = validateDeclaredDeflateSize(input.len, opts.expectedSize,
                                          opts.maxDecompressedSize)
    if dst.len == 0:
      dst = newSeqUninit[byte](cap)
    elif dst.len < cap:
      dst.setLen(cap)
    var actual: csize_t = 0
    let dstPtr = if cap == 0: nil else: addr dst[0]
    let rc = cDeflateDecompress(decomp, srcPtr, csize_t(input.len),
                                dstPtr, csize_t(cap), addr actual)
    if rc != LibdeflateSuccess and rc != LibdeflateShortOutput:
      raise packitCodec("libdeflate decompress failed: corrupt or truncated deflate stream")
    if int(actual) != cap:
      raise packitCodec("libdeflate decompress failed: size mismatch with expectedSize")
    result = cap
  else:
    let maxPossible = maxDeflateExpandedSize(input.len)
    let initialCap =
      if input.len > (high(int) - 1) div 3: high(int)
      else: max(input.len * 3, 8192)
    var cap = initialCap
    if opts.maxDecompressedSize > 0'u64 and opts.maxDecompressedSize < uint64(cap):
      cap = int(opts.maxDecompressedSize)
    const maxCap = 1 shl 31 - 1
    while true:
      if dst.len == 0:
        dst = newSeqUninit[byte](cap)
      elif dst.len < cap:
        dst.setLen(cap)
      var actual: csize_t = 0
      let dstPtr = if cap == 0: nil else: addr dst[0]
      let rc = cDeflateDecompress(decomp, srcPtr, csize_t(input.len),
                                  dstPtr, csize_t(cap), addr actual)
      if rc == LibdeflateSuccess or rc == LibdeflateShortOutput:
        dst.setLen(int(actual))
        ensureWithinLimit(dst.len, opts)
        return dst.len
      if rc == LibdeflateInsufficientSpace:
        if cap >= maxCap:
          raise packitCodec("libdeflate decompress failed: output too large")
        var nextCap =
          if cap > maxCap div 2: maxCap
          else: cap * 2
        if opts.maxDecompressedSize > 0'u64 and uint64(nextCap) > opts.maxDecompressedSize:
          if uint64(cap) >= opts.maxDecompressedSize:
            raise packitLimit("Decompressed size exceeds limit (" &
              $opts.maxDecompressedSize & " bytes)")
          nextCap = int(opts.maxDecompressedSize)
        if maxPossible > 0'u64 and uint64(nextCap) > maxPossible:
          nextCap = if maxPossible > uint64(high(int)): high(int) else: int(maxPossible)
        if nextCap <= cap:
          raise packitCodec("libdeflate decompress failed: output too large")
        cap = nextCap
        # Cached decompressor must not be reused after failure:
        # drop it so the next attempt allocates fresh.
        cFreeDecompressor(c.decompCtx)
        c.decompCtx = nil
        discard c.decompressorFor()
        continue
      raise packitCodec("libdeflate decompress failed: corrupt or truncated deflate stream")

method decompressToSink*(c: LibdeflateCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  ## libdeflate has no sink API; decompress (limit-aware, above) and
  ## emit as one chunk, matching the zippy backend contract.
  let data = c.decompress(input, opts)
  if data.len > 0:
    sink(data)
  uint64(data.len)
