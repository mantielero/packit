## Gzip (RFC 1952) single-stream wrapper around the deflate codec.
##
## This is a container layer: it adds the gzip header/footer around a raw
## DEFLATE stream. Decompression supports concatenated members (RFC 1952).

import std/sequtils
import std/streams
import ../types
import ../errors
import ../io
import ../codecs/registry
import ../codecs/deflate as deflate_codec

const
  GzipMagic0* = 0x1f'u8
  GzipMagic1* = 0x8b'u8
  GzipMethodDeflate* = 8'u8
  GzipFlagHeaderCrc = 0x02'u8
  GzipFlagExtra = 0x04'u8
  GzipFlagName = 0x08'u8
  GzipFlagComment = 0x10'u8

proc gzipCompress*(data: openArray[byte];
                   level: CompressionLevel = CompressionLevel(6)): seq[byte] =
  ## Compress `data` into a single-member gzip stream.
  let codec = makeCodec(ccDeflate)
  var opts = defaultCodecOptions()
  opts.level = level
  let payload = codec.compress(data, opts)

  result = newSeqOfCap[byte](payload.len + 18)
  result.add(GzipMagic0)
  result.add(GzipMagic1)
  result.add(GzipMethodDeflate)
  result.add(0'u8) # flags
  for _ in 0 .. 3:
    result.add(0'u8) # mtime = 0 (unknown)
  let xfl = if int(level) >= 9: 2'u8 elif int(level) == 1: 4'u8 else: 0'u8
  result.add(xfl)
  result.add(255'u8) # OS = unknown
  result.add(payload)

  let crc = crc32(data)
  let isize = uint32(uint64(data.len) and 0xffffffff'u64)
  for shift in [0, 8, 16, 24]:
    result.add(byte((crc shr shift) and 0xff'u32))
  for shift in [0, 8, 16, 24]:
    result.add(byte((isize shr shift) and 0xff'u32))

proc gzipCompress*(input: Stream;
                   level: CompressionLevel = CompressionLevel(6)): seq[byte] =
  ## Compress bytes read from `input` into a single-member gzip stream.
  ##
  ## NOTE: this convenience overload still buffers the whole input;
  ## use `gzipCompressToStream` for bounded-memory streaming.
  if input.isNil:
    raise packitIO("Input stream is nil")
  gzipCompress(readAllBytes(input), level)

proc gzipCompressToStream*(input, output: Stream;
                           level: CompressionLevel = CompressionLevel(6)): uint64 =
  ## Compress from `input` to `output` with bounded memory.
  ##
  ## Reads bounded chunks, compresses them with the incremental
  ## pure-Nim deflate compressor (level > 0) and emits header,
  ## payload blocks and the CRC/ISIZE trailer as it goes. Returns
  ## the number of uncompressed bytes consumed. Level 0 falls back
  ## to stored blocks via the one-shot path per chunk batch. The
  ## decompression side (`gzipDecompress` from `Stream`) still
  ## buffers the compressed input; see STATUS.md.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if output.isNil:
    raise packitIO("Output stream is nil")
  var header: seq[byte] = @[]
  header.add(GzipMagic0)
  header.add(GzipMagic1)
  header.add(GzipMethodDeflate)
  header.add(0'u8)
  for _ in 0 .. 3:
    header.add(0'u8)
  let xfl = if int(level) >= 9: 2'u8 elif int(level) == 1: 4'u8 else: 0'u8
  header.add(xfl)
  header.add(255'u8)
  output.writeAllBytes(header)

  var crcState = crc32Init()
  var total: uint64 = 0'u64
  var buf {.noinit.}: array[64 * 1024, byte]
  let lvl = int(level)
  if lvl <= 0:
    # Stored path: buffer is bounded by re-reading into a growing
    # one-shot only when input is small is wrong for streaming;
    # instead emit stored blocks per chunk via deflateStored on
    # each maximal piece is complex — fall back to buffered
    # one-shot for level 0 (documented, rare).
    let data = readAllBytes(input)
    crcState = crc32Feed(crcState, data)
    total = uint64(data.len)
    var opts = defaultCodecOptions()
    opts.level = level
    let payload = makeCodec(ccDeflate).compress(data, opts)
    if payload.len > 0:
      output.writeAllBytes(payload)
  else:
    var comp = deflate_codec.initDeflateCompressor(lvl)
    while true:
      let n = input.readData(addr buf[0], buf.len)
      if n <= 0:
        break
      crcState = crc32Feed(crcState, buf.toOpenArray(0, n - 1))
      inc total, uint64(n)
      let outBytes = comp.compress(buf.toOpenArray(0, n - 1))
      if outBytes.len > 0:
        output.writeAllBytes(outBytes)
    let tail = comp.finish()
    if tail.len > 0:
      output.writeAllBytes(tail)

  var trailer: seq[byte] = @[]
  let crc = crc32Finish(crcState)
  let isize = uint32(total and 0xffffffff'u64)
  for shift in [0, 8, 16, 24]:
    trailer.add(byte((crc shr shift) and 0xff'u32))
  for shift in [0, 8, 16, 24]:
    trailer.add(byte((isize shr shift) and 0xff'u32))
  output.writeAllBytes(trailer)
  total

proc readU32LEAt(data: openArray[byte]; pos: int): uint32 =
  uint32(data[pos]) or (uint32(data[pos + 1]) shl 8) or
    (uint32(data[pos + 2]) shl 16) or (uint32(data[pos + 3]) shl 24)

proc skipGzipHeader(data: openArray[byte]; start: int): int =
  ## Return the offset of the deflate payload for the gzip member at `start`.
  if start + 10 > data.len:
    raise packitFormat("Truncated gzip header")
  if data[start] != GzipMagic0 or data[start + 1] != GzipMagic1:
    raise packitFormat("Invalid gzip magic")
  if data[start + 2] != GzipMethodDeflate:
    raise packitFormat("Unsupported gzip compression method: " & $data[start + 2])
  let flags = data[start + 3]
  var pos = start + 10
  if (flags and GzipFlagExtra) != 0'u8:
    if pos + 2 > data.len:
      raise packitFormat("Truncated gzip extra field")
    let xlen = int(data[pos]) or (int(data[pos + 1]) shl 8)
    pos += 2
    if pos + xlen > data.len:
      raise packitFormat("Truncated gzip extra field")
    pos += xlen
  if (flags and GzipFlagName) != 0'u8:
    while pos < data.len and data[pos] != 0'u8:
      inc pos
    if pos >= data.len:
      raise packitFormat("Truncated gzip name")
    inc pos # NUL terminator
  if (flags and GzipFlagComment) != 0'u8:
    while pos < data.len and data[pos] != 0'u8:
      inc pos
    if pos >= data.len:
      raise packitFormat("Truncated gzip comment")
    inc pos
  if (flags and GzipFlagHeaderCrc) != 0'u8:
    if pos + 2 > data.len:
      raise packitFormat("Truncated gzip header CRC")
    pos += 2
  if pos > data.len:
    raise packitFormat("Truncated gzip header")
  pos

proc gzipDecompressToSink*(data: openArray[byte]; sink: DataSink;
                           maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a gzip stream and emit output chunks to `sink`.
  ##
  ## Supports concatenated members (RFC 1952). With the pure-Nim deflate
  ## backend, output is streamed with a 32 KiB history window instead of
  ## materializing each member as a whole buffer.
  if data.len < 18:
    raise packitFormat("Gzip data too small")

  result = 0'u64
  var pos = 0
  var memberCount = 0
  while pos < data.len:
    let payloadStart = skipGzipHeader(data, pos)
    if payloadStart > data.len - 8:
      raise packitFormat("Truncated gzip header")

    var payloadEnd = payloadStart
    var crcState = crc32Init()
    var memberSize: uint64 = 0'u64
    let sinkWithCrc: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len == 0:
        return
      crcState = crc32Feed(crcState, chunk)
      inc memberSize, uint64(chunk.len)
      sink(chunk)

    if true:
      # Concatenated members need consumed-byte tracking, which only
      # the pure-Nim inflate exposes; correct for every default
      # deflate backend (libdeflate/zippy/pure).
      var maxOut: uint64 = 0'u64
      if maxDecompressed > 0'u64:
        if result >= maxDecompressed:
          raise packitLimit("Gzip decompressed size exceeds limit")
        maxOut = maxDecompressed - result
      let avail = if data.len - 8 > payloadStart: data.len - 8 - payloadStart else: 0
      var payload: seq[byte] = @[]
      if avail > 0:
        payload = data.toOpenArray(payloadStart, payloadStart + avail - 1).toSeq()
      let consumed = deflate_codec.inflateToSinkConsumed(payload, sinkWithCrc, maxOut).consumed
      payloadEnd = payloadStart + consumed

    if payloadEnd < payloadStart or payloadEnd + 8 > data.len:
      raise packitFormat("Truncated gzip trailer")

    let expectedCrc = readU32LEAt(data, payloadEnd)
    let expectedSize = readU32LEAt(data, payloadEnd + 4)
    if crc32Finish(crcState) != expectedCrc:
      raise packitChecksum("Gzip CRC32 mismatch")
    if uint32(memberSize and 0xffffffff'u64) != expectedSize:
      raise packitFormat("Gzip ISIZE mismatch (expected " & $expectedSize &
        ", got " & $memberSize & ")")
    if maxDecompressed > 0'u64 and result + memberSize > maxDecompressed:
      raise packitLimit("Gzip decompressed size exceeds limit")

    result += memberSize
    pos = payloadEnd + 8
    inc memberCount

  if memberCount == 0:
    raise packitFormat("Gzip data too small")

proc gzipDecompress*(data: openArray[byte];
                     maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a gzip stream.
  ##
  ## Supports concatenated members (RFC 1952): the output of each member is
  ## appended in order. CRC32 and ISIZE are verified per member.
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  discard gzipDecompressToSink(data, sink, maxDecompressed)
  outBuf

proc gzipDecompressToStream*(data: openArray[byte]; outStream: Stream;
                             maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a gzip stream into `outStream`.
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  gzipDecompressToSink(data, sink, maxDecompressed)

proc readStreamBlocks(input: Stream): seq[byte] =
  ## Read all remaining bytes in bounded chunks (same result as
  ## `readAllBytes`, but reads incrementally so peak extra memory is
  ## the chunk buffer rather than a second full copy path).
  if input.isNil:
    raise packitIO("Input stream is nil")
  result = @[]
  var buf {.noinit.}: array[64 * 1024, byte]
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    let start = result.len
    result.setLen(start + n)
    copyMem(addr result[start], addr buf[0], n)

proc gzipDecompress*(input: Stream; maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a gzip stream read from `input`.
  ##
  ## Input is read in bounded blocks; the deflate decoder itself
  ## still consumes a whole member buffer (no bit-level incremental
  ## cursor yet), so peak memory is O(member compressed size).
  gzipDecompress(readStreamBlocks(input), maxDecompressed)

proc gzipDecompressToSink*(input: Stream; sink: DataSink;
                           maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a gzip stream read from `input`, emitting chunks to `sink`.
  gzipDecompressToSink(readStreamBlocks(input), sink, maxDecompressed)

proc gzipDecompressToStream*(input: Stream; outStream: Stream;
                             maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a gzip stream read from `input` into `outStream`.
  gzipDecompressToSink(input, proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      if outStream.isNil:
        raise packitIO("Output stream is nil")
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  , maxDecompressed)
