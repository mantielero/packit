## Optional zstd codec backend backed by system libzstd (FFI).
##
## This module is optional: it is compiled only with
## `-d:packitZstd` and links against the system `libzstd`
## (`-lzstd`, header `<zstd.h>`). The default build stays pure Nim
## and does not depend on zstd; requesting `ccZstd` without the
## flag raises a clear `PackitUnsupportedError` from the registry.
##
## It does not couple ZIP container logic to zstd: the container
## only sees the generic `Codec` interface (ZIP method 93).
##
## Usage:
##   nim c -d:packitZstd ...
##   import packit/codecs/zstd_codec
##   let c = newZstdCodec()

import std/streams
import ../errors
import ../types
import ../io
import ./codec_base

when defined(windows):
  {.passL: "zstd.lib".}
else:
  {.passL: "-lzstd".}

type
  ZstdCCtx {.importc: "ZSTD_CCtx", incompleteStruct, header: "zstd.h".} = object
  ZstdDCtx {.importc: "ZSTD_DCtx", incompleteStruct, header: "zstd.h".} = object

  ZstdInBuffer* {.importc: "ZSTD_inBuffer", bycopy, header: "zstd.h".} = object
    src*: ptr byte
    size*: csize_t
    pos*: csize_t

  ZstdOutBuffer* {.importc: "ZSTD_outBuffer", bycopy, header: "zstd.h".} = object
    dst*: ptr byte
    size*: csize_t
    pos*: csize_t

proc cZstdCompressBound(srcSize: csize_t): csize_t
  {.cdecl, importc: "ZSTD_compressBound", header: "zstd.h".}
proc cZstdCompress(dst: ptr byte; dstCapacity: csize_t;
                   src: ptr byte; srcSize: csize_t; level: cint): csize_t
  {.cdecl, importc: "ZSTD_compress", header: "zstd.h".}
proc cZstdDecompress(dst: ptr byte; dstCapacity: csize_t;
                     src: ptr byte; srcSize: csize_t): csize_t
  {.cdecl, importc: "ZSTD_decompress", header: "zstd.h".}
proc cZstdGetFrameContentSize(src: ptr byte; srcSize: csize_t): culonglong
  {.cdecl, importc: "ZSTD_getFrameContentSize", header: "zstd.h".}
proc cZstdIsError(result: csize_t): cuint
  {.cdecl, importc: "ZSTD_isError", header: "zstd.h".}
proc cZstdGetErrorName(result: csize_t): cstring
  {.cdecl, importc: "ZSTD_getErrorName", header: "zstd.h".}
proc cZstdMinCLevel(): cint
  {.cdecl, importc: "ZSTD_minCLevel", header: "zstd.h".}
proc cZstdMaxCLevel(): cint
  {.cdecl, importc: "ZSTD_maxCLevel", header: "zstd.h".}
proc cZstdDefaultCLevel(): cint
  {.cdecl, importc: "ZSTD_defaultCLevel", header: "zstd.h".}
proc cZstdCreateCCtx(): ptr ZstdCCtx
  {.cdecl, importc: "ZSTD_createCCtx", header: "zstd.h".}
proc cZstdFreeCCtx(cctx: ptr ZstdCCtx): csize_t
  {.cdecl, importc: "ZSTD_freeCCtx", header: "zstd.h".}
proc cZstdCreateDCtx(): ptr ZstdDCtx
  {.cdecl, importc: "ZSTD_createDCtx", header: "zstd.h".}
proc cZstdFreeDCtx(dctx: ptr ZstdDCtx): csize_t
  {.cdecl, importc: "ZSTD_freeDCtx", header: "zstd.h".}
proc cZstdCCtxSetParameter(cctx: ptr ZstdCCtx; param: cint; value: cint): csize_t
  {.cdecl, importc: "ZSTD_CCtx_setParameter", header: "zstd.h".}
proc cZstdCompressStream2(cctx: ptr ZstdCCtx; output: ptr ZstdOutBuffer;
                          input: ptr ZstdInBuffer; endOp: cint): csize_t
  {.cdecl, importc: "ZSTD_compressStream2", header: "zstd.h".}
proc cZstdDecompressStream(dctx: ptr ZstdDCtx; output: ptr ZstdOutBuffer;
                           input: ptr ZstdInBuffer): csize_t
  {.cdecl, importc: "ZSTD_decompressStream", header: "zstd.h".}
proc cZstdCStreamOutSize(): csize_t
  {.cdecl, importc: "ZSTD_CStreamOutSize", header: "zstd.h".}
proc cZstdDStreamOutSize(): csize_t
  {.cdecl, importc: "ZSTD_DStreamOutSize", header: "zstd.h".}

const
  ZstdContentsizeUnknown* = culonglong(high(uint64))
  ZstdContentsizeError* = culonglong(high(uint64) - 1)
  ZstdCCompressionLevel = 100
  ZstdEContinue = 0
  ZstdEFlush = 1
  ZstdEEnd = 2
  ZstdMaxExpansionRatio = 32768'u64
  ZstdExpansionSlack = 128'u64 * 1024'u64

