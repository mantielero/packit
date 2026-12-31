## XZ stream metadata / block index parser.
##
## Parses the stream header, block headers, index records, footer and stream
## padding backwards from the end of an in-memory XZ stream without decoding
## any LZMA2 payload. All sizes and offsets are validated against the input
## bounds and the format rules; malformed input raises PackitError.

import ../errors
import ../io
import ./xz_common
import ./xz_format
import ./xz_varint

type
  ParsedXzStream = object
    check: XzCheckId
    blocks: seq[XzIndexRecord]
    blockInfos: seq[XzBlockInfo]
    uncompressedSize: uint64
    compressedSize: uint64

proc parseOneStream(data: openArray[byte]; endPos: int): ParsedXzStream =
  ## Parse one stream ending (exclusive) at ``endPos``. Returns its metadata.
  if endPos < XzStreamFooterSize:
    raise packitFormat("Truncated XZ stream footer")
  let footerStart = endPos - XzStreamFooterSize
  let footer = xzParseFooter(data.toOpenArray(footerStart, endPos - 1))
  let indexSize = footer.indexSize
  if indexSize < 8'u64 or indexSize > uint64(footerStart):
    raise packitFormat("Invalid XZ index size")
  let indexStart = footerStart - int(indexSize)
  if data[indexStart] != 0'u8:
    raise packitFormat("Invalid XZ index indicator")

  let bodyLen = int(indexSize) - 4
  if bodyLen < 4 or (bodyLen and 3) != 0:
    raise packitFormat("Invalid XZ index size")
  let storedCrc = readU32LEAt(data.toOpenArray(indexStart, footerStart - 1), bodyLen)
  if storedCrc != crc32(data.toOpenArray(indexStart, indexStart + bodyLen - 1)):
    raise packitChecksum("XZ index CRC32 mismatch")

  var pos = 1
  let count = decodeXzVarint(data.toOpenArray(indexStart, indexStart + bodyLen - 1), pos)
  if count > uint64(bodyLen div 2):
    raise packitFormat("XZ index record count exceeds index size")
  var records = newSeq[XzIndexRecord](int(count))
  var blocksBytes = 0'u64
  var streamUncompressed = 0'u64
  for i in 0 ..< int(count):
    let unpadded = decodeXzVarint(data.toOpenArray(indexStart, indexStart + bodyLen - 1), pos)
    let uncompressed = decodeXzVarint(data.toOpenArray(indexStart, indexStart + bodyLen - 1), pos)
    if unpadded < 5'u64:
      raise packitFormat("XZ index record has invalid unpadded size")
    let rounded = xzRoundUp4(unpadded)
    if rounded > high(uint64) - blocksBytes:
      raise packitFormat("XZ block sizes overflow")
    blocksBytes += rounded
    if uncompressed > high(uint64) - streamUncompressed:
      raise packitFormat("XZ uncompressed sizes overflow")
    streamUncompressed += uncompressed
    records[i] = XzIndexRecord(unpaddedSize: unpadded,
                               uncompressedSize: uncompressed)
  if pos > bodyLen:
    raise packitFormat("XZ index records exceed index size")
  for i in pos ..< bodyLen:
    if data[indexStart + i] != 0'u8:
      raise packitFormat("Non-zero XZ index padding")

  if blocksBytes > high(uint64) - uint64(XzStreamHeaderSize):
    raise packitFormat("XZ stream size overflow")
  let overhead = blocksBytes + uint64(XzStreamHeaderSize)
  if overhead > uint64(indexStart):
    raise packitFormat("XZ stream size does not match index")
  let streamStart = indexStart - int(overhead)
  let headerFlags = xzParseStreamHeader(
    data.toOpenArray(streamStart, streamStart + XzStreamHeaderSize - 1))
  if headerFlags.check != footer.flags.check:
    raise packitFormat("XZ footer check ID does not match stream header")

  let checkSize = uint64(xzCheckSize(headerFlags.check))
  result.check = headerFlags.check
  result.blocks = move(records)
  result.uncompressedSize = streamUncompressed
  result.compressedSize = uint64(endPos - streamStart)
  result.blockInfos = newSeqOfCap[XzBlockInfo](result.blocks.len)

  var blockPos = streamStart + XzStreamHeaderSize
  for rec in result.blocks:
    if blockPos >= indexStart:
      raise packitFormat("XZ block extends past index")
    let first = data[blockPos]
    if first == 0'u8:
      raise packitFormat("XZ index indicator found where a block was expected")
    let hdrLen = (int(first) + 1) * 4
    if hdrLen < 8 or hdrLen > XzMaxBlockHeaderSize or
        hdrLen > indexStart - blockPos:
      raise packitFormat("Invalid XZ block header size")
    let hdr = xzParseBlockHeader(
      data.toOpenArray(blockPos, blockPos + hdrLen - 1))
    if rec.unpaddedSize < uint64(hdrLen) + checkSize + 1'u64:
      raise packitFormat("XZ index record is smaller than block header")
    let compressedSize = rec.unpaddedSize - uint64(hdrLen) - checkSize
    if hdr.hasCompressedSize and hdr.compressedSize != compressedSize:
      raise packitFormat("XZ block header compressed size does not match index")
    if hdr.hasUncompressedSize and hdr.uncompressedSize != rec.uncompressedSize:
      raise packitFormat("XZ block header uncompressed size does not match index")
    let pad = (4'u64 - (compressedSize and 3'u64)) and 3'u64
    let paddedSize = rec.unpaddedSize + pad
    if paddedSize > uint64(indexStart - blockPos):
      raise packitFormat("XZ block extends past index")
    result.blockInfos.add(XzBlockInfo(
      offset: uint64(blockPos),
      headerSize: uint64(hdrLen),
      compressedSize: compressedSize,
      unpaddedSize: rec.unpaddedSize,
      paddedSize: paddedSize,
      uncompressedSize: rec.uncompressedSize,
      check: headerFlags.check,
      filters: hdr.filters))
    blockPos += int(paddedSize)

  if blockPos != indexStart:
    raise packitFormat("XZ blocks do not fill stream up to index")

