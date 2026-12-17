## Optional deflate codec backend using zippy (pure Nim, fast).
##
## This module is optional: it requires the `zippy` package.
## It does not couple ZIP container logic to zippy.
##
## Usage:
##   import packit/codecs/zippy_deflate
##   let c = newZippyDeflateCodec()

import zippy
import ../errors
import ../types
import ./codec_base

type
  ZippyDeflateCodec* = ref object of Codec
    ## Deflate codec backed by zippy.

proc newZippyDeflateCodec*(): ZippyDeflateCodec =
  ZippyDeflateCodec(kind: ccDeflate)

proc toZippyLevel(opts: CodecOptions): int =
  if int(opts.level) == -1: -1
  else: clamp(int(opts.level), -1, 9)

method name*(c: ZippyDeflateCodec): string {.gcsafe.} =
  "deflate+zippy"

method compress*(c: ZippyDeflateCodec; input: openArray[byte];
                 opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  try:
    if input.len == 0:
      result = cast[seq[byte]](zippy.compress("", level = toZippyLevel(opts), dataFormat = dfDeflate))
    else:
      result = cast[seq[byte]](zippy.compress(unsafeAddr input[0], input.len, level = toZippyLevel(opts), dataFormat = dfDeflate))
  except ZippyError as e:
    raise packitCodec("zippy deflate compress failed: " & e.msg)
  except CatchableError as e:
    raise packitCodec("zippy deflate compress failed: " & e.msg)

method decompress*(c: ZippyDeflateCodec; input: openArray[byte];
                   opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  # Never trust a declared size: validate limits/expansion before calling
  # zippy (which allocates the whole output internally).
  if opts.expectedSize > 0'u64 and input.len > 0:
    discard validateDeclaredDeflateSize(input.len, opts.expectedSize,
                                        opts.maxDecompressedSize)
  try:
    if input.len == 0:
      result = cast[seq[byte]](zippy.uncompress("", dataFormat = dfDeflate))
    else:
      result = cast[seq[byte]](zippy.uncompress(unsafeAddr input[0], input.len, dataFormat = dfDeflate))
  except ZippyError as e:
    raise packitCodec("zippy deflate decompress failed: " & e.msg)
  except CatchableError as e:
    raise packitCodec("zippy deflate decompress failed: " & e.msg)
  ensureWithinLimit(result.len, opts)

method decompressToSink*(c: ZippyDeflateCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  ## zippy exposes no bounded/streaming inflate API (`uncompress`
  ## inflates without a ceiling), so the output buffer is allocated
  ## by zippy before our limit check can run — that peak allocation
  ## is a zippy limitation, documented here and in STATUS.md.
  ##
  ## What packit controls is sink delivery: chunks are emitted
  ## incrementally and the limit is re-checked *before* each chunk
  ## reaches the sink, so a caller streaming to disk never receives
  ## more than `maxDecompressedSize` bytes even though the
  ## temporary buffer existed.
  let data = c.decompress(input, opts)
  const Chunk = 64 * 1024
  var off = 0
  var total: uint64 = 0
  while off < data.len:
    let n = min(Chunk, data.len - off)
    inc total, uint64(n)
    if opts.maxDecompressedSize > 0'u64 and total > opts.maxDecompressedSize:
      raise packitLimit("Decompressed size exceeds limit (" &
        $opts.maxDecompressedSize & " bytes)")
    sink(data.toOpenArray(off, off + n - 1))
    inc off, n
  total
