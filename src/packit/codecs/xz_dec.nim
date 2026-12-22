## XZ stream decoder.
##
## Decodes complete .xz streams (including concatenated streams and stream
## padding) from an ``XzByteSource``. LZMA2 output is produced chunk-wise
## (bounded by LZMA2 chunk sizes), passed through the block's remaining
## filters, integrity-checked and forwarded to a callback sink.

import ../errors
import ../io
import ./codec_base
import ./xz_common
import ./xz_format
import ./xz_input
import ./lzma2_dec
import ./xz_filters

type
  XzDecodeResult* = object
    bytesWritten*: uint64
    streams*: int

  BlockEmitState = ref object
    chain: XzFilterChain
    check: XzCheckState
    verify: bool
    produced: uint64
    blockLimit: uint64
    sink: DataSink

proc deliverBlockOutput(st: BlockEmitState; data: openArray[byte]) =
  if data.len == 0:
    return
  if st.blockLimit > 0'u64:
    if st.produced >= st.blockLimit or
        uint64(data.len) > st.blockLimit - st.produced:
      raise packitLimit("XZ decompressed size exceeds limit")
  st.produced += uint64(data.len)
  if st.verify:
    st.check.updateXzCheck(data)
  st.sink(data)

proc readTrackedByte(src: XzByteSource; crc: var uint32;
                     count: var uint64): byte =
  result = src.readByte()
  inc count
  crc = crc32Feed(crc, [result])

