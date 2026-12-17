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
  if opts.expectedSize > 0'u64:
    if opts.maxDecompressedSize > 0'u64 and opts.expectedSize > opts.maxDecompressedSize:
      raise packitLimit("Decompressed size exceeds limit (" &
        $opts.maxDecompressedSize & " bytes)")
    if opts.expectedSize > uint64(high(int) - 320):
      raise packitLimit("Decompressed size exceeds limit")
    if input.len == 0:
      return @[]
    let cap = validateDeclaredDeflateSize(input.len, opts.expectedSize,
                                          opts.maxDecompressedSize)
    result = newSeqUninit[byte](cap)
    discard inflateInto(input, result, opts.maxDecompressedSize, opts.expectedSize)
    return
  result = inflate(input, opts.maxDecompressedSize)
  ensureWithinLimit(result.len, opts)

method decompressInto*(c: DeflateCodec; input: openArray[byte]; dst: var seq[byte];
                       opts: CodecOptions = defaultCodecOptions()): int {.gcsafe.} =
  ## Decompress into caller buffer; uses the known-size fast path when
  ## `opts.expectedSize` is set, otherwise the growable whole-buffer path.
  inflateInto(input, dst, opts.maxDecompressedSize, opts.expectedSize)
