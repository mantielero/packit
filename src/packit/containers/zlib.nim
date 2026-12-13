## Zlib (RFC 1950) single-stream wrapper around the deflate codec.
##
## This is a container layer: it adds the 2-byte zlib header and the
## big-endian Adler-32 trailer around a raw DEFLATE stream.

import std/sequtils
import std/streams
import ../types
import ../errors
import ../io
import ../codecs/registry
import ../codecs/deflate as deflate_codec

const
  ZlibMethodDeflate* = 8'u8
  ZlibDefaultCmf* = 0x78'u8
  ZlibFlagDict* = 0x20'u8

proc zlibCompress*(data: openArray[byte];
                   level: CompressionLevel = CompressionLevel(6)): seq[byte] =
  ## Compress `data` into a zlib stream.
  let codec = makeCodec(ccDeflate)
  var opts = defaultCodecOptions()
  opts.level = level
  let payload = codec.compress(data, opts)

  let cmf = ZlibDefaultCmf
  var flg =
    if int(level) <= 1: 0'u8
    elif int(level) <= 5: 0x40'u8
    elif int(level) <= 6: 0x80'u8
    else: 0xc0'u8
  let check = uint32(cmf) * 256'u32 + uint32(flg)
  flg = flg or uint8((31'u32 - (check mod 31'u32)) mod 31'u32)

  result = newSeqOfCap[byte](payload.len + 6)
  result.add(cmf)
  result.add(flg)
  result.add(payload)
  let adler = adler32(data)
  result.add(byte((adler shr 24) and 0xff'u32))
  result.add(byte((adler shr 16) and 0xff'u32))
  result.add(byte((adler shr 8) and 0xff'u32))
  result.add(byte(adler and 0xff'u32))

proc zlibCompress*(input: Stream;
                   level: CompressionLevel = CompressionLevel(6)): seq[byte] =
  ## Compress bytes read from `input` into a zlib stream.
  ##
  ## NOTE: this overload still buffers the whole input; use
  ## `zlibCompressToStream` for bounded-memory streaming.
  if input.isNil:
    raise packitIO("Input stream is nil")
  zlibCompress(readAllBytes(input), level)

const Adler32Mod = 65521'u32

proc adler32Feed(state: uint32; data: openArray[byte]): uint32 =
  var a = state and 0xffff'u32
  var b = (state shr 16) and 0xffff'u32
  var i = 0
  while i < data.len:
    let stop = min(i + 5552, data.len)
    while i < stop:
      a += uint32(data[i])
      b += a
      inc i
    a = a mod Adler32Mod
    b = b mod Adler32Mod
  (b shl 16) or a


proc zlibCompressToStream*(input, output: Stream;
                           level: CompressionLevel = CompressionLevel(6)): uint64 =
  ## Compress from `input` to `output` with bounded memory.
  ##
  ## Mirrors `gzipCompressToStream`: incremental pure-Nim deflate
  ## (level > 0) between the 2-byte header and the Adler-32 trailer,
  ## checking the running Adler per chunk.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if output.isNil:
    raise packitIO("Output stream is nil")
  let cmf = ZlibDefaultCmf
  var flg =
    if int(level) <= 1: 0'u8
    elif int(level) <= 5: 0x40'u8
    elif int(level) <= 6: 0x80'u8
    else: 0xc0'u8
  let check = uint32(cmf) * 256'u32 + uint32(flg)
  flg = flg or uint8((31'u32 - (check mod 31'u32)) mod 31'u32)
  output.writeAllBytes(@[cmf, flg])

  var adler: uint32 = 1'u32
  var total: uint64 = 0'u64
  var buf {.noinit.}: array[64 * 1024, byte]
  let lvl = int(level)
  if lvl <= 0:
    let data = readAllBytes(input)
    adler = adler32Feed(adler, data)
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
      adler = adler32Feed(adler, buf.toOpenArray(0, n - 1))
      inc total, uint64(n)
      let outBytes = comp.compress(buf.toOpenArray(0, n - 1))
      if outBytes.len > 0:
        output.writeAllBytes(outBytes)
    let tail = comp.finish()
    if tail.len > 0:
      output.writeAllBytes(tail)

  output.writeAllBytes(@[
    byte((adler shr 24) and 0xff'u32),
    byte((adler shr 16) and 0xff'u32),
    byte((adler shr 8) and 0xff'u32),
    byte(adler and 0xff'u32)])
  total

proc readU32BEAt(data: openArray[byte]; pos: int): uint32 =
  (uint32(data[pos]) shl 24) or (uint32(data[pos + 1]) shl 16) or
    (uint32(data[pos + 2]) shl 8) or uint32(data[pos + 3])

proc zlibDecompressToSink*(data: openArray[byte]; sink: DataSink;
                           maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a zlib stream and emit output chunks to `sink`.
  ##
  ## Verifies the header and Adler-32 checksum. Output is streamed through the
  ## codec's `decompressToSink` (bounded for the pure-Nim deflate backend).
  if data.len < 6:
    raise packitFormat("Zlib data too small")
  let cmf = data[0]
  let flg = data[1]
  if (uint32(cmf) * 256'u32 + uint32(flg)) mod 31'u32 != 0'u32:
    raise packitFormat("Invalid zlib header check")
  if (cmf and 0x0f'u8) != ZlibMethodDeflate:
    raise packitFormat("Unsupported zlib compression method")
  if (cmf shr 4) > 7'u8:
    raise packitFormat("Invalid zlib window size")
  if (flg and ZlibFlagDict) != 0'u8:
    raise packitUnsupported("Zlib preset dictionaries are not supported")

  let payloadEnd = data.len - 4
  let codec = makeCodec(ccDeflate)
  var opts = defaultCodecOptions()
  opts.maxDecompressedSize = maxDecompressed
  var payload: seq[byte] = @[]
  if payloadEnd > 2:
    payload = data.toOpenArray(2, payloadEnd - 1).toSeq()

  var adler: uint32 = 1'u32
  var total: uint64 = 0'u64
  let sinkWithAdler: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len == 0:
      return
    adler = adler32Feed(adler, chunk)
    inc total, uint64(chunk.len)
    sink(chunk)
  discard codec.decompressToSink(payload, sinkWithAdler, opts)

  let expected = readU32BEAt(data, payloadEnd)
  if adler != expected:
    raise packitChecksum("Zlib Adler-32 mismatch")
  result = total

proc zlibDecompress*(data: openArray[byte];
                     maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a zlib stream.
  ##
  ## Verifies the header, Adler-32 checksum, and rejects preset dictionaries
  ## (FDICT), which are not supported.
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  discard zlibDecompressToSink(data, sink, maxDecompressed)
  outBuf

proc zlibDecompressToStream*(data: openArray[byte]; outStream: Stream;
                             maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a zlib stream into `outStream`.
  if outStream.isNil:
    raise packitIO("Output stream is nil")
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  zlibDecompressToSink(data, sink, maxDecompressed)

proc readStreamBlocksZ(input: Stream): seq[byte] =
  ## Bounded-block read (see gzip.nim `readStreamBlocks`).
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

proc zlibDecompress*(input: Stream; maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a zlib stream read from `input`.
  ##
  ## Input is read in bounded blocks; the decoder still consumes a
  ## whole-member buffer (no bit-level incremental cursor yet).
  zlibDecompress(readStreamBlocksZ(input), maxDecompressed)

proc zlibDecompressToSink*(input: Stream; sink: DataSink;
                           maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a zlib stream read from `input`, emitting chunks to `sink`.
  zlibDecompressToSink(readStreamBlocksZ(input), sink, maxDecompressed)

proc zlibDecompressToStream*(input: Stream; outStream: Stream;
                             maxDecompressed: uint64 = 0'u64): uint64 =
  ## Decompress a zlib stream read from `input` into `outStream`.
  zlibDecompressToSink(input, proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      if outStream.isNil:
        raise packitIO("Output stream is nil")
      outStream.writeData(unsafeAddr chunk[0], chunk.len)
  , maxDecompressed)
