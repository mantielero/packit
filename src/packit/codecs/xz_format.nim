## XZ stream/block/index/footer wire format parsing and building.
##
## The streaming orchestrator reads bytes through its own cursor and uses
## these helpers for the structures that have fixed or self-contained sizes.
## All untrusted sizes are validated before use; no assertion is used for
## input validation.

import ../errors
import ../io
import ./xz_common
import ./xz_varint

type
  XzFooter* = object
    flags*: XzStreamFlags
    indexSize*: uint64
    backwardSizeRaw*: uint32

proc readU32LEAt*(data: openArray[byte]; pos: int): uint32 =
  uint32(data[pos]) or (uint32(data[pos + 1]) shl 8) or
    (uint32(data[pos + 2]) shl 16) or (uint32(data[pos + 3]) shl 24)

proc appendU32LE*(outp: var seq[byte]; v: uint32) =
  outp.add(byte(v and 0xff'u32))
  outp.add(byte((v shr 8) and 0xff'u32))
  outp.add(byte((v shr 16) and 0xff'u32))
  outp.add(byte((v shr 24) and 0xff'u32))

proc appendU64LE*(outp: var seq[byte]; v: uint64) =
  for i in 0 .. 7:
    outp.add(byte((v shr (8 * i)) and 0xff'u64))

proc xzRoundUp4*(v: uint64): uint64 {.inline.} =
  ## Round up to a multiple of four, checking for overflow.
  if v > high(uint64) - 3'u64:
    raise packitFormat("XZ size overflow")
  (v + 3'u64) and not 3'u64

proc xzCheckFlagsBytes*(flags: XzStreamFlags): array[2, byte] =
  [0'u8, xzCheckIdByte(flags.check)]

proc parseStreamFlagsBytes*(b0, b1: byte): XzStreamFlags =
  if b0 != 0'u8:
    raise packitFormat("Reserved XZ stream flag byte is non-zero")
  if (b1 and 0xF0'u8) != 0'u8:
    raise packitFormat("Reserved bits set in XZ stream flags")
  result.check = parseXzCheckId(b1 and 0x0F'u8)

proc xzBuildStreamHeader*(flags: XzStreamFlags): array[XzStreamHeaderSize, byte] =
  for i in 0 .. 5:
    result[i] = XzStreamMagicBytes[i]
  let fb = xzCheckFlagsBytes(flags)
  result[6] = fb[0]
  result[7] = fb[1]
  let crc = crc32([fb[0], fb[1]])
  result[8] = byte(crc and 0xff'u32)
  result[9] = byte((crc shr 8) and 0xff'u32)
  result[10] = byte((crc shr 16) and 0xff'u32)
  result[11] = byte((crc shr 24) and 0xff'u32)

proc xzParseStreamHeader*(h: openArray[byte]): XzStreamFlags =
  ## Validate a complete 12-byte Stream Header.
  if h.len < XzStreamHeaderSize:
    raise packitFormat("Truncated XZ stream header")
  for i in 0 .. 5:
    if h[i] != XzStreamMagicBytes[i]:
      raise packitFormat("Invalid XZ stream header magic")
  let storedCrc = readU32LEAt(h, 8)
  let calcCrc = crc32([h[6], h[7]])
  if storedCrc != calcCrc:
    raise packitChecksum("XZ stream header CRC32 mismatch")
  parseStreamFlagsBytes(h[6], h[7])

proc xzBuildFooter*(flags: XzStreamFlags; indexSize: uint64): seq[byte] =
  if indexSize == 0'u64 or indexSize > XzMaxIndexSize or
      (indexSize and 3'u64) != 0'u64:
    raise packitFormat("Invalid XZ index size for footer")
  if indexSize div 4'u64 > uint64(high(uint32)) + 1'u64:
    raise packitFormat("XZ index is too large for Backward Size")
  let stored = uint32(indexSize div 4'u64 - 1'u64)
  let fb = xzCheckFlagsBytes(flags)
  var body: seq[byte] = @[]
  appendU32LE(body, stored)
  body.add(fb[0])
  body.add(fb[1])
  let crc = crc32(body)
  result = newSeqOfCap[byte](12)
  appendU32LE(result, crc)
  for b in body:
    result.add(b)
  result.add(XzFooterMagicBytes[0])
  result.add(XzFooterMagicBytes[1])

proc xzParseFooter*(ftr: openArray[byte]): XzFooter =
  ## Validate a complete 12-byte Stream Footer.
  if ftr.len < XzStreamFooterSize:
    raise packitFormat("Truncated XZ stream footer")
  if ftr[10] != XzFooterMagicBytes[0] or ftr[11] != XzFooterMagicBytes[1]:
    raise packitFormat("Invalid XZ stream footer magic")
  let storedCrc = readU32LEAt(ftr, 0)
  let calcCrc = crc32(ftr[4 .. 9])
  if storedCrc != calcCrc:
    raise packitChecksum("XZ stream footer CRC32 mismatch")
  let storedBackward = readU32LEAt(ftr, 4)
  let indexSize = (uint64(storedBackward) + 1'u64) * 4'u64
  result.flags = parseStreamFlagsBytes(ftr[8], ftr[9])
  result.indexSize = indexSize
  result.backwardSizeRaw = storedBackward

proc xzParseBlockHeader*(h: openArray[byte]): XzBlockHeader =
  ## Parse and validate one complete Block Header (including its CRC32).
  if h.len < 8 or h.len > XzMaxBlockHeaderSize:
    raise packitFormat("Invalid XZ block header size")
  if h[0] == 0'u8:
    raise packitFormat("Index indicator found where a block header was expected")
  let declaredSize = (int(h[0]) + 1) * 4
  if declaredSize != h.len:
    raise packitFormat("XZ block header size field does not match header length")
  let contentEnd = h.len - 4
  let storedCrc = readU32LEAt(h, contentEnd)
  let calcCrc = crc32(h.toOpenArray(0, contentEnd - 1))
  if storedCrc != calcCrc:
    raise packitChecksum("XZ block header CRC32 mismatch")

  var pos = 1
  let flags = h[pos]
  inc pos
  if (flags and 0x3C'u8) != 0'u8:
    raise packitFormat("Reserved bits set in XZ block flags")
  let numFilters = int(flags and 0x03'u8) + 1
  let hasComp = (flags and 0x40'u8) != 0'u8
  let hasUncomp = (flags and 0x80'u8) != 0'u8
  result.headerSize = h.len
  result.hasCompressedSize = hasComp
  result.hasUncompressedSize = hasUncomp

  var content = newSeq[byte](contentEnd)
  for i in 0 ..< contentEnd:
    content[i] = h[i]
  if hasComp:
    result.compressedSize = decodeXzVarint(content, pos)
    if result.compressedSize == 0'u64:
      raise packitFormat("XZ block compressed size is zero")
  if hasUncomp:
    result.uncompressedSize = decodeXzVarint(content, pos)

  result.filters = newSeq[XzFilter](numFilters)
  for i in 0 ..< numFilters:
    let fid = decodeXzVarint(content, pos)
    if fid >= 0x4000_0000_0000_0000'u64:
      raise packitFormat("Reserved internal XZ filter ID in block header")
    let propsLen = decodeXzVarint(content, pos)
    if propsLen > uint64(contentEnd - pos):
      raise packitFormat("XZ filter properties exceed block header")
    let n = int(propsLen)
    var props = newSeq[byte](n)
    for j in 0 ..< n:
      props[j] = content[pos + j]
    pos += n
    result.filters[i] = XzFilter(id: XzFilterId(fid), properties: props)

  while pos < contentEnd:
    if content[pos] != 0'u8:
      raise packitFormat("Non-zero XZ block header padding")
    inc pos

  validateXzFilterChain(result.filters)

proc xzBuildBlockHeader*(filters: openArray[XzFilter];
                         hasCompressedSize: bool; compressedSize: uint64;
                         hasUncompressedSize: bool;
                         uncompressedSize: uint64): seq[byte] =
  ## Build a complete Block Header (including CRC32).
  validateXzFilterChain(filters)
  if filters.len > XzMaxFilters:
    raise packitFormat("XZ block has too many filters")
  if hasCompressedSize and compressedSize == 0'u64:
    raise packitFormat("XZ block compressed size cannot be zero")
  var flags = byte(filters.len - 1)
  if hasCompressedSize:
    flags = flags or 0x40'u8
  if hasUncompressedSize:
    flags = flags or 0x80'u8
  var content: seq[byte] = @[]
  content.add(0'u8) # placeholder for header size
  content.add(flags)
  if hasCompressedSize:
    writeXzVarint(compressedSize, content)
  if hasUncompressedSize:
    writeXzVarint(uncompressedSize, content)
  for f in filters:
    writeXzVarint(uint64(f.id), content)
    writeXzVarint(uint64(f.properties.len), content)
    for b in f.properties:
      content.add(b)
  while (content.len mod 4) != 0:
    content.add(0'u8)
  let headerSize = content.len + 4
  if headerSize > XzMaxBlockHeaderSize:
    raise packitFormat("XZ block header exceeds 1024 bytes")
  content[0] = byte(headerSize div 4 - 1)
  let crc = crc32(content)
  result = content
  appendU32LE(result, crc)

proc xzBuildIndex*(records: openArray[XzIndexRecord]): seq[byte] =
  ## Build a complete Index field (indicator, records, padding, CRC32).
  var content: seq[byte] = @[]
  content.add(0'u8) # Index Indicator
  writeXzVarint(uint64(records.len), content)
  for rec in records:
    if rec.unpaddedSize < 5'u64:
      raise packitFormat("XZ index record has invalid unpadded size")
    writeXzVarint(rec.unpaddedSize, content)
    writeXzVarint(rec.uncompressedSize, content)
  while (content.len mod 4) != 0:
    content.add(0'u8)
  let crc = crc32(content)
  result = content
  appendU32LE(result, crc)
  if result.len > int(XzMaxIndexSize) and XzMaxIndexSize <= uint64(high(int)):
    raise packitFormat("XZ index is too large")

proc xzValidateIndexRecord*(rec: XzIndexRecord) =
  if rec.unpaddedSize < 5'u64:
    raise packitFormat("XZ index record has invalid unpadded size")
