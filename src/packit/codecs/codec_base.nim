## Base codec interface.
##
## Codecs transform raw bytes. They do not know about container formats.

import std/streams
import ../types
import ../errors
import ../io

const
  DeflateMaxExpansionRatio* = 1032'u64
  DeflateMaxExpansionSlack* = 64'u64

proc maxDeflateExpandedSize*(inputLen: int): uint64 =
  ## Maximum output a raw DEFLATE stream of `inputLen` bytes can produce
  ## (theoretical 1032:1 ratio plus header/slack for tiny streams).
  if inputLen <= 0:
    return 0'u64
  let n = uint64(inputLen)
  if n > (high(uint64) - DeflateMaxExpansionSlack) div DeflateMaxExpansionRatio:
    high(uint64)
  else:
    n * DeflateMaxExpansionRatio + DeflateMaxExpansionSlack

proc validateDeclaredDeflateSize*(inputLen: int; declared, maxOut: uint64): int =
  ## Validate a declared decompressed size before allocating output.
  ## Configured limits are checked first; impossible expansion is rejected
  ## before any buffer growth. Returns the validated size as an int.
  if declared == 0'u64:
    return 0
  if maxOut > 0'u64 and declared > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
  if declared > uint64(high(int)):
    raise packitLimit("Decompressed size exceeds limit")
  if declared > maxDeflateExpandedSize(inputLen):
    raise packitCodec("Declared decompressed size exceeds maximum DEFLATE expansion for input")
  int(declared)

type
  DataSink* = proc(data: openArray[byte]) {.closure.}
    ## Callback receiving output chunks from streaming codec operations.

  Codec* = ref object of RootObj
    ## Abstract codec. Concrete codecs inherit from this.
    kind*: CodecKind

method name*(c: Codec): string {.base, gcsafe.} =
  ## Human-readable codec name.
  "unknown"

method compress*(c: Codec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.base, gcsafe.} =
  ## Compress `input` and return compressed bytes.
  raise packitUnsupported("compress() not implemented for codec: " & c.name)

method decompress*(c: Codec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.base, gcsafe.} =
  ## Decompress `input` and return uncompressed bytes.
  raise packitUnsupported("decompress() not implemented for codec: " & c.name)

method decompressInto*(c: Codec; input: openArray[byte]; dst: var seq[byte];
                       opts: CodecOptions = defaultCodecOptions()): int {.base, gcsafe.} =
  ## Decompress `input` reusing `dst`'s allocation when possible.
  ##
  ## Returns the number of bytes written. `dst` is resized to the
  ## output size; its capacity is preserved across calls so hot
  ## loops (parallel readers, benchmarks) avoid per-entry allocs.
  ## Default implementation goes through `decompress` and copies.
  let data = c.decompress(input, opts)
  if dst.len < data.len:
    dst.setLen(data.len)
  if data.len > 0:
    copyMem(addr dst[0], unsafeAddr data[0], data.len)
  data.len

method compressStream*(c: Codec; input, output: Stream; opts: CodecOptions = defaultCodecOptions()) {.base, gcsafe.} =
  ## Compress from `input` stream to `output` stream.
  ## Default implementation buffers the whole input (override for true streaming).
  let data = readAllBytes(input)
  let compressed = c.compress(data, opts)
  output.writeAllBytes(compressed)

method decompressStream*(c: Codec; input, output: Stream; opts: CodecOptions = defaultCodecOptions()) {.base, gcsafe.} =
  ## Decompress from `input` stream to `output` stream.
  ## Default implementation buffers the whole input (override for true streaming).
  let data = readAllBytes(input)
  let decompressed = c.decompress(data, opts)
  output.writeAllBytes(decompressed)

method decompressToSink*(c: Codec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 {.base.} =
  ## Decompress `input`, emitting output chunks to `sink`.
  ## Default implementation buffers the whole output (override to stream).
  let data = c.decompress(input, opts)
  if data.len > 0:
    sink(data)
  uint64(data.len)

proc compressToString*(c: Codec; input: string; opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  ## Convenience: compress a string payload.
  let bytes = toSeq(input)
  c.compress(bytes, opts)

proc decompressToString*(c: Codec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): string =
  ## Convenience: decompress to a string.
  let outBytes = c.decompress(input, opts)
  toString(outBytes)

proc ensureWithinLimit*(outLen: int; opts: CodecOptions) =
  ## Raise PackitLimitError if output exceeds configured limit.
  if opts.maxDecompressedSize > 0'u64 and uint64(outLen) > opts.maxDecompressedSize:
    raise packitLimit("Decompressed size exceeds limit (" & $opts.maxDecompressedSize & " bytes)")