proc parseXzStreamInfo*(data: openArray[byte]): XzStreamInfo =
  ## Parse and validate the stream/block/index/footer metadata of an
  ## in-memory XZ byte sequence (including concatenated streams and stream
  ## padding) without decompressing payloads.
  if data.len == 0:
    raise packitFormat("Empty XZ stream")
  var parsed: seq[ParsedXzStream] = @[]
  var endPos = data.len
  var totalPadding = 0'u64
  while endPos > 0:
    var stripped = 0
    while endPos >= 4 and data[endPos - 4] == 0'u8 and
        data[endPos - 3] == 0'u8 and data[endPos - 2] == 0'u8 and
        data[endPos - 1] == 0'u8:
      endPos -= 4
      stripped += 4
    if stripped > 0:
      totalPadding += uint64(stripped)
      if totalPadding > uint64(data.len):
        raise packitFormat("XZ stream padding overflows input size")
    if endPos == 0:
      # Either padding-only input or padding before the first stream.
      raise packitFormat("Invalid leading XZ stream padding")
    let stream = parseOneStream(data, endPos)
    parsed.add(stream)
    endPos = endPos - int(stream.compressedSize)

  if parsed.len == 0:
    raise packitFormat("Empty XZ stream")

  result.streamCount = parsed.len
  result.paddingSize = totalPadding
  result.streamChecks = newSeqOfCap[XzCheckId](parsed.len)
  result.check = parsed[^1].check
  # Streams were parsed from last to first; emit metadata in file order.
  for i in countdown(parsed.len - 1, 0):
    let s = parsed[i]
    result.streamChecks.add(s.check)
    for rec in s.blocks:
      result.blocks.add(rec)
    for info in s.blockInfos:
      result.blockInfos.add(info)
    if s.uncompressedSize > high(uint64) - result.uncompressedSize:
      raise packitFormat("XZ uncompressed sizes overflow")
    result.uncompressedSize += s.uncompressedSize
    if s.compressedSize > high(uint64) - result.compressedSize:
      raise packitFormat("XZ compressed sizes overflow")
    result.compressedSize += s.compressedSize
  if result.compressedSize + result.paddingSize != uint64(data.len):
    raise packitFormat("XZ stream length does not match input size")