proc maxZstdExpandedSize(inputLen: int): uint64 =
  ## Conservative upper bound for a zstd frame of `inputLen` bytes
  ## (blocks are <=128 KiB and an RLE block payload is one byte).
  if inputLen <= 0:
    return ZstdExpansionSlack
  let n = uint64(inputLen)
  if n > (high(uint64) - ZstdExpansionSlack) div ZstdMaxExpansionRatio:
    high(uint64)
  else:
    n * ZstdMaxExpansionRatio + ZstdExpansionSlack

proc checkZstd(result: csize_t; context: string) =
  if cZstdIsError(result) != 0'u32:
    let msg = cZstdGetErrorName(result)
    raise packitCodec("zstd " & context & " failed: " &
      (if msg.isNil: "unknown error" else: $msg))

proc toZstdLevel(opts: CodecOptions): cint =
  ## Map packit levels onto zstd levels.
  ##
  ## The packit default (6) stays inside zstd's sane range; explicit
  ## negative levels pass through (faster, larger). Level 0 in packit
  ## means "store" for ZIP/deflate, but for a bare zstd codec it maps
  ## to zstd level 0 (fastest regular-ish level is clamped by the
  ## library anyway); use `ccStore` for uncompressed data.
  let minL = int(cZstdMinCLevel())
  let maxL = int(cZstdMaxCLevel())
  let lvl = int(opts.level)
  if lvl == int(defaultCompressionLevel):
    cint(clamp(lvl, minL, maxL))
  else:
    cint(clamp(lvl, minL, maxL))

type
  ZstdCodec* = ref object of Codec
    ## Zstd codec backed by libzstd.

proc newZstdCodec*(): ZstdCodec =
  ZstdCodec(kind: ccZstd)

method name*(c: ZstdCodec): string {.gcsafe.} =
  "zstd"

