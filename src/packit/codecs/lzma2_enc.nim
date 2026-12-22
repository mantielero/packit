## LZMA2 chunk encoder.
##
## Feeds input slices through the LZMA encoder and emits valid LZMA2 chunks
## with the required reset flags. Compressed chunks are limited to 64 KiB of
## compressed data and 2 MiB of uncompressed data; when compression does not
## fit, the slice is emitted as uncompressed LZMA2 chunks (max 64 KiB each).
## Dictionary and model state persist across chunks per the LZMA2 format.

import ../errors
import ./lzma_enc

const
  ## LZMA2 limits from the format specification.
  Lzma2MaxUncompressedSize* = 2 * 1024 * 1024
  Lzma2MaxCompressedSize* = 64 * 1024
  Lzma2MaxUncompressedChunkSize* = 64 * 1024
  ## Uncompressed bytes fed per compressed chunk. Keeping this at 64 KiB
  ## lets us fall back to uncompressed chunks when compression does not pay
  ## off without losing the rest of a larger slice.
  Lzma2EncodeSliceSize* = 64 * 1024

type
  Lzma2Encoder* = object
    dictSize*: uint32
    level*: int
    dictResetDone*: bool
    propsSent*: bool
    finished*: bool
    lzma*: LzmaEncoder

proc initLzma2Encoder*(dictSize: uint32; level: int;
                       maxMemoryUsage: uint64): Lzma2Encoder =
  if level < 0 or level > 9:
    raise packitFormat("XZ compression level must be in 0..9")
  if dictSize == 0'u32:
    raise packitFormat("LZMA2 dictionary size cannot be zero")
  result.dictSize = dictSize
  result.level = level
  result.dictResetDone = false
  result.propsSent = false
  result.finished = false
  result.lzma = initLzmaEncoder(dictSize, level, maxMemoryUsage)

proc emitUncompressedChunk(enc: var Lzma2Encoder; piece: openArray[byte];
                           outp: var seq[byte]) =
  if piece.len == 0 or piece.len > Lzma2MaxUncompressedChunkSize:
    raise packitCodec("Invalid uncompressed LZMA2 chunk size")
  let control =
    if not enc.dictResetDone:
      enc.dictResetDone = true
      0x01'u8
    else:
      0x02'u8
  let sizeMinus1 = uint32(piece.len - 1)
  outp.add(control)
  outp.add(byte((sizeMinus1 shr 8) and 0xFF'u32))
  outp.add(byte(sizeMinus1 and 0xFF'u32))
  for b in piece:
    outp.add(b)

proc emitCompressedChunk(enc: var Lzma2Encoder; slice: openArray[byte];
                         raw: openArray[byte]; outp: var seq[byte]) =
  if slice.len == 0 or slice.len > Lzma2MaxUncompressedSize:
    raise packitCodec("Invalid compressed LZMA2 chunk uncompressed size")
  if raw.len == 0 or raw.len > Lzma2MaxCompressedSize:
    raise packitCodec("Invalid compressed LZMA2 chunk compressed size")
  var controlBase: byte
  var includeProps = false
  if not enc.dictResetDone:
    controlBase = 0xE0'u8
    enc.dictResetDone = true
    enc.propsSent = true
    includeProps = true
  elif not enc.propsSent:
    controlBase = 0xC0'u8
    enc.propsSent = true
    includeProps = true
  else:
    controlBase = 0x80'u8

  let uMinus1 = uint64(slice.len - 1)
  let cMinus1 = uint64(raw.len - 1)
  let control = controlBase or byte((uMinus1 shr 16) and 0x1F'u64)
  outp.add(control)
  outp.add(byte((uMinus1 shr 8) and 0xFF'u64))
  outp.add(byte(uMinus1 and 0xFF'u64))
  outp.add(byte((cMinus1 shr 8) and 0xFF'u64))
  outp.add(byte(cMinus1 and 0xFF'u64))
  if includeProps:
    outp.add(enc.lzma.propsByte)
  for b in raw:
    outp.add(b)

proc compressChunk*(enc: var Lzma2Encoder; input: openArray[byte]): seq[byte] =
  ## Encode all bytes of ``input`` as one or more LZMA2 chunks.
  if enc.finished:
    raise packitCodec("LZMA2 encoder used after finish")
  result = @[]
  var off = 0
  while off < input.len:
    let take = min(input.len - off, Lzma2EncodeSliceSize)
    var compressedOk = false
    var raw: seq[byte] = @[]
    if enc.level > 0:
      let res = enc.lzma.tryEncodeChunk(
        input.toOpenArray(off, off + take - 1))
      if res.compressed and res.data.len > 0 and
          res.data.len <= Lzma2MaxCompressedSize and res.data.len < take:
        compressedOk = true
        raw = res.data
    if compressedOk:
      enc.emitCompressedChunk(input.toOpenArray(off, off + take - 1),
                              raw, result)
    else:
      var pi = 0
      while pi < take:
        let n = min(take - pi, Lzma2MaxUncompressedChunkSize)
        enc.emitUncompressedChunk(
          input.toOpenArray(off + pi, off + pi + n - 1), result)
        pi += n
    off += take

proc finish*(enc: var Lzma2Encoder): seq[byte] =
  ## Emit the LZMA2 end marker (0x00).
  if enc.finished:
    return @[]
  enc.finished = true
  @[0x00'u8]
