## XZ stream encoder.
##
## Streams an .xz file to a std/streams Stream: writes the stream header,
## blocks (filter chain + LZMA2 + block check), the index and the footer.
## Memory use is bounded by the block filter chain, the LZMA2 encoder
## dictionary and the index records (one per block).

import std/streams
import ../errors
import ../io
import ./xz_common
import ./xz_format
import ./lzma2_enc
import ./xz_filters

proc xzDeriveDictionarySize*(level: int): uint32 =
  ## Default LZMA2 dictionary size for compression levels 0..9.
  case level
  of 0: 4096'u32
  of 1: 1024'u32 * 1024'u32
  of 2: 2'u32 * 1024'u32 * 1024'u32
  of 3, 4: 4'u32 * 1024'u32 * 1024'u32
  of 5, 6: 8'u32 * 1024'u32 * 1024'u32
  of 7, 8: 16'u32 * 1024'u32 * 1024'u32
  else: 32'u32 * 1024'u32 * 1024'u32

proc buildXzEncoderFilters(opts: XzOptions):
    tuple[filters: seq[XzFilter], dictSize: uint32] =
  if opts.level < 0 or opts.level > 9:
    raise packitFormat("XZ compression level must be in 0..9")
  if opts.filters.len == 0:
    let requested =
      if opts.dictionarySize != 0'u32:
        opts.dictionarySize
      else:
        xzDeriveDictionarySize(opts.level)
    let prop = xzLzma2PropForDict(requested)
    let dict = xzLzma2DictSize(prop)
    result.filters = @[XzFilter(id: XzFilterLZMA2, properties: @[prop])]
    result.dictSize = dict
  else:
    validateXzFilterChain(opts.filters)
    result.filters = @[]
    for f in opts.filters:
      var propsCopy = newSeq[byte](f.properties.len)
      for i in 0 ..< f.properties.len:
        propsCopy[i] = f.properties[i]
      result.filters.add(XzFilter(id: f.id, properties: propsCopy))
    result.dictSize = xzLzma2DictSize(result.filters[^1].properties[0])
  if result.dictSize == 0'u32:
    raise packitFormat("Invalid LZMA2 dictionary size")
  if uint64(result.dictSize) > uint64(high(int)):
    raise packitLimit("LZMA2 dictionary is too large for this platform")

const XzEncodeChunkSize = 64 * 1024

type
  XzStreamWriter* = object
    output: Stream
    opts: XzOptions
    memLimit: uint64
    filters: seq[XzFilter]
    dictSize: uint32
    flags: XzStreamFlags
    blockSize: uint64
    finished: bool
    blockOpen: bool
    filterChain: XzFilterChain
    lzma2: Lzma2Encoder
    check: XzCheckState
    pending: seq[byte]
    blockUncompressed: uint64
    blockCompressed: uint64
    blockHeaderSize: int
    records: seq[XzIndexRecord]

proc initXzStreamWriter*(output: Stream; opts: XzOptions): XzStreamWriter =
  if output.isNil:
    raise packitIO("Output stream is nil")
  if opts.level < 0 or opts.level > 9:
    raise packitFormat("XZ compression level must be in 0..9")
  let built = buildXzEncoderFilters(opts)
  result.output = output
  result.opts = opts
  result.memLimit =
    if opts.maxMemoryUsage == 0'u64: XzDefaultMaxMemoryUsage
    else: opts.maxMemoryUsage
  result.filters = built.filters
  result.dictSize = built.dictSize
  result.flags = XzStreamFlags(check: opts.check)
  result.blockSize =
    if opts.blockSize == 0'u64: XzDefaultBlockSize else: opts.blockSize
  result.finished = false
  result.blockOpen = false
  result.records = @[]
  let header = xzBuildStreamHeader(result.flags)
  output.writeAllBytes(header)

proc startBlock(w: var XzStreamWriter) =
  let header = xzBuildBlockHeader(w.filters, false, 0'u64, false, 0'u64)
  w.output.writeAllBytes(header)
  w.blockHeaderSize = header.len
  w.filterChain = initXzFilterChain(w.filters, isEncoder = true)
  w.lzma2 = initLzma2Encoder(w.dictSize, w.opts.level, w.memLimit)
  w.check = initXzCheck(w.flags.check)
  w.pending.setLen(0)
  w.blockUncompressed = 0'u64
  w.blockCompressed = 0'u64
  w.blockOpen = true

proc writeCompressedBytes(w: var XzStreamWriter; data: seq[byte]) =
  if data.len == 0:
    return
  w.output.writeAllBytes(data)
  w.blockCompressed += uint64(data.len)

proc processBlockData(w: var XzStreamWriter; chunk: openArray[byte]) =
  if chunk.len == 0:
    return
  w.check.updateXzCheck(chunk)
  w.blockUncompressed += uint64(chunk.len)
  let filtered = w.filterChain.process(chunk)
  if filtered.len > 0:
    let compressed = w.lzma2.compressChunk(filtered)
    w.writeCompressedBytes(compressed)

proc flushPendingChunk(w: var XzStreamWriter) =
  if w.pending.len == 0:
    return
  w.processBlockData(w.pending)
  w.pending.setLen(0)

proc finishBlock(w: var XzStreamWriter) =
  if not w.blockOpen:
    return
  w.flushPendingChunk()
  let tail = w.filterChain.finish()
  if tail.len > 0:
    let compressedTail = w.lzma2.compressChunk(tail)
    w.writeCompressedBytes(compressedTail)
  let endMarker = w.lzma2.finish()
  w.writeCompressedBytes(endMarker)

  let pad = (4'u64 - (w.blockCompressed and 3'u64)) and 3'u64
  if pad > 0'u64:
    var zeros = newSeq[byte](int(pad))
    w.output.writeAllBytes(zeros)

  let checkSize = xzCheckSize(w.flags.check)
  if checkSize > 0:
    let checkValue = w.check.finishXzCheck()
    w.output.writeAllBytes(checkValue.toOpenArray(0, checkSize - 1))

  let unpadded = uint64(w.blockHeaderSize) + w.blockCompressed +
                 uint64(checkSize)
  w.records.add(XzIndexRecord(
    unpaddedSize: unpadded,
    uncompressedSize: w.blockUncompressed))
  w.blockOpen = false

proc write*(w: var XzStreamWriter; input: openArray[byte]) =
  ## Feed uncompressed bytes into the XZ stream.
  if w.finished:
    raise packitCodec("XZ writer used after finish")
  var off = 0
  while off < input.len:
    if not w.blockOpen:
      w.startBlock()
    let used = w.blockUncompressed + uint64(w.pending.len)
    let space = w.blockSize - used
    let roomInChunk = XzEncodeChunkSize - w.pending.len
    let remaining = uint64(input.len - off)
    let take = int(min(remaining, min(space, uint64(roomInChunk))))
    if take <= 0:
      raise packitCodec("XZ writer made no progress")
    w.pending.add(input.toOpenArray(off, off + take - 1))
    off += take
    if w.pending.len == XzEncodeChunkSize:
      w.flushPendingChunk()
    if w.blockUncompressed + uint64(w.pending.len) == w.blockSize:
      w.finishBlock()

proc finish*(w: var XzStreamWriter) =
  ## Finish the current block (if any) and write the index and footer.
  if w.finished:
    return
  if w.blockOpen:
    w.finishBlock()
  let index = xzBuildIndex(w.records)
  w.output.writeAllBytes(index)
  let footer = xzBuildFooter(w.flags, uint64(index.len))
  w.output.writeAllBytes(footer)
  w.finished = true
