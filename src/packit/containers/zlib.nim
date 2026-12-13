## Zlib (RFC 1950) single-stream wrapper around the deflate codec.
##
## This is a container layer: it adds the 2-byte zlib header and the
## big-endian Adler-32 trailer around a raw DEFLATE stream.

import std/sequtils
import ../types
import ../errors
import ../io
import ../codecs/registry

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

proc readU32BEAt(data: openArray[byte]; pos: int): uint32 =
  (uint32(data[pos]) shl 24) or (uint32(data[pos + 1]) shl 16) or
    (uint32(data[pos + 2]) shl 8) or uint32(data[pos + 3])

proc zlibDecompress*(data: openArray[byte];
                     maxDecompressed: uint64 = 0'u64): seq[byte] =
  ## Decompress a zlib stream.
  ##
  ## Verifies the header, Adler-32 checksum, and rejects preset dictionaries
  ## (FDICT), which are not supported.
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
  result = codec.decompress(payload, opts)

  let expected = readU32BEAt(data, payloadEnd)
  if adler32(result) != expected:
    raise packitChecksum("Zlib Adler-32 mismatch")
