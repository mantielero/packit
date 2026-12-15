## Pure Nim DEFLATE (RFC 1951) codec.
##
## Decompression supports stored, fixed-Huffman, and dynamic-Huffman blocks.
## Compression uses LZ77 + fixed Huffman. Implementation is split across
## `deflate_common` (bit I/O, Huffman tables), `deflate_inflate`, and
## `deflate_compress`; this module keeps the codec type and helpers.

import ../types
import ../errors
import ./codec_base
import ./deflate_common
import ./deflate_inflate
import ./deflate_compress
import ./deflate_dyn
export deflate_common, deflate_inflate, deflate_compress, deflate_dyn

type
  DeflateCodec* = ref object of Codec

proc newDeflateCodec*(): DeflateCodec =
  ## Create a deflate codec.
  DeflateCodec(kind: ccDeflate)

method name*(c: DeflateCodec): string {.gcsafe.} = "deflate"

method decompressToSink*(c: DeflateCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  inflateToSink(input, sink, opts.maxDecompressedSize)

method compress*(c: DeflateCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  let lvl = clampDeflateLevel(opts.level)
  if lvl == 0:
    deflateStored(input)
  else:
    deflateDynCompress(input, lvl)

method decompress*(c: DeflateCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  result = inflate(input, opts.maxDecompressedSize)
  ensureWithinLimit(result.len, opts)
