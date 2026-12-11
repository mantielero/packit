## Base codec interface.
##
## Codecs transform raw bytes. They do not know about container formats.

import std/streams
import ../types
import ../errors
import ../io

type
  Codec* = ref object of RootObj
    ## Abstract codec. Concrete codecs inherit from this.
    kind*: CodecKind

method name*(c: Codec): string {.base.} =
  ## Human-readable codec name.
  "unknown"

method compress*(c: Codec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.base.} =
  ## Compress `input` and return compressed bytes.
  raise packitUnsupported("compress() not implemented for codec: " & c.name)

method decompress*(c: Codec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.base.} =
  ## Decompress `input` and return uncompressed bytes.
  raise packitUnsupported("decompress() not implemented for codec: " & c.name)

method compressStream*(c: Codec; input, output: Stream; opts: CodecOptions = defaultCodecOptions()) {.base.} =
  ## Compress from `input` stream to `output` stream.
  ## Default implementation buffers the whole input (override for true streaming).
  let data = readAllBytes(input)
  let compressed = c.compress(data, opts)
  output.writeAllBytes(compressed)

method decompressStream*(c: Codec; input, output: Stream; opts: CodecOptions = defaultCodecOptions()) {.base.} =
  ## Decompress from `input` stream to `output` stream.
  ## Default implementation buffers the whole input (override for true streaming).
  let data = readAllBytes(input)
  let decompressed = c.decompress(data, opts)
  output.writeAllBytes(decompressed)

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
