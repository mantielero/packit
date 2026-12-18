## Zstandard codec implemented in pure Nim (no libzstd).
##
## Wraps the own decoder (`zstd_dec`) and encoder (`zstd_enc`) behind the
## generic `Codec` interface, so the ZIP container (method 93) and the
## single-stream helpers only see `ccZstd`.
##
## Levels: packit levels 1..9 map to the same zstd levels, anything above 9
## is clamped to 9, level 0 selects zstd's default (3) and negative levels
## select 1 (the own encoder has no "ultra fast" negative levels).
## Dictionaries are rejected with `PackitUnsupportedError`.
##
## compressStream, decompressStream and decompressToSink run in bounded
## memory (about two windows plus a few blocks), independent of the stream
## length; compress/decompress are whole-buffer.

import std/streams
import ../errors
import ../types
import ./codec_base
import ./zstd_common
import ./zstd_dec
import ./zstd_dec_stream
import ./zstd_enc
import ./zstd_enc_stream

const ZstdDefaultLevel = 3

type
  PureZstdCodec* = ref object of Codec
    ## Zstandard codec backed by the own pure-Nim implementation.

proc newPureZstdCodec*(): PureZstdCodec =
  PureZstdCodec(kind: ccZstd)

proc toZstdLevel(opts: CodecOptions): int =
  let lvl = levelInt(opts.level)
  if lvl == 0: ZstdDefaultLevel else: clamp(lvl, 1, 9)

proc limitsFor(opts: CodecOptions): ZstdLimits =
  result = defaultZstdLimits()
  result.maxOutput = opts.maxDecompressedSize

method name*(c: PureZstdCodec): string {.gcsafe.} =
  "zstd"

method compress*(c: PureZstdCodec; input: openArray[byte];
                 opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  zstdCompress(input, toZstdLevel(opts), true)

method decompress*(c: PureZstdCodec; input: openArray[byte];
                   opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  if input.len == 0:
    raise packitCodec("zstd decompress failed: empty input")
  zstdDecompress(input, limitsFor(opts))

method decompressInto*(c: PureZstdCodec; input: openArray[byte];
                       dst: var seq[byte];
                       opts: CodecOptions = defaultCodecOptions()): int {.gcsafe.} =
  if input.len == 0:
    raise packitCodec("zstd decompress failed: empty input")
  zstdDecompressInto(input, dst, limitsFor(opts))

const StreamChunk = 128 * 1024

method compressStream*(c: PureZstdCodec; input, output: Stream;
                       opts: CodecOptions = defaultCodecOptions()) {.gcsafe.} =
  ## Bounded-memory compression. The frame has no content size.
  if input.isNil or output.isNil:
    raise packitIO("zstd compressStream requires non-nil streams")
  var enc = initZstdEncoder(toZstdLevel(opts), true)
  let sink: ZstdSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      output.writeData(unsafeAddr chunk[0], chunk.len)
  var buf = newSeq[byte](StreamChunk)
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    {.cast(gcsafe).}:
      enc.write(buf.toOpenArray(0, n - 1), sink)
  {.cast(gcsafe).}:
    enc.finish(sink)

method decompressStream*(c: PureZstdCodec; input, output: Stream;
                         opts: CodecOptions = defaultCodecOptions()) {.gcsafe.} =
  ## Bounded-memory decompression of every frame in `input`.
  if input.isNil or output.isNil:
    raise packitIO("zstd decompressStream requires non-nil streams")
  var dec = initZstdDecoder(limitsFor(opts))
  let sink: ZstdSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      output.writeData(unsafeAddr chunk[0], chunk.len)
  var buf = newSeq[byte](StreamChunk)
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    {.cast(gcsafe).}:
      dec.feed(buf.toOpenArray(0, n - 1), sink)
  dec.finish()

method decompressToSink*(c: PureZstdCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  ## Bounded-memory decompression; the output limit is enforced as blocks are
  ## produced, so the whole output is never held.
  var dec = initZstdDecoder(limitsFor(opts))
  var total = 0'u64
  let counting: ZstdSink = proc(chunk: openArray[byte]) =
    total += uint64(chunk.len)
    sink(chunk)
  dec.feed(input, counting)
  dec.finish()
  total