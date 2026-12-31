## XZ block index / metadata API and ZIP XZ/LZMA method-decision tests.

import std/[unittest, os, strutils]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
import packit/codecs/xz_varint

const DataDir = currentSourcePath().parentDir() / "data/xz"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

proc makePayload(n: int; seed = 11'u32): seq[byte] =
  var state = seed
  proc next(): uint32 =
    state = state xor (state shl 13)
    state = state xor (state shr 17)
    state = state xor (state shl 5)
    state
  result = newSeq[byte](n)
  var i = 0
  while i < n:
    if i > 32 and (next() mod 3'u32) != 0'u32:
      let run = min(int(next() mod 80'u32) + 4, n - i)
      let back = int(next() mod uint32(min(i, 4096))) + 1
      for k in 0 ..< run:
        result[i + k] = result[i + k - back]
      i += run
    else:
      let run = min(int(next() mod 24'u32) + 1, n - i)
      for k in 0 ..< run:
        result[i + k] = byte(32'u32 + (next() mod 64'u32))
      i += run

proc writeU32LE(data: var openArray[byte]; pos: int; value: uint32) =
  data[pos] = byte(value and 0xff'u32)
  data[pos + 1] = byte((value shr 8) and 0xff'u32)
  data[pos + 2] = byte((value shr 16) and 0xff'u32)
  data[pos + 3] = byte((value shr 24) and 0xff'u32)

proc lzma2Filter(prop: byte = 0'u8): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[prop])

proc filterChain(filters: varargs[XzFilter]): seq[XzFilter] =
  for f in filters:
    result.add f
  result.add lzma2Filter(xzLzma2PropForDict(64'u32 * 1024'u32))

proc singleEmptyBlockStream(hdr: seq[byte]; checkId: XzCheckId;
                            uncompressed: uint64): seq[byte] =
  ## Minimal valid stream structure around a caller-supplied block header
  ## and one LZMA2 end-marker byte.
  let flags = XzStreamFlags(check: checkId)
  let checkLen = xzCheckSize(checkId)
  let compressed = 1'u64
  let pad = (4'u64 - (compressed and 3'u64)) and 3'u64
  var body: seq[byte] = @[]
  body.add(hdr)
  body.add(0x00'u8)
  for _ in 0'u64 ..< pad:
    body.add(0x00'u8)
  if checkLen > 0:
    let cv = xzCheckValue(newSeq[byte](0), checkId)
    for i in 0 ..< checkLen:
      body.add(cv[i])
  let rec = XzIndexRecord(
    unpaddedSize: uint64(hdr.len) + compressed + uint64(checkLen),
    uncompressedSize: uncompressed)
  let idx = xzBuildIndex([rec])
  result.add(xzBuildStreamHeader(flags))
  result.add(body)
  result.add(idx)
  result.add(xzBuildFooter(flags, uint64(idx.len)))

proc indexStartOf(stream: seq[byte]): int =
  let footer = xzParseFooter(
    stream.toOpenArray(stream.len - XzStreamFooterSize, stream.len - 1))
  stream.len - XzStreamFooterSize - int(footer.indexSize)

suite "XZ block index API":
  test "single and multi-block streams, all checks":
    let payload = makePayload(20_000, 7)
    for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
      var opts = defaultXzOptions()
      opts.level = 1
      opts.check = checkId
      opts.blockSize = 4500'u64
      let compressed = xzCompress(payload, opts)
      let info = xzStreamInfo(compressed)
      check info.streamCount == 1
      check info.streamChecks == @[checkId]
      check info.check == checkId
      check info.paddingSize == 0'u64
      check info.compressedSize == uint64(compressed.len)
      check info.uncompressedSize == uint64(payload.len)
      let expectedBlocks = (payload.len + 4499) div 4500
      check info.blocks.len == expectedBlocks
      check info.blockInfos.len == expectedBlocks
      let checkSize = uint64(xzCheckSize(checkId))
      var off = uint64(XzStreamHeaderSize)
      var totalUncompressed = 0'u64
      for i in 0 ..< info.blocks.len:
        let rec = info.blocks[i]
        let b = info.blockInfos[i]
        check b.offset == off
        check b.unpaddedSize == rec.unpaddedSize
        check b.uncompressedSize == rec.uncompressedSize
        check b.check == checkId
        check b.headerSize mod 4'u64 == 0'u64
        check b.headerSize >= 8'u64
        check b.compressedSize == rec.unpaddedSize - b.headerSize - checkSize
        let pad = (4'u64 - (b.compressedSize and 3'u64)) and 3'u64
        check b.paddedSize == rec.unpaddedSize + pad
        check b.filters.len == 1
        check b.filters[0].id == XzFilterLZMA2
        off += b.paddedSize
        totalUncompressed += b.uncompressedSize
      check totalUncompressed == uint64(payload.len)
      let idxStart = indexStartOf(compressed)
      check off == uint64(idxStart)
      check xzDecompress(compressed) == payload

  test "empty stream and fixture metadata":
    let empty = xzCompress(newSeq[byte](0))
    let emptyInfo = xzStreamInfo(empty)
    check emptyInfo.streamCount == 1
    check emptyInfo.blocks.len == 0
    check emptyInfo.blockInfos.len == 0
    check emptyInfo.uncompressedSize == 0'u64
    check emptyInfo.compressedSize == uint64(empty.len)
    check emptyInfo.check == xcCrc64

    for name in ["sample_none.xz", "sample_crc32.xz",
                 "sample_crc64.xz", "sample_sha256.xz"]:
      let data = readFixture(name)
      let info = xzStreamInfo(data)
      check info.streamCount == 1
      check info.blocks.len == 1
      check info.uncompressedSize == 77_264'u64
      check info.compressedSize == uint64(data.len)
      check info.blockInfos[0].offset == uint64(XzStreamHeaderSize)
      check info.blockInfos[0].filters[^1].id == XzFilterLZMA2

    let multi = xzStreamInfo(readFixture("sample_multi_block.xz"))
    check multi.blocks.len > 1
    check multi.uncompressedSize == 77_264'u64
    check multi.blockInfos.len == multi.blocks.len

    let filtered = xzStreamInfo(readFixture("filters_x86_delta.xz"))
    check filtered.blocks.len == 1
    check filtered.blockInfos[0].filters.len == 3
    check filtered.blockInfos[0].filters[0].id == XzFilterX86
    check filtered.blockInfos[0].filters[1].id == XzFilterDelta
    check filtered.blockInfos[0].filters[2].id == XzFilterLZMA2

  test "custom filters are exposed in block metadata":
    let payload = makePayload(12_000, 13)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 30_000'u64
    opts.filters = filterChain(XzFilter(id: XzFilterDelta, properties: @[3'u8]),
                               XzFilter(id: XzFilterX86, properties: @[]))
    let compressed = xzCompress(payload, opts)
    let info = xzStreamInfo(compressed)
    check info.blockInfos.len == 1
    let filters = info.blockInfos[0].filters
    check filters.len == 3
    check filters[0].id == XzFilterDelta
    check filters[0].properties == @[3'u8]
    check filters[1].id == XzFilterX86
    check filters[1].properties.len == 0
    check filters[2].id == XzFilterLZMA2
    check xzDecompress(compressed) == payload

  test "concatenated streams and stream padding":
    let p1 = makePayload(10_000, 17)
    let p2 = makePayload(7_000, 19)
    var o1 = defaultXzOptions()
    o1.level = 1
    o1.blockSize = 3500'u64
    o1.check = xcCrc32
    let c1 = xzCompress(p1, o1)
    var o2 = defaultXzOptions()
    o2.level = 1
    o2.blockSize = 5000'u64
    o2.check = xcSha256
    let c2 = xzCompress(p2, o2)

    for padLen in [0, 4, 8]:
      var combined: seq[byte] = @[]
      combined.add(c1)
      for _ in 0 ..< padLen:
        combined.add(0'u8)
      combined.add(c2)
      let info = xzStreamInfo(combined)
      check info.streamCount == 2
      check info.streamChecks == @[xcCrc32, xcSha256]
      check info.check == xcCrc32
      check info.paddingSize == uint64(padLen)
      check info.compressedSize == uint64(c1.len + c2.len)
      check info.compressedSize + info.paddingSize == uint64(combined.len)
      check info.blocks.len ==
        xzStreamInfo(c1).blocks.len + xzStreamInfo(c2).blocks.len
      check info.uncompressedSize == uint64(p1.len + p2.len)
      let c1Blocks = xzStreamInfo(c1).blockInfos.len
      check info.blockInfos[0].offset == uint64(XzStreamHeaderSize)
      check info.blockInfos[c1Blocks].offset ==
        uint64(c1.len + padLen + XzStreamHeaderSize)
      check info.blockInfos[c1Blocks].check == xcSha256
      for b in info.blockInfos:
        if b.offset < uint64(c1.len + padLen):
          check b.check == xcCrc32
        else:
          check b.check == xcSha256
      check xzDecompress(combined) == p1 & p2

  test "malformed metadata is rejected without decoding":
    let payload = makePayload(3000, 23)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 1000'u64
    opts.check = xcCrc64
    let valid = xzCompress(payload, opts)
    check xzStreamInfo(valid).blocks.len == 3

    expect PackitFormatError:
      discard xzStreamInfo(newSeq[byte](0))
    expect PackitFormatError:
      discard xzStreamInfo(@[0'u8, 0'u8, 0'u8, 0'u8])
    expect PackitFormatError:
      discard xzStreamInfo(@[0'u8, 0'u8, 0'u8, 0'u8] & valid)
    expect PackitFormatError:
      discard xzStreamInfo(valid & @[0'u8])
    expect PackitFormatError:
      discard xzStreamInfo(valid & @[1'u8, 2'u8, 3'u8])

    # Every structural truncation must fail with a PackitError.
    for cut in 0 ..< valid.len:
      var raised = false
      try:
        discard xzStreamInfo(valid.toOpenArray(0, cut - 1))
      except PackitError:
        raised = true
      if not raised:
        checkpoint("metadata accepted truncation at " & $cut)
      check raised

    # Footer CRC corruption.
    var bad = valid
    bad[^3] = bad[^3] xor 0x40'u8
    expect PackitChecksumError:
      discard xzStreamInfo(bad)

    # Index CRC corruption.
    bad = valid
    let idxStart = indexStartOf(valid)
    bad[idxStart + 1] = bad[idxStart + 1] xor 0x01'u8
    expect PackitChecksumError:
      discard xzStreamInfo(bad)

    # Non-zero index padding with a recomputed CRC.
    bad = valid
    let footer = xzParseFooter(
      bad.toOpenArray(bad.len - 12, bad.len - 1))
    let idxSize = int(footer.indexSize)
    let idxBodyLen = idxSize - 4
    bad[bad.len - 12 - idxSize + idxBodyLen - 1] = 0x01'u8
    writeU32LE(bad, bad.len - 12 - 4,
      crc32(bad.toOpenArray(bad.len - 12 - idxSize,
                           bad.len - 12 - 5)))
    expect PackitFormatError:
      discard xzStreamInfo(bad)

    # Block header CRC corruption.
    bad = valid
    let hdrLen = (int(bad[XzStreamHeaderSize]) + 1) * 4
    bad[XzStreamHeaderSize + hdrLen - 1] =
      bad[XzStreamHeaderSize + hdrLen - 1] xor 0x80'u8
    expect PackitChecksumError:
      discard xzStreamInfo(bad)

    # Block header declared uncompressed size disagreing with the index.
    let badHdr = xzBuildBlockHeader(@[lzma2Filter()], false, 0'u64,
                                    true, 1'u64)
    let badStream = singleEmptyBlockStream(badHdr, xcNone, 0'u64)
    expect PackitFormatError:
      discard xzStreamInfo(badStream)

    # Index record claiming a block smaller than its header.
    let tinyRec = XzIndexRecord(unpaddedSize: 4'u64, uncompressedSize: 0'u64)
    # Build the structure manually because xzBuildIndex rejects invalid records.
    let flags = XzStreamFlags(check: xcNone)
    let hdr = xzBuildBlockHeader(@[lzma2Filter()], false, 0'u64, false, 0'u64)
    var rawIdx: seq[byte] = @[0'u8]
    writeXzVarint(1'u64, rawIdx)
    writeXzVarint(tinyRec.unpaddedSize, rawIdx)
    writeXzVarint(tinyRec.uncompressedSize, rawIdx)
    while (rawIdx.len mod 4) != 0:
      rawIdx.add(0'u8)
    let idxCrc = crc32(rawIdx)
    rawIdx.add(byte(idxCrc and 0xff'u32))
    rawIdx.add(byte((idxCrc shr 8) and 0xff'u32))
    rawIdx.add(byte((idxCrc shr 16) and 0xff'u32))
    rawIdx.add(byte((idxCrc shr 24) and 0xff'u32))
    var tinyStream: seq[byte] = @[]
    tinyStream.add(xzBuildStreamHeader(flags))
    tinyStream.add(hdr)
    tinyStream.add(0x00'u8)
    tinyStream.add(@[0'u8, 0'u8, 0'u8])
    tinyStream.add(rawIdx)
    tinyStream.add(xzBuildFooter(flags, uint64(rawIdx.len)))
    expect PackitFormatError:
      discard xzStreamInfo(tinyStream)

proc writeU16LE(data: var openArray[byte]; pos: int; value: uint16) =
  data[pos] = byte(value and 0xff'u16)
  data[pos + 1] = byte((value shr 8) and 0xff'u16)

proc findSig(data: openArray[byte]; sig: array[4, byte]): int =
  var i = 0
  while i + 4 <= data.len:
    if data[i] == sig[0] and data[i + 1] == sig[1] and
        data[i + 2] == sig[2] and data[i + 3] == sig[3]:
      return i
    inc i
  -1

proc zipWithMethod(methodId: uint16): seq[byte] =
  ## Build a tiny stored ZIP with one entry, then patch its method ID in the
  ## local and central headers to emulate method 14/95 archives.
  let tmp = getTempDir() / ("packit_xz_index_m" & $methodId & ".zip")
  defer:
    if fileExists(tmp): removeFile(tmp)
  var w = newZipFileWriter(tmp, ZipWriteOptions(compression: ccStore,
                                                level: noCompressionLevel))
  w.addEntry("a.txt", @[byte('h'), byte('i')])
  w.close()
  result = readFileBytes(tmp)
  let local = findSig(result, [0x50'u8, 0x4b'u8, 0x03'u8, 0x04'u8])
  let central = findSig(result, [0x50'u8, 0x4b'u8, 0x01'u8, 0x02'u8])
  check local >= 0
  check central >= 0
  writeU16LE(result, local + 8, methodId)
  writeU16LE(result, central + 10, methodId)

suite "ZIP XZ/LZMA method decision":
  test "ZIP method 14/95 archives fail with explicit unsupported errors":
    for methodId in [ZipMethodLzma, ZipMethodXz]:
      let zip = zipWithMethod(methodId)
      var z = openZipBytes(zip)
      var msg = ""
      try:
        discard z.readEntryData("a.txt")
      except PackitUnsupportedError as e:
        msg = e.msg
      check msg.contains($methodId)
      z.close()

  test "ZIP methods 14 and 95 stay explicit unsupported":
    check ZipMethodLzma == 14'u16
    check ZipMethodXz == 95'u16
    check codecKindFromMethod(ZipMethodLzma) == ccUnknown
    check codecKindFromMethod(ZipMethodXz) == ccUnknown
    var lzmaMsg = ""
    try:
      discard codecKindFromMethodStrict(ZipMethodLzma)
    except PackitUnsupportedError as e:
      lzmaMsg = e.msg
    check lzmaMsg.contains("14")
    var xzMsg = ""
    try:
      discard codecKindFromMethodStrict(ZipMethodXz)
    except PackitUnsupportedError as e:
      xzMsg = e.msg
    check xzMsg.contains("95")
    expect PackitUnsupportedError:
      discard methodFromCodec(ccLzma)
