## Optional deflate codec backend using system libdeflate (FFI).
##
## This module is optional: it is compiled only with
## `-d:packitLibdeflate` and links against the system libdeflate
## (`-ldeflate`, header `<libdeflate.h>`). The default build stays
## pure Nim and does not depend on libdeflate.
##
## It does not couple ZIP container logic to libdeflate: the
## container only sees the generic `Codec` interface. When several
## deflate backends are compiled in, precedence is: libdeflate
## (`-d:packitLibdeflate`) > zippy (`-d:packitZippyDeflate`) >
## pure Nim. See `registry.makeCodec`.
##
## Usage:
##   nim c -d:packitLibdeflate ...
##   import packit/codecs/libdeflate_deflate
##   let c = newLibdeflateCodec()

import ../errors
import ../types
import ./codec_base

when defined(windows):
  {.passL: "libdeflate.lib".}
else:
  {.passL: "-ldeflate".}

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

const
  LibdeflateSuccess = 0
  LibdeflateBadData = 1
  LibdeflateShortOutput = 2
  LibdeflateInsufficientSpace = 3

type
  LibdeflateCodec* = ref object of Codec
    ## Deflate codec backed by libdeflate.

proc newLibdeflateCodec*(): LibdeflateCodec =
  LibdeflateCodec(kind: ccDeflate)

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
  let comp = cAllocCompressor(toLibdeflateLevel(opts))
  if comp.isNil:
    raise packitCodec("libdeflate compress failed: cannot allocate compressor")
  defer:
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
                   opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  ## Decompress a raw deflate stream.
  ##
  ## libdeflate's one-shot API requires the exact decompressed size.
  ## The `Codec` interface does not carry it, so this method assumes
  ## the caller limited it via `maxDecompressedSize` when known; the
  ## ZIP container always knows the size but goes through the generic
  ## interface. For unbounded streams this uses a growing estimate
  ## capped by `maxDecompressedSize` when set; without any cap it
  ## starts from a multiple of the input size and is still bounded by
  ## the actual stream (libdeflate reports insufficient-output as a
  ## distinct failure we retry on, up to a sanity ceiling).
  var decomp = cAllocDecompressor()
  if decomp.isNil:
    raise packitCodec("libdeflate decompress failed: cannot allocate decompressor")
  defer:
    cFreeDecompressor(decomp)
  # Start from a size-based estimate, NOT from maxDecompressedSize:
  # the ZIP reader passes a generous 1 GiB cap by default, and
  # allocating that per entry would be catastrophic. Grow by
  # doubling on LIBDEFLATE_INSUFFICIENT_SPACE, bounded by the cap
  # when one is set.
  var cap = max(input.len * 3, 8192)
  if opts.maxDecompressedSize > 0'u64 and opts.maxDecompressedSize < uint64(cap):
    cap = int(opts.maxDecompressedSize)
  const maxCap = 1 shl 31 - 1
  while true:
    result = newSeq[byte](cap)
    var actual: csize_t = 0
    let srcPtr = if input.len == 0: nil else: unsafeAddr input[0]
    let dstPtr = if cap == 0: nil else: addr result[0]
    let rc = cDeflateDecompress(decomp, srcPtr, csize_t(input.len),
                                dstPtr, csize_t(cap), addr actual)
    if rc == LibdeflateSuccess or rc == LibdeflateShortOutput:
      # SHORT_OUTPUT only occurs when actual_out is NULL; we always
      # pass it, so this is defensive. `actual` holds the real size.
      result.setLen(int(actual))
      break
    # LIBDEFLATE_INSUFFICIENT_SPACE (3): grow and retry, respecting cap.
    if rc == LibdeflateInsufficientSpace:
      if cap >= maxCap:
        raise packitCodec("libdeflate decompress failed: output too large")
      var nextCap = min(cap * 2, maxCap)
      if opts.maxDecompressedSize > 0'u64:
        if uint64(nextCap) > opts.maxDecompressedSize:
          # One last exact-capacity try; if it still does not fit, the
          # stream exceeds the caller's limit.
          if uint64(cap) >= opts.maxDecompressedSize:
            raise packitLimit("Decompressed size exceeds limit (" &
              $opts.maxDecompressedSize & " bytes)")
          nextCap = int(opts.maxDecompressedSize)
      cap = nextCap
      # libdeflate decompressors must not be reused after a failed
      # call; allocate a fresh one for the retry.
      cFreeDecompressor(decomp)
      decomp = cAllocDecompressor()
      if decomp.isNil:
        raise packitCodec("libdeflate decompress failed: cannot allocate decompressor")
      continue
    raise packitCodec("libdeflate decompress failed: corrupt or truncated deflate stream")
  ensureWithinLimit(result.len, opts)

method decompressToSink*(c: LibdeflateCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  ## libdeflate has no sink API; decompress (limit-aware, above) and
  ## emit as one chunk, matching the zippy backend contract.
  let data = c.decompress(input, opts)
  if data.len > 0:
    sink(data)
  uint64(data.len)
