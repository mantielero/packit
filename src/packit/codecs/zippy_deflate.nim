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

method name*(c: ZippyDeflateCodec): string =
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