method compress*(c: ZstdCodec; input: openArray[byte];
                 opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  let bound = cZstdCompressBound(csize_t(input.len))
  checkZstd(bound, "compressBound")
  result = newSeq[byte](int(bound))
  let srcPtr = if input.len == 0: nil else: unsafeAddr input[0]
  let n = cZstdCompress(addr result[0], bound, srcPtr, csize_t(input.len),
                        toZstdLevel(opts))
  checkZstd(n, "compress")
  result.setLen(int(n))

method decompress*(c: ZstdCodec; input: openArray[byte];
                   opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  if input.len == 0:
    raise packitCodec("zstd decompress failed: empty input")
  let contentSize = cZstdGetFrameContentSize(unsafeAddr input[0],
                                             csize_t(input.len))
  if contentSize == ZstdContentsizeError:
    raise packitCodec("zstd decompress failed: invalid frame")
  # Enforce the limit before allocating whenever the frame declares a size.
  if contentSize != ZstdContentsizeUnknown and
      opts.maxDecompressedSize > 0'u64 and
      contentSize > opts.maxDecompressedSize:
    raise packitLimit("Decompressed size exceeds limit (" &
      $opts.maxDecompressedSize & " bytes)")
  if contentSize == ZstdContentsizeUnknown:
    # Streaming fallback into a growing buffer (bounded by maxDecompressedSize).
    let dctx = cZstdCreateDCtx()
    if dctx.isNil:
      raise packitCodec("zstd decompress failed: cannot create decompression context")
    defer:
      discard cZstdFreeDCtx(dctx)
    let srcPtr = unsafeAddr input[0]
    var inBuf = ZstdInBuffer(src: srcPtr, size: csize_t(input.len), pos: 0)
    var outChunk = newSeq[byte](int(cZstdDStreamOutSize()))
    var sinkData: seq[byte] = @[]
    while inBuf.pos < inBuf.size:
      var outBuf = ZstdOutBuffer(dst: addr outChunk[0],
                                 size: csize_t(outChunk.len), pos: 0)
      let ret = cZstdDecompressStream(dctx, addr outBuf, addr inBuf)
      checkZstd(ret, "decompressStream")
      if outBuf.pos > 0:
        let n = int(outBuf.pos)
        if opts.maxDecompressedSize > 0'u64 and
           uint64(sinkData.len) + uint64(n) > opts.maxDecompressedSize:
          raise packitLimit("Decompressed size exceeds limit (" &
            $opts.maxDecompressedSize & " bytes)")
        let oldLen = sinkData.len
        sinkData.setLen(oldLen + n)
        copyMem(addr sinkData[oldLen], addr outChunk[0], n)
    return sinkData
  let declared = uint64(contentSize)
  if declared > uint64(high(int)):
    raise packitLimit("Decompressed size exceeds limit")
  if declared > maxZstdExpandedSize(input.len):
    raise packitCodec("zstd frame content size exceeds maximum expansion for input")
  result = newSeqUninit[byte](int(declared))
  let dstPtr = if result.len == 0: nil else: addr result[0]
  let n = cZstdDecompress(dstPtr, csize_t(result.len),
                          unsafeAddr input[0], csize_t(input.len))
  checkZstd(n, "decompress")
  result.setLen(int(n))
  ensureWithinLimit(result.len, opts)

method decompressToSink*(c: ZstdCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  ## Streaming decompression via DCtx; respects `maxDecompressedSize`
  ## incrementally (never allocates the whole output up front).
  let dctx = cZstdCreateDCtx()
  if dctx.isNil:
    raise packitCodec("zstd decompress failed: cannot create decompression context")
  defer:
    discard cZstdFreeDCtx(dctx)
  let srcPtr = if input.len == 0: nil else: unsafeAddr input[0]
  var inBuf = ZstdInBuffer(src: srcPtr, size: csize_t(input.len), pos: 0)
  var outChunk = newSeq[byte](int(cZstdDStreamOutSize()))
  result = 0'u64
  while inBuf.pos < inBuf.size:
    var outBuf = ZstdOutBuffer(dst: addr outChunk[0],
                               size: csize_t(outChunk.len), pos: 0)
    let ret = cZstdDecompressStream(dctx, addr outBuf, addr inBuf)
    checkZstd(ret, "decompressStream")
    if outBuf.pos > 0:
      let n = int(outBuf.pos)
      inc result, uint64(n)
      if opts.maxDecompressedSize > 0'u64 and result > opts.maxDecompressedSize:
        raise packitLimit("Decompressed size exceeds limit (" &
          $opts.maxDecompressedSize & " bytes)")
      sink(outChunk.toOpenArray(0, n - 1))

method compressStream*(c: ZstdCodec; input, output: Stream;
                       opts: CodecOptions = defaultCodecOptions()) =
  ## True streaming compression (bounded memory) via CCtx.
  if input.isNil or output.isNil:
    raise packitIO("zstd compressStream requires non-nil streams")
  let cctx = cZstdCreateCCtx()
  if cctx.isNil:
    raise packitCodec("zstd compress failed: cannot create compression context")
  defer:
    discard cZstdFreeCCtx(cctx)
  checkZstd(cZstdCCtxSetParameter(cctx, ZstdCCompressionLevel,
                                  toZstdLevel(opts)),
            "setParameter")
  var inChunk = newSeq[byte](128 * 1024)
  var outChunk = newSeq[byte](int(cZstdCStreamOutSize()))
  var eof = false
  while not eof:
    let n = input.readData(addr inChunk[0], inChunk.len)
    if n <= 0:
      eof = true
    let chunkSrc = if n <= 0: nil else: addr inChunk[0]
    var inBuf = ZstdInBuffer(src: chunkSrc, size: csize_t(max(n, 0)), pos: 0)
    let endOp = if eof: ZstdEEnd else: ZstdEContinue
    while true:
      var outBuf = ZstdOutBuffer(dst: addr outChunk[0],
                                 size: csize_t(outChunk.len), pos: 0)
      let ret = cZstdCompressStream2(cctx, addr outBuf, addr inBuf, cint(endOp))
      checkZstd(ret, "compressStream2")
      if outBuf.pos > 0:
        output.writeData(addr outChunk[0], int(outBuf.pos))
      if eof:
        if ret == 0:
          break
      elif inBuf.pos >= inBuf.size:
        break

method decompressStream*(c: ZstdCodec; input, output: Stream;
                         opts: CodecOptions = defaultCodecOptions()) =
  ## True streaming decompression (bounded memory) via DCtx.
  if input.isNil or output.isNil:
    raise packitIO("zstd decompressStream requires non-nil streams")
  let dctx = cZstdCreateDCtx()
  if dctx.isNil:
    raise packitCodec("zstd decompress failed: cannot create decompression context")
  defer:
    discard cZstdFreeDCtx(dctx)
  var inChunk = newSeq[byte](128 * 1024)
  var outChunk = newSeq[byte](int(cZstdDStreamOutSize()))
  var total: uint64 = 0'u64
  var frameDone = false
  while not frameDone:
    let n = input.readData(addr inChunk[0], inChunk.len)
    if n <= 0:
      break
    var inBuf = ZstdInBuffer(src: addr inChunk[0], size: csize_t(n), pos: 0)
    while inBuf.pos < inBuf.size:
      var outBuf = ZstdOutBuffer(dst: addr outChunk[0],
                                 size: csize_t(outChunk.len), pos: 0)
      let ret = cZstdDecompressStream(dctx, addr outBuf, addr inBuf)
      checkZstd(ret, "decompressStream")
      if outBuf.pos > 0:
        inc total, uint64(outBuf.pos)
        if opts.maxDecompressedSize > 0'u64 and total > opts.maxDecompressedSize:
          raise packitLimit("Decompressed size exceeds limit (" &
            $opts.maxDecompressedSize & " bytes)")
        output.writeData(addr outChunk[0], int(outBuf.pos))
      if ret == 0:
        frameDone = true
        break
