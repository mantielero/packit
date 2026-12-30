## Parallel XZ block encoding/decoding tests.
##
## The slices work both with and without `--threads:on`: with threads
## enabled and workers > 1 blocks really run concurrently; without threads
## the same public API falls back to sequential with identical bytes.

import std/[unittest, streams]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
import packit/codecs/xz_varint
import packit/codecs/xz_parallel

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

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

proc lzma2Filter(prop: byte = 0'u8): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[prop])

proc filterChain(filters: varargs[XzFilter]): seq[XzFilter] =
  for f in filters:
    result.add f
  result.add lzma2Filter(xzLzma2PropForDict(64'u32 * 1024'u32))

proc bcj(id: XzFilterId; start: uint32 = 0'u32;
         aligned: bool = false): XzFilter =
  if aligned:
    XzFilter(id: id, properties: @[
      byte(start and 0xff'u32), byte((start shr 8) and 0xff'u32),
      byte((start shr 16) and 0xff'u32), byte((start shr 24) and 0xff'u32)])
  else:
    XzFilter(id: id, properties: @[])

proc delta(dist: int): XzFilter =
  XzFilter(id: XzFilterDelta, properties: @[byte(dist - 1)])

proc indexInfo(stream: seq[byte]):
    tuple[records: seq[XzIndexRecord], indexStart: int, check: XzCheckId] =
  let footer = xzParseFooter(
    stream.toOpenArray(stream.len - XzStreamFooterSize, stream.len - 1))
  let indexStart = stream.len - XzStreamFooterSize - int(footer.indexSize)
  var pos = indexStart + 1
  let count = int(decodeXzVarint(stream, pos))
  var records = newSeq[XzIndexRecord](count)
  for i in 0 ..< count:
    let unpadded = decodeXzVarint(stream, pos)
    let uncompressed = decodeXzVarint(stream, pos)
    records[i] = XzIndexRecord(unpaddedSize: unpadded,
                               uncompressedSize: uncompressed)
  result = (records, indexStart, footer.flags.check)

proc blockCheckOffset(stream: seq[byte]; blockIndex: int): int =
  ## Byte offset of the first integrity-check byte of one indexed block.
  let (records, indexStart, checkId) = indexInfo(stream)
  doAssert blockIndex >= 0 and blockIndex < records.len
  let checkSize = xzCheckSize(checkId)
  var off = XzStreamHeaderSize
  for i in 0 .. blockIndex:
    let rec = records[i]
    let hdrLen = (int(stream[off]) + 1) * 4
    doAssert hdrLen >= 8 and off + hdrLen <= indexStart
    let compressedLen = rec.unpaddedSize - uint64(hdrLen) - uint64(checkSize)
    let pad = (4'u64 - (compressedLen and 3'u64)) and 3'u64
    if i == blockIndex:
      return off + hdrLen + int(compressedLen) + int(pad)
    off += hdrLen + int(compressedLen) + int(pad) + checkSize
  raise newException(ValueError, "block index out of range")

