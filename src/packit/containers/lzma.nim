## Standalone LZMA_Alone (`.lzma`) compression and decompression.
##
## LZMA_Alone wraps a single LZMA range-coded stream in a 13-byte header
## (properties byte, dictionary size and uncompressed size). Both known-size
## headers and unknown-size headers with the LZMA end marker are decoded.
## Compression defaults to the streaming-friendly unknown-size/end-marker
## layout; set ``LzmaOptions.uncompressedSize`` to write a known-size header.

import std/streams
import ../errors
import ../io
import ../codecs/codec_base
import ../codecs/lzma_common
import ../codecs/lzma_alone
import ../codecs/xz_input

export lzma_common

const LzmaStreamIoChunkSize = 64 * 1024

proc lzmaCompress*(data: openArray[byte];
                   opts: LzmaOptions = defaultLzmaOptions()): seq[byte] =
  ## Compress `data` into a standalone `.lzma` stream.
  if opts.uncompressedSize != LzmaAloneUnknownSize and
      opts.uncompressedSize != uint64(data.len):
    raise packitFormat("LZMA declared uncompressed size does not match input")
  var ss = newStringStream()
  var w = initLzmaStreamWriter(ss, opts)
  w.write(data)
  w.finish()
  let s = ss.data
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc lzmaCompress*(input: Stream;
                   opts: LzmaOptions = defaultLzmaOptions()): seq[byte] =
  ## Compress all bytes read from `input` into a standalone `.lzma` stream.
  ##
  ## NOTE: this convenience overload buffers the whole input; use
  ## `lzmaCompressToStream` for bounded-memory streaming.
  if input.isNil:
    raise packitIO("Input stream is nil")
  let data = readAllBytes(input)
  lzmaCompress(data, opts)

proc lzmaCompressToStream*(input, output: Stream;
                           opts: LzmaOptions = defaultLzmaOptions()): uint64 =
  ## Compress from `input` to `output` with bounded memory.
  ##
  ## Returns the number of uncompressed bytes consumed. Known-size headers
  ## are validated against the total input length when `finish` runs.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if output.isNil:
    raise packitIO("Output stream is nil")
  var w = initLzmaStreamWriter(output, opts)
  var buf {.noinit.}: array[LzmaStreamIoChunkSize, byte]
  var total = 0'u64
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    w.write(buf.toOpenArray(0, n - 1))
    total += uint64(n)
  w.finish()
  total

proc lzmaDecompressToSink*(data: openArray[byte]; sink: DataSink;
                           opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                           uint64 =
  ## Decompress a `.lzma` stream from memory and emit output chunks to `sink`.
  lzmaDecodeSource(initMemSource(data, "LZMA"), opts, sink)

proc lzmaDecompressToSink*(input: Stream; sink: DataSink;
                           opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                           uint64 =
  ## Decompress a `.lzma` stream read incrementally from `input`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  lzmaDecodeSource(initStreamSource(input, "LZMA"), opts, sink)

proc lzmaDecompress*(data: openArray[byte];
                     opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                     seq[byte] =
  ## Decompress a `.lzma` stream from memory.
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  discard lzmaDecompressToSink(data, sink, opts)
  outBuf

proc lzmaDecompress*(input: Stream;
                     opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                     seq[byte] =
  ## Decompress a `.lzma` stream read incrementally from `input`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  discard lzmaDecompressToSink(input, sink, opts)
  outBuf

proc lzmaDecompressToStream*(data: openArray[byte]; outStream: Stream;
                             opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                             uint64 =
  ## Decompress a `.lzma` stream from memory into `outStream`.
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  lzmaDecompressToSink(data, sink, opts)

proc lzmaDecompressToStream*(input, outStream: Stream;
                             opts: LzmaDecodeOptions = defaultLzmaDecodeOptions()):
                             uint64 =
  ## Decompress a `.lzma` stream from `input` into `outStream`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  lzmaDecompressToSink(input, sink, opts)
