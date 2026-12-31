## XZ container (`.xz`) compression and decompression.
##
## XZ is a top-level stream format built on the LZMA2 codec and optional
## Delta/BCJ filters. Decoding supports concatenated streams and stream
## padding; encoding emits one or more blocks, an index and a footer.
## Memory use is bounded by the block size, the LZMA2 dictionary and the
## index records.

import std/streams
import ../errors
import ../io
import ../codecs/codec_base
import ../codecs/xz_common
import ../codecs/xz_input
import ../codecs/xz_dec
import ../codecs/xz_enc
import ../codecs/xz_index
import ../codecs/xz_parallel

export xz_common

const XzStreamChunkSize = 64 * 1024

proc xzStreamInfo*(data: openArray[byte]): XzStreamInfo =
  ## Parse and validate XZ stream/block/index metadata without decompressing.
  ##
  ## Returns the concatenated block records, per-block details (offsets,
  ## header/compressed/uncompressed sizes, filters and check IDs), total
  ## stream sizes and stream padding. Malformed input raises PackitError.
  parseXzStreamInfo(data)

proc xzCompress*(data: openArray[byte];
                 opts: XzOptions = defaultXzOptions()): seq[byte] =
  ## Compress `data` into an XZ stream.
  if opts.workers > 1:
    return xzCompressMemoryParallel(data, opts)
  var ss = newStringStream()
  var w = initXzStreamWriter(ss, opts)
  w.write(data)
  w.finish()
  let s = ss.data
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc xzCompress*(input: Stream;
                 opts: XzOptions = defaultXzOptions()): seq[byte] =
  ## Compress all bytes read from `input` into an XZ stream.
  ##
  ## NOTE: this convenience overload buffers the whole input; use
  ## `xzCompressToStream` for bounded-memory streaming.
  if input.isNil:
    raise packitIO("Input stream is nil")
  xzCompress(readAllBytes(input), opts)

proc xzCompressToStream*(input, output: Stream;
                         opts: XzOptions = defaultXzOptions()): uint64 =
  ## Compress from `input` to `output` with bounded memory.
  ##
  ## Returns the number of uncompressed bytes consumed.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if output.isNil:
    raise packitIO("Output stream is nil")
  if opts.workers > 1:
    return xzCompressToStreamParallel(input, output, opts)
  var w = initXzStreamWriter(output, opts)
  var buf {.noinit.}: array[XzStreamChunkSize, byte]
  var total = 0'u64
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    w.write(buf.toOpenArray(0, n - 1))
    total += uint64(n)
  w.finish()
  total

proc xzDecompressToSink*(data: openArray[byte]; sink: DataSink;
                         opts: XzDecodeOptions = defaultXzDecodeOptions()):
                         uint64 =
  ## Decompress an XZ stream from memory and emit output chunks to `sink`.
  if opts.workers > 1:
    let decoded = xzDecodeMemoryParallel(data, opts)
    if decoded.len > 0:
      sink(decoded)
    return uint64(decoded.len)
  xzDecodeSource(initMemSource(data), opts, sink).bytesWritten

proc xzDecompressToSink*(input: Stream; sink: DataSink;
                         opts: XzDecodeOptions = defaultXzDecodeOptions()):
                         uint64 =
  ## Decompress an XZ stream read incrementally from `input`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  xzDecodeSource(initStreamSource(input), opts, sink).bytesWritten

proc xzDecompress*(data: openArray[byte];
                   opts: XzDecodeOptions = defaultXzDecodeOptions()):
                   seq[byte] =
  ## Decompress an XZ stream from memory.
  if opts.workers > 1:
    xzDecodeMemoryParallel(data, opts)
  else:
    xzDecodeMemory(data, opts)

proc xzDecompress*(input: Stream;
                   opts: XzDecodeOptions = defaultXzDecodeOptions()):
                   seq[byte] =
  ## Decompress an XZ stream read incrementally from `input`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  discard xzDecompressToSink(input, sink, opts)
  outBuf

proc xzDecompressToStream*(data: openArray[byte]; outStream: Stream;
                           opts: XzDecodeOptions = defaultXzDecodeOptions()):
                           uint64 =
  ## Decompress an XZ stream from memory into `outStream`.
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  xzDecompressToSink(data, sink, opts)

proc xzDecompressToStream*(input, outStream: Stream;
                           opts: XzDecodeOptions = defaultXzDecodeOptions()):
                           uint64 =
  ## Decompress an XZ stream from `input` into `outStream`.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  xzDecompressToSink(input, sink, opts)