suite "parallel XZ blocks":
  test "resolvedXzWorkers clamps sanely":
    check resolvedXzWorkers(0, 10) == 1
    check resolvedXzWorkers(1, 10) == 1
    check resolvedXzWorkers(-3, 10) == 1
    check resolvedXzWorkers(8, 0) == 1
    check resolvedXzWorkers(8, 1) == 1
    when compileOption("threads"):
      # Never require >= 2: CI may run on a single-core host.
      check resolvedXzWorkers(8, 24) >= 1
      check resolvedXzWorkers(8, 24) <= 8
      check resolvedXzWorkers(2, 100) >= 1
    else:
      check resolvedXzWorkers(8, 24) == 1

  test "parallel compression output is byte-identical to sequential":
    let payloads = @[
      newSeq[byte](0),
      @[byte 7],
      bytes("abc"),
      makePayload(3000, 3),
      makePayload(40_000, 9)]
    for payload in payloads:
      for level in [0, 1, 3, 6]:
        for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
          var seqOpts = defaultXzOptions()
          seqOpts.level = level
          seqOpts.check = checkId
          seqOpts.blockSize =
            if payload.len > 0: uint64(max(1, payload.len div 5))
            else: 1000'u64
          let expected = xzCompress(payload, seqOpts)
          for workers in [2, 4, 16]:
            var parOpts = seqOpts
            parOpts.workers = workers
            let actual = xzCompress(payload, parOpts)
            doAssert actual == expected,
              "parallel XZ compression differs (payload " & $payload.len &
              ", level " & $level & ", check " & $checkId & ")"
            var decOpts = defaultXzDecodeOptions()
            decOpts.workers = workers
            doAssert xzDecompress(actual, decOpts) == payload

    # Negative/zero worker counts are the sequential path.
    let payload = makePayload(5000, 17)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 700'u64
    let base = xzCompress(payload, opts)
    for w in [-5, 0, 1]:
      var o = opts
      o.workers = w
      doAssert xzCompress(payload, o) == base

  test "parallel block boundaries: tiny, exact and oversized blocks":
    let payload = bytes("abc")
    var tiny = defaultXzOptions()
    tiny.level = 1
    tiny.blockSize = 1'u64
    tiny.workers = 4
    let tinyComp = xzCompress(payload, tiny)
    var tinySeq = tiny
    tinySeq.workers = 0
    doAssert tinyComp == xzCompress(payload, tinySeq)
    check indexInfo(tinyComp).records.len == 3
    var decOpts = defaultXzDecodeOptions()
    decOpts.workers = 4
    doAssert xzDecompress(tinyComp, decOpts) == payload

    # Exact block multiples and one byte over.
    let p = makePayload(4000, 23)
    for size in [1000, 2000, 4000, 4001]:
      var o = defaultXzOptions()
      o.level = 1
      o.blockSize = uint64(size)
      o.workers = 4
      var so = o
      so.workers = 0
      let c = xzCompress(p, o)
      doAssert c == xzCompress(p, so)
      doAssert xzDecompress(c, decOpts) == p
      check indexInfo(c).records.len == (p.len + size - 1) div size

    # Extreme block sizes must not overflow the block-count calculation and
    # stream encoding must match the sequential writer.
    var huge = defaultXzOptions()
    huge.level = 1
    huge.blockSize = high(uint64)
    huge.workers = 4
    var hugeSeq = huge
    hugeSeq.workers = 0
    let hc = xzCompress(p, huge)
    doAssert hc == xzCompress(p, hugeSeq)
    doAssert xzDecompress(hc, decOpts) == p

  test "parallel streaming writer and stream overloads":
    let payload = makePayload(70_000, 29)
    var decOpts = defaultXzDecodeOptions()
    decOpts.workers = 4
    var seqOpts = defaultXzOptions()
    seqOpts.level = 1
    seqOpts.blockSize = 9000'u64
    seqOpts.check = xcCrc32
    let expected = xzCompress(payload, seqOpts)

    for workers in [1, 2, 4]:
      var opts = seqOpts
      opts.workers = workers
      let ss = newStringStream()
      let written = xzCompressToStream(
        newStringStream(cast[string](payload)), ss, opts)
      check written == uint64(payload.len)
      doAssert bytes(ss.data) == expected,
        "parallel streaming output differs for workers=" & $workers
      doAssert xzCompress(newStringStream(cast[string](payload)), opts) ==
        expected

    # Empty stream input / output.
    var emptyOpts = defaultXzOptions()
    emptyOpts.workers = 4
    let emptyOut = newStringStream()
    check xzCompressToStream(newStringStream(""), emptyOut, emptyOpts) == 0'u64
    doAssert bytes(emptyOut.data) ==
      xzCompress(newSeq[byte](0), emptyOpts)
    check xzDecompress(bytes(emptyOut.data), decOpts).len == 0

    # Huge block size forces the sequential streaming fallback.
    var hugeOut = newStringStream()
    var hugeOpts = defaultXzOptions()
    hugeOpts.level = 1
    hugeOpts.workers = 4
    hugeOpts.blockSize = uint64(high(int)) + 1'u64
    var hugeSeq = hugeOpts
    hugeSeq.workers = 0
    let seqOut = newStringStream()
    check xzCompressToStream(
      newStringStream(cast[string](payload)), seqOut, hugeSeq) ==
      uint64(payload.len)
    check xzCompressToStream(
      newStringStream(cast[string](payload)), hugeOut, hugeOpts) ==
      uint64(payload.len)
    doAssert bytes(hugeOut.data) == bytes(seqOut.data)

    # Decode/output overloads with workers > 1.
    var dec = defaultXzDecodeOptions()
    dec.workers = 4
    var sinkOut: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        sinkOut.add(chunk)
    check xzDecompressToSink(expected, sink, dec) == uint64(payload.len)
    doAssert sinkOut == payload

    let outStream = newStringStream()
    check xzDecompressToStream(expected, outStream, dec) ==
      uint64(payload.len)
    doAssert bytes(outStream.data) == payload

    var called = false
    let emptySink: DataSink = proc(chunk: openArray[byte]) =
      called = true
    var emptyCompressed = defaultXzDecodeOptions()
    emptyCompressed.workers = 4
    check xzDecompressToSink(
      xzCompress(newSeq[byte](0), emptyOpts), emptySink, emptyCompressed) ==
      0'u64
    check not called

  test "parallel encoder filters match sequential and roundtrip":
    let payload = makePayload(60_000, 31)
    let chains = @[
      @[delta(4)],
      @[bcj(XzFilterX86)],
      @[bcj(XzFilterRISCV, 8'u32, true)],
      @[bcj(XzFilterARM64, 16'u32, true), delta(8)],
      @[bcj(XzFilterX86), delta(4)]]
    for chain in chains:
      var seqOpts = defaultXzOptions()
      seqOpts.level = 1
      seqOpts.filters = filterChain(chain)
      seqOpts.blockSize = 15_000'u64
      seqOpts.check = xcSha256
      let expected = xzCompress(payload, seqOpts)
      var parOpts = seqOpts
      parOpts.workers = 4
      let actual = xzCompress(payload, parOpts)
      doAssert actual == expected, "parallel filter encoding differs: " & $chain
      var dec = defaultXzDecodeOptions()
      dec.workers = 4
      doAssert xzDecompress(actual, dec) == payload

  test "parallel decode of concatenated streams and padding":
    let payload = makePayload(40_000, 37)
    var o1 = defaultXzOptions()
    o1.level = 1
    o1.blockSize = 10_000'u64
    o1.check = xcCrc32
    o1.workers = 4
    let c1 = xzCompress(payload, o1)

    var o2 = defaultXzOptions()
    o2.level = 1
    o2.blockSize = 7000'u64
    o2.check = xcSha256
    o2.filters = filterChain(delta(4))
    o2.workers = 4
    let p2 = makePayload(20_000, 41)
    let c2 = xzCompress(p2, o2)

    for padLen in [0, 4, 8]:
      var combined: seq[byte] = @[]
      combined.add(c1)
      for _ in 0 ..< padLen:
        combined.add(0'u8)
      combined.add(c2)
      var dec = defaultXzDecodeOptions()
      dec.workers = 4
      let outSeq = xzDecompress(combined)
      let outPar = xzDecompress(combined, dec)
      doAssert outPar == outSeq
      doAssert outPar.len == payload.len + p2.len
      doAssert outPar[0 ..< payload.len] == payload
      doAssert outPar[payload.len .. ^1] == p2

      var noConcat = dec
      noConcat.allowConcatenatedStreams = false
      var raised = false
      try:
        discard xzDecompress(combined, noConcat)
      except PackitUnsupportedError:
        raised = true
      doAssert raised

    # A single block or an empty stream falls back to the sequential decoder.
    var single = defaultXzOptions()
    single.level = 1
    single.blockSize = 1_000_000'u64
    single.workers = 4
    let sc = xzCompress(payload, single)
    check indexInfo(sc).records.len == 1
    var dec = defaultXzDecodeOptions()
    dec.workers = 4
    doAssert xzDecompress(sc, dec) == payload

    let empty = xzCompress(newSeq[byte](0), single)
    check xzDecompress(empty, dec).len == 0

  test "parallel decode verifies checks, padding and index records":
    let payload = makePayload(20_000, 43)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 4000'u64
    opts.check = xcCrc64
    opts.workers = 4
    let compressed = xzCompress(payload, opts)
    let (records, _, _) = indexInfo(compressed)
    check records.len > 1

    # Corrupt only the check bytes of the second block: with checks enabled
    # this must fail with PackitChecksumError, with verification disabled the
    # output must still decode.
    let checkOff = blockCheckOffset(compressed, 1)
    var badCheck = compressed
    badCheck[checkOff] = badCheck[checkOff] xor 0x01'u8
    var dec = defaultXzDecodeOptions()
    dec.workers = 4
    var raised = false
    try:
      discard xzDecompress(badCheck, dec)
    except PackitChecksumError:
      raised = true
    doAssert raised

    var noVerify = dec
    noVerify.verifyChecks = false
    doAssert xzDecompress(badCheck, noVerify) == payload

    # Corrupt interior block payload; sequential and parallel both raise
    # PackitError (the exact codec/format error may differ by failure path).
    var badPayload = compressed
    let mid = 12 + (compressed.len - 12) div 2
    badPayload[mid] = badPayload[mid] xor 0xFF'u8
    var seqFailed = false
    try:
      discard xzDecompress(badPayload)
    except PackitError:
      seqFailed = true
    doAssert seqFailed
    var parFailed = false
    try:
      discard xzDecompress(badPayload, dec)
    except PackitError:
      parFailed = true
    doAssert parFailed

    # The original stream still decodes cleanly in parallel.
    doAssert xzDecompress(compressed, dec) == payload

  test "parallel decode limits and option validation":
    let payload = makePayload(12_000, 47)
    var opts = defaultXzOptions()
    opts.level = 6
    opts.blockSize = 3000'u64
    opts.workers = 4
    let compressed = xzCompress(payload, opts)
    check indexInfo(compressed).records.len == 4

    var dec = defaultXzDecodeOptions()
    dec.workers = 4
    dec.maxDecompressedSize = uint64(payload.len)
    doAssert xzDecompress(compressed, dec) == payload

    var tooSmall = dec
    tooSmall.maxDecompressedSize = uint64(payload.len - 1)
    var raised = false
    try:
      discard xzDecompress(compressed, tooSmall)
    except PackitLimitError:
      raised = true
    doAssert raised

    var tinyRatio = dec
    tinyRatio.maxCompressionRatio = 0.01
    raised = false
    try:
      discard xzDecompress(compressed, tinyRatio)
    except PackitLimitError:
      raised = true
    doAssert raised

    var tinyMem = dec
    tinyMem.maxMemoryUsage = 64'u64 * 1024'u64
    raised = false
    try:
      discard xzDecompress(compressed, tinyMem)
    except PackitLimitError:
      raised = true
    doAssert raised

    # Encoder option validation and worker error propagation.
    var badLevel = defaultXzOptions()
    badLevel.level = 10
    badLevel.workers = 4
    expect PackitFormatError:
      discard xzCompress(payload, badLevel)

    var tinyEncMem = defaultXzOptions()
    tinyEncMem.level = 1
    tinyEncMem.blockSize = 500'u64
    tinyEncMem.workers = 4
    tinyEncMem.maxMemoryUsage = 64'u64 * 1024'u64
    expect PackitLimitError:
      discard xzCompress(payload, tinyEncMem)

  test "parallel decode rejects malformed streams like sequential":
    let payload = makePayload(3000, 53)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 500'u64
    opts.workers = 4
    let compressed = xzCompress(payload, opts)
    check indexInfo(compressed).records.len == 6
    var dec = defaultXzDecodeOptions()
    dec.workers = 4

    # Empty input and trailing garbage fall back to the sequential errors.
    expect PackitFormatError:
      discard xzDecompress(newSeq[byte](0), dec)
    var trailing = compressed
    trailing.add(bytes("junk"))
    expect PackitFormatError:
      discard xzDecompress(trailing, dec)

    # Every truncation must raise a structured PackitError.
    for cut in 0 ..< compressed.len:
      let trunc = compressed[0 ..< cut]
      expect PackitError:
        discard xzDecompress(trunc, dec)

    # Mutations: whenever sequential decoding accepts a mutation, parallel
    # decoding must produce byte-identical output; otherwise both must raise
    # a structured PackitError (no crash/hang).
    var state = 0x12345678'u32
    proc next(): uint32 =
      state = state xor (state shl 13)
      state = state xor (state shr 17)
      state = state xor (state shl 5)
      state
    for _ in 0 ..< 120:
      var mutated = compressed
      let flips = 1 + int(next() mod 3'u32)
      for _ in 0 ..< flips:
        let idx = int(next() mod uint32(mutated.len))
        mutated[idx] = mutated[idx] xor byte(1 shl int(next() mod 8'u32))
      var seqOk = true
      var seqOut: seq[byte] = @[]
      try:
        seqOut = xzDecompress(mutated)
      except PackitError:
        seqOk = false
      var parOk = true
      var parOut: seq[byte] = @[]
      try:
        parOut = xzDecompress(mutated, dec)
      except PackitError:
        parOk = false
      doAssert seqOk == parOk,
        "sequential/parallel disagreement on mutated XZ stream"
      if seqOk:
        doAssert parOut == seqOut
