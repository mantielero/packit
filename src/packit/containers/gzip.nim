## Gzip (RFC 1952) single-stream wrapper around the deflate codec.
##
## This is a container layer: it adds the gzip header/footer around a raw
## DEFLATE stream. Only single-member files are supported.

import std/sequtils
import ../types
import ../errors
import ../io
import ../codecs/registry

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

proc readU32LEAt(data: openArray[byte]; pos: int): uint32 =
  uint32(data[pos]) or (uint32(data[pos + 1]) shl 8) or
    (uint32(data[pos + 2]) shl 16) or (uint32(data[pos + 3]) shl 24)

proc gzipDecompress*(data: openArray[byte];
                     maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a single-member gzip stream.
  ##
  ## Verifies the gzip CRC32 and ISIZE fields. Raises `PackitFormatError` for
  ## malformed headers/trailers and `PackitCodecError` for deflate failures.
  if data.len < 18:
    raise packitFormat("Gzip data too small")
  if data[0] != GzipMagic0 or data[1] != GzipMagic1:
    raise packitFormat("Invalid gzip magic")
  if data[2] != GzipMethodDeflate:
    raise packitFormat("Unsupported gzip compression method: " & $data[2])
  let flags = data[3]
  var pos = 10
  if (flags and GzipFlagExtra) != 0'u8:
    if pos + 2 > data.len - 8:
      raise packitFormat("Truncated gzip extra field")
    let xlen = int(data[pos]) or (int(data[pos + 1]) shl 8)
    pos += 2 + xlen
  if (flags and GzipFlagName) != 0'u8:
    while pos < data.len - 8 and data[pos] != 0'u8:
      inc pos
    inc pos # NUL terminator
  if (flags and GzipFlagComment) != 0'u8:
    while pos < data.len - 8 and data[pos] != 0'u8:
      inc pos
    inc pos
  if (flags and GzipFlagHeaderCrc) != 0'u8:
    pos += 2

  if pos > data.len - 8:
    raise packitFormat("Truncated gzip header")

  let payloadEnd = data.len - 8
  let codec = makeCodec(ccDeflate)
  var opts = defaultCodecOptions()
  opts.maxDecompressedSize = maxDecompressed
  var payload: seq[byte] = @[]
  if payloadEnd > pos:
    payload = data.toOpenArray(pos, payloadEnd - 1).toSeq()
  result = codec.decompress(payload, opts)

  let expectedCrc = readU32LEAt(data, payloadEnd)
  let expectedSize = readU32LEAt(data, payloadEnd + 4)
  if crc32(result) != expectedCrc:
    raise packitChecksum("Gzip CRC32 mismatch")
  if uint32(uint64(result.len) and 0xffffffff'u64) != expectedSize:
    raise packitFormat("Gzip ISIZE mismatch (expected " & $expectedSize &
      ", got " & $result.len & ")")