proc readTrackedVarint(src: XzByteSource; crc: var uint32;
                       count: var uint64): uint64 =
  var value = 0'u64
  var shift = 0
  for i in 0 ..< 9:
    let b = readTrackedByte(src, crc, count)
    let payload = uint64(b and 0x7F'u8)
    if i > 0 and payload == 0'u64 and (b and 0x80'u8) == 0'u8:
      raise packitFormat("Non-canonical XZ variable-length integer")
    value = value or (payload shl shift)
    if (b and 0x80'u8) == 0'u8:
      return value
    shift += 7
  raise packitFormat("XZ variable-length integer is too long")

proc parseXzIndex(src: XzByteSource; records: openArray[XzIndexRecord]):
                  tuple[indexSize: uint64] =
  let indicator = src.readByte()
  if indicator != 0'u8:
    raise packitFormat("Invalid XZ index indicator")
  var crc = crc32Init()
  var count = 1'u64
  # Start CRC tracking with the indicator byte.
  crc = crc32Feed(crc, [indicator])

  let recordCount = readTrackedVarint(src, crc, count)
  if recordCount != uint64(records.len):
    raise packitFormat("XZ index record count does not match block count")
  for i in 0 ..< records.len:
    let unpadded = readTrackedVarint(src, crc, count)
    let uncompressed = readTrackedVarint(src, crc, count)
    if unpadded != records[i].unpaddedSize or
        uncompressed != records[i].uncompressedSize:
      raise packitFormat("XZ index record does not match block")
  while (count and 3'u64) != 0'u64:
    let pad = readTrackedByte(src, crc, count)
    if pad != 0'u8:
      raise packitFormat("Non-zero XZ index padding")
  let storedCrcBytes = src.readExact(4)
  let storedCrc = readU32LEAt(storedCrcBytes, 0)
  if storedCrc != crc32Finish(crc):
    raise packitChecksum("XZ index CRC32 mismatch")
  result.indexSize = count + 4'u64

proc decodeOneBlock(src: XzByteSource; hdr: XzBlockHeader;
                    checkId: XzCheckId; opts: XzDecodeOptions;
                    remainingLimit: uint64; sink: DataSink):
                    tuple[uncompressed: uint64, unpaddedSize: uint64] =
  # The last filter is LZMA2; validate and extract its dictionary property.
  let lzma2 = hdr.filters[^1]
  let dictSize = xzLzma2DictSize(lzma2.properties[0])
  var lz = initLzma2Decoder(dictSize, opts.maxMemoryUsage)

  let st = BlockEmitState(
    chain: initXzFilterChain(hdr.filters, isEncoder = false),
    check: initXzCheck(checkId),
    verify: opts.verifyChecks,
    produced: 0'u64,
    blockLimit: remainingLimit,
    sink: sink)

  let emitRaw: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len == 0:
      return
    let filtered = st.chain.process(chunk)
    st.deliverBlockOutput(filtered)

  let maxInput = if hdr.hasCompressedSize: hdr.compressedSize else: 0'u64
  let startConsumed = src.consumed
  discard lz.decodeLzma2Stream(src, emitRaw, remainingLimit, maxInput)
  let compressedSize = src.consumed - startConsumed
  if hdr.hasCompressedSize and compressedSize != hdr.compressedSize:
    raise packitFormat("XZ block compressed size mismatch (declared " &
      $hdr.compressedSize & ", actual " & $compressedSize & ")")

  let tail = st.chain.finish()
  st.deliverBlockOutput(tail)

  if hdr.hasUncompressedSize and st.produced != hdr.uncompressedSize:
    raise packitFormat("XZ block uncompressed size mismatch (declared " &
      $hdr.uncompressedSize & ", actual " & $st.produced & ")")

  # Block Padding: zero bytes to a multiple of four after compressed data.
  let pad = (4'u64 - (compressedSize and 3'u64)) and 3'u64
  for _ in 0'u64 ..< pad:
    if src.readByte() != 0'u8:
      raise packitFormat("Non-zero XZ block padding")

  let checkBytes = src.readExact(xzCheckSize(checkId))
  if opts.verifyChecks:
    let computed = st.check.finishXzCheck()
    for i in 0 ..< checkBytes.len:
      if checkBytes[i] != computed[i]:
        raise packitChecksum("XZ block " & $checkId & " checksum mismatch")

  let unpaddedSize = uint64(hdr.headerSize) + compressedSize +
                     uint64(xzCheckSize(checkId))
  result.uncompressed = st.produced
  result.unpaddedSize = unpaddedSize

proc xzDecodeSource*(src: XzByteSource; opts: XzDecodeOptions;
                     sink: DataSink): XzDecodeResult =
  ## Decode all XZ streams from ``src``, emitting each block's uncompressed
  ## bytes through ``sink``.
  if src.atEnd:
    raise packitFormat("Empty XZ stream")
  var totalOut = 0'u64
  var totalCompressed = 0'u64
  var streamCount = 0
  var done = false

  while not done:
    let streamStart = src.consumed
    let headerBytes = src.readExact(XzStreamHeaderSize)
    let flags = xzParseStreamHeader(headerBytes)

    var records: seq[XzIndexRecord] = @[]
    var sawIndex = false
    while true:
      let pb = src.peekByte()
      if pb < 0:
        raise packitFormat("Unexpected end of XZ stream before index")
      if pb == 0:
        sawIndex = true
        break
      let first = src.readByte()
      let headerSize = (int(first) + 1) * 4
      var headerBuf = newSeq[byte](headerSize)
      headerBuf[0] = first
      if headerSize > 1:
        let rest = src.readExact(headerSize - 1)
        copyMem(addr headerBuf[1], addr rest[0], rest.len)
      let hdr = xzParseBlockHeader(headerBuf)

      let remainingLimit =
        if opts.maxDecompressedSize > 0'u64:
          if totalOut >= opts.maxDecompressedSize:
            raise packitLimit("XZ decompressed size exceeds limit")
          opts.maxDecompressedSize - totalOut
        else:
          0'u64
      if opts.maxDecompressedSize > 0'u64 and hdr.hasUncompressedSize and
          hdr.uncompressedSize > remainingLimit:
        raise packitLimit("XZ declared block size exceeds decompressed limit")

      let blk = decodeOneBlock(src, hdr, flags.check, opts, remainingLimit,
                               sink)
      totalOut += blk.uncompressed
      records.add(XzIndexRecord(
        unpaddedSize: blk.unpaddedSize,
        uncompressedSize: blk.uncompressed))

    if not sawIndex:
      raise packitFormat("Missing XZ index")

    let indexInfo = parseXzIndex(src, records)
    let footerBytes = src.readExact(XzStreamFooterSize)
    let footer = xzParseFooter(footerBytes)
    if footer.flags.check != flags.check:
      raise packitFormat("XZ footer check ID does not match stream header")
    if footer.indexSize != indexInfo.indexSize:
      raise packitFormat("XZ footer index size does not match parsed index")

    let streamConsumed = src.consumed - streamStart
    totalCompressed += streamConsumed
    inc streamCount

    # Stream Padding: zero bytes in multiples of four, then either EOF or
    # the next concatenated stream.
    var padCount = 0'u64
    while true:
      let pb = src.peekByte()
      if pb < 0:
        if (padCount and 3'u64) != 0'u64:
          raise packitFormat("Truncated XZ stream padding")
        done = true
        break
      if pb == 0:
        discard src.readByte()
        inc padCount
        continue
      break
    if done:
      break
    if (padCount and 3'u64) != 0'u64:
      raise packitFormat("XZ stream padding is not a multiple of four bytes")
    let nextByte = src.peekByte()
    if nextByte < 0:
      break
    if not opts.allowConcatenatedStreams:
      if nextByte == int(XzStreamMagicBytes[0]):
        raise packitUnsupported(
          "Concatenated XZ streams are disabled by decode options")
      raise packitFormat("Trailing data after XZ stream")

  if streamCount == 0:
    raise packitFormat("Empty XZ stream")
  if opts.maxCompressionRatio > 0.0:
    if totalCompressed == 0'u64:
      if totalOut > 0'u64:
        raise packitLimit("XZ compression ratio exceeds limit")
    elif float64(totalOut) >
        float64(totalCompressed) * opts.maxCompressionRatio:
      raise packitLimit("XZ compression ratio exceeds limit")

  result.bytesWritten = totalOut
  result.streams = streamCount
