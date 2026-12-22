## XZ wire-format builders, parsers and validation rules.

import std/unittest
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
import packit/codecs/xz_varint

proc writeU32LE(data: var openArray[byte]; pos: int; value: uint32) =
  data[pos] = byte(value and 0xff'u32)
  data[pos + 1] = byte((value shr 8) and 0xff'u32)
  data[pos + 2] = byte((value shr 16) and 0xff'u32)
  data[pos + 3] = byte((value shr 24) and 0xff'u32)

proc readU32LE(data: openArray[byte]; pos: int): uint32 =
  uint32(data[pos]) or (uint32(data[pos + 1]) shl 8) or
    (uint32(data[pos + 2]) shl 16) or (uint32(data[pos + 3]) shl 24)

proc fixBlockHeaderCrc(h: var seq[byte]) =
  let crc = crc32(h.toOpenArray(0, h.len - 5))
  writeU32LE(h, h.len - 4, crc)

proc rawBlockHeader(filters: openArray[tuple[id: uint64, props: seq[byte]]];
                    flagsExtra: byte = 0'u8;
                    declaredComp: uint64 = 0'u64;
                    declaredUncomp: uint64 = 0'u64;
                    includeComp: bool = false;
                    includeUncomp: bool = false): seq[byte] =
  var content: seq[byte] = @[0'u8]
  var flags = byte((filters.len - 1) and 3)
  if includeComp:
    flags = flags or 0x40'u8
    flags = flags or flagsExtra
  elif includeUncomp:
    flags = flags or 0x80'u8
    flags = flags or flagsExtra
  else:
    flags = flags or flagsExtra
  content.add(flags)
  if includeComp:
    writeXzVarint(declaredComp, content)
  if includeUncomp:
    writeXzVarint(declaredUncomp, content)
  for f in filters:
    writeXzVarint(f.id, content)
    writeXzVarint(uint64(f.props.len), content)
    for b in f.props:
      content.add(b)
  while (content.len mod 4) != 0:
    content.add(0'u8)
  let headerSize = content.len + 4
  content[0] = byte(headerSize div 4 - 1)
  let crc = crc32(content)
  result = content
  result.add(byte(crc and 0xff'u32))
  result.add(byte((crc shr 8) and 0xff'u32))
  result.add(byte((crc shr 16) and 0xff'u32))
  result.add(byte((crc shr 24) and 0xff'u32))

proc lzma2Filter(prop: byte = 0'u8): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[prop])

proc deltaFilter(dist: byte = 3'u8): XzFilter =
  XzFilter(id: XzFilterDelta, properties: @[dist])

proc bcjFilter(id: XzFilterId; start: uint32 = 0'u32; withProps = false): XzFilter =
  if withProps:
    XzFilter(id: id, properties: @[
      byte(start and 0xff'u32), byte((start shr 8) and 0xff'u32),
      byte((start shr 16) and 0xff'u32), byte((start shr 24) and 0xff'u32)])
  else:
    XzFilter(id: id, properties: @[])

suite "XZ format":
  test "stream header build/parse and validation":
    for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
      let flags = XzStreamFlags(check: checkId)
      let h = xzBuildStreamHeader(flags)
      check h.len == 12
      check h[0] == 0xfd'u8 and h[1] == 0x37'u8 and h[2] == 0x7a'u8
      check h[3] == 0x58'u8 and h[4] == 0x5a'u8 and h[5] == 0x00'u8
      check h[6] == 0'u8
      check h[7] == xzCheckIdByte(checkId)
      let parsed = xzParseStreamHeader(h)
      check parsed.check == checkId

    var badMagic = xzBuildStreamHeader(XzStreamFlags(check: xcCrc64))
    badMagic[0] = 0'u8
    expect PackitFormatError:
      discard xzParseStreamHeader(badMagic)

    var badCrc = xzBuildStreamHeader(XzStreamFlags(check: xcCrc64))
    badCrc[8] = badCrc[8] xor 0x01'u8
    expect PackitChecksumError:
      discard xzParseStreamHeader(badCrc)

    var reserved = xzBuildStreamHeader(XzStreamFlags(check: xcCrc64))
    reserved[6] = 0x01'u8
    writeU32LE(reserved, 8, crc32(reserved.toOpenArray(6, 7)))
    expect PackitFormatError:
      discard xzParseStreamHeader(reserved)

    reserved = xzBuildStreamHeader(XzStreamFlags(check: xcCrc64))
    reserved[7] = 0x14'u8
    writeU32LE(reserved, 8, crc32(reserved.toOpenArray(6, 7)))
    expect PackitFormatError:
      discard xzParseStreamHeader(reserved)

    # Reserved/unsupported Check ID (2) with a valid header CRC.
    var unsupported = xzBuildStreamHeader(XzStreamFlags(check: xcCrc64))
    unsupported[7] = 0x02'u8
    writeU32LE(unsupported, 8, crc32(unsupported.toOpenArray(6, 7)))
    expect PackitUnsupportedError:
      discard xzParseStreamHeader(unsupported)

    expect PackitFormatError:
      discard xzParseStreamHeader(unsupported.toOpenArray(0, 10))

  test "stream footer build/parse and validation":
    for idxSize in [8'u64, 12'u64, 1024'u64]:
      let flags = XzStreamFlags(check: xcSha256)
      let f = xzBuildFooter(flags, idxSize)
      check f.len == 12
      check f[10] == 0x59'u8 and f[11] == 0x5a'u8
      let parsed = xzParseFooter(f)
      check parsed.flags.check == xcSha256
      check parsed.indexSize == idxSize
      check parsed.backwardSizeRaw == uint32(idxSize div 4 - 1)

    expect PackitFormatError:
      discard xzBuildFooter(XzStreamFlags(check: xcNone), 0'u64)
    expect PackitFormatError:
      discard xzBuildFooter(XzStreamFlags(check: xcNone), 10'u64)

    var f = xzBuildFooter(XzStreamFlags(check: xcCrc64), 16'u64)
    f[10] = 0'u8
    expect PackitFormatError:
      discard xzParseFooter(f)
    f = xzBuildFooter(XzStreamFlags(check: xcCrc64), 16'u64)
    f[0] = f[0] xor 0xff'u8
    expect PackitChecksumError:
      discard xzParseFooter(f)
    f = xzBuildFooter(XzStreamFlags(check: xcCrc64), 16'u64)
    f[9] = 0x14'u8
    writeU32LE(f, 0, crc32(f.toOpenArray(4, 9)))
    expect PackitFormatError:
      discard xzParseFooter(f)
    expect PackitFormatError:
      discard xzParseFooter(f.toOpenArray(0, 10))

  test "block header build/parse with filters and declared sizes":
    let f1 = @[lzma2Filter(0'u8)]
    let h1 = xzBuildBlockHeader(f1, false, 0'u64, false, 0'u64)
    check h1.len mod 4 == 0
    let p1 = xzParseBlockHeader(h1)
    check p1.headerSize == h1.len
    check not p1.hasCompressedSize
    check not p1.hasUncompressedSize
    check p1.filters.len == 1
    check p1.filters[0].id == XzFilterLZMA2
    check p1.filters[0].properties == @[0'u8]

    let chain = @[deltaFilter(5'u8), bcjFilter(XzFilterX86),
                  lzma2Filter(40'u8)]
    let h2 = xzBuildBlockHeader(chain, true, 123456'u64, true, 987654'u64)
    let p2 = xzParseBlockHeader(h2)
    check p2.hasCompressedSize
    check p2.compressedSize == 123456'u64
    check p2.hasUncompressedSize
    check p2.uncompressedSize == 987654'u64
    check p2.filters.len == 3
    check p2.filters[0].id == XzFilterDelta
    check p2.filters[0].properties == @[5'u8]
    check p2.filters[1].id == XzFilterX86
    check p2.filters[1].properties.len == 0
    check p2.filters[2].id == XzFilterLZMA2
    check xzDeltaDistance(p2.filters[0]) == 6
    check xzLzma2DictSize(p2.filters[2].properties[0]) == 0xFFFF_FFFF'u32

    # BCJ start offset properties roundtrip.
    let h3 = xzBuildBlockHeader(@[bcjFilter(XzFilterARM64, 4096'u32, true),
                                   lzma2Filter()], false, 0'u64, false, 0'u64)
    let p3 = xzParseBlockHeader(h3)
    check xzBcjStartOffset(p3.filters[0]) == 4096'u32

    # CRC and reserved-flag failures.
    var bad = h1
    bad[^1] = bad[^1] xor 0x01'u8
    expect PackitChecksumError:
      discard xzParseBlockHeader(bad)

    var reserved = h1
    reserved[1] = reserved[1] or 0x04'u8
    fixBlockHeaderCrc(reserved)
    expect PackitFormatError:
      discard xzParseBlockHeader(reserved)

    var nonZeroPad = h1
    # Content is [size, flags, filter-id, props-len, props, pad...]; the
    # LZMA2-only header has 3 padding bytes before the 4-byte CRC.
    nonZeroPad[5] = 0x01'u8
    fixBlockHeaderCrc(nonZeroPad)
    expect PackitFormatError:
      discard xzParseBlockHeader(nonZeroPad)

    var wrongSize = h1
    wrongSize[0] = wrongSize[0] + 1'u8
    expect PackitFormatError:
      discard xzParseBlockHeader(wrongSize)

    var zeroFirst = h1
    zeroFirst[0] = 0'u8
    expect PackitFormatError:
      discard xzParseBlockHeader(zeroFirst)

    expect PackitFormatError:
      discard xzParseBlockHeader(h1.toOpenArray(0, 7))
    var tooLong = newSeq[byte](1028)
    expect PackitFormatError:
      discard xzParseBlockHeader(tooLong)

  test "block header malformed filters and declared sizes":
    # Compressed size zero in a raw block header.
    var zeroComp = rawBlockHeader([(uint64(XzFilterLZMA2), @[0'u8])],
                                  includeComp = true, declaredComp = 0'u64)
    expect PackitFormatError:
      discard xzParseBlockHeader(zeroComp)
    expect PackitFormatError:
      discard xzBuildBlockHeader(@[lzma2Filter()], true, 0'u64, false, 0'u64)

    # Filter properties length larger than remaining header bytes.
    var content: seq[byte] = @[0'u8, 0'u8]
    writeXzVarint(uint64(XzFilterLZMA2), content)
    writeXzVarint(200'u64, content)
    while (content.len mod 4) != 0:
      content.add(0'u8)
    let hs = content.len + 4
    content[0] = byte(hs div 4 - 1)
    let crc = crc32(content)
    content.add(byte(crc and 0xff'u32))
    content.add(byte((crc shr 8) and 0xff'u32))
    content.add(byte((crc shr 16) and 0xff'u32))
    content.add(byte((crc shr 24) and 0xff'u32))
    expect PackitFormatError:
      discard xzParseBlockHeader(content)

    # Reserved internal filter ID range (>= 2^62).
    let reservedId = rawBlockHeader(
      [(0x4000_0000_0000_0000'u64, @[]), (uint64(XzFilterLZMA2), @[0'u8])])
    expect PackitFormatError:
      discard xzParseBlockHeader(reservedId)

    # Unknown but non-reserved filter ID -> unsupported.
    let unknown = rawBlockHeader(
      [(0x0C'u64, @[]), (uint64(XzFilterLZMA2), @[0'u8])])
    expect PackitUnsupportedError:
      discard xzParseBlockHeader(unknown)

    # 5 filters in raw header? Flags only encode 1..4, so test chain
    # validation directly for too many filters.
    let five = @[deltaFilter(), deltaFilter(), deltaFilter(), deltaFilter(),
                 lzma2Filter()]
    expect PackitFormatError:
      validateXzFilterChain(five)

    expect PackitFormatError:
      validateXzFilterChain(@[])
    expect PackitFormatError:
      validateXzFilterChain(@[lzma2Filter(), deltaFilter()])
    expect PackitFormatError:
      validateXzFilterChain(@[lzma2Filter(), lzma2Filter()])
    expect PackitUnsupportedError:
      validateXzFilterChain(@[XzFilter(id: XzFilterId(0x55'u64),
                                       properties: @[]), lzma2Filter()])

  test "filter property validation":
    validateXzFilterProps(lzma2Filter())
    validateXzFilterProps(deltaFilter())
    for id in [XzFilterX86, XzFilterPowerPC, XzFilterIA64, XzFilterARM,
               XzFilterARMThumb, XzFilterSPARC, XzFilterARM64,
               XzFilterRISCV]:
      validateXzFilterProps(XzFilter(id: id, properties: @[]))
      let align = uint32(xzBcjAlignment(id))
      validateXzFilterProps(XzFilter(id: id, properties: @[
        byte(align and 0xff'u32), byte((align shr 8) and 0xff'u32),
        byte((align shr 16) and 0xff'u32), byte((align shr 24) and 0xff'u32)]))
      if align > 1'u32:
        expect PackitFormatError:
          validateXzFilterProps(XzFilter(id: id, properties: @[
            1'u8, 0'u8, 0'u8, 0'u8]))

    expect PackitFormatError:
      validateXzFilterProps(XzFilter(id: XzFilterLZMA2, properties: @[]))
    expect PackitFormatError:
      validateXzFilterProps(XzFilter(id: XzFilterLZMA2,
                                     properties: @[0'u8, 0'u8]))
    expect PackitFormatError:
      validateXzFilterProps(XzFilter(id: XzFilterDelta, properties: @[]))
    expect PackitFormatError:
      validateXzFilterProps(XzFilter(id: XzFilterX86,
                                     properties: @[0'u8]))
    expect PackitUnsupportedError:
      validateXzFilterProps(XzFilter(id: XzFilterId(0x42'u64),
                                     properties: @[]))

    for id in [XzFilterDelta, XzFilterX86, XzFilterPowerPC, XzFilterIA64,
               XzFilterARM, XzFilterARMThumb, XzFilterSPARC,
               XzFilterARM64, XzFilterRISCV, XzFilterLZMA2]:
      check xzFilterName(id).len > 0
    check xzFilterName(XzFilterX86) == "x86"
    check xzFilterName(XzFilterRISCV) == "riscv"
    check xzFilterName(XzFilterLZMA2) == "lzma2"
    check xzFilterIsBCJ(XzFilterX86)
    check xzFilterIsBCJ(XzFilterRISCV)
    check not xzFilterIsBCJ(XzFilterDelta)
    check not xzFilterIsBCJ(XzFilterLZMA2)
    check xzBcjAlignment(XzFilterIA64) == 16
    check xzBcjAlignment(XzFilterX86) == 1

  test "index building and record validation":
    let emptyIdx = xzBuildIndex([])
    check emptyIdx.len == 8
    check emptyIdx[0] == 0'u8
    check emptyIdx[1] == 0'u8
    check readU32LE(emptyIdx, 4) == crc32(emptyIdx.toOpenArray(0, 3))

    let records = @[
      XzIndexRecord(unpaddedSize: 100'u64, uncompressedSize: 400'u64),
      XzIndexRecord(unpaddedSize: 5'u64, uncompressedSize: 0'u64)]
    let idx = xzBuildIndex(records)
    check idx.len mod 4 == 0
    check idx.len >= 12
    check idx[0] == 0'u8
    check idx[1] == 2'u8
    check readU32LE(idx, idx.len - 4) ==
      crc32(idx.toOpenArray(0, idx.len - 5))
    var pos = 1
    check decodeXzVarint(idx, pos) == 2'u64
    check decodeXzVarint(idx, pos) == 100'u64
    check decodeXzVarint(idx, pos) == 400'u64
    check decodeXzVarint(idx, pos) == 5'u64
    check decodeXzVarint(idx, pos) == 0'u64

    xzValidateIndexRecord(records[0])
    expect PackitFormatError:
      xzValidateIndexRecord(XzIndexRecord(unpaddedSize: 4'u64,
                                          uncompressedSize: 0'u64))
    expect PackitFormatError:
      discard xzBuildIndex([XzIndexRecord(unpaddedSize: 4'u64,
                                          uncompressedSize: 0'u64)])
