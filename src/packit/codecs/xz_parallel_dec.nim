## Parallel XZ memory decoder.
##
## Scans the footer/index/block headers without decoding to locate complete
## blocks, decodes them concurrently into disjoint slices of one preallocated
## output buffer, then verifies the index records and stream limits in order.
## Structural inconsistencies fall back to the sequential decoder, which
## produces the authoritative error.

import std/[atomics, os]
import ../errors
import ../io
import ./xz_common
import ./xz_format
import ./xz_varint
import ./xz_dec
import ./xz_parallel_common


type
  ParallelBlockInfo = object
    offset: int
    length: int
    unpadded: uint64
    uncompressed: uint64
    checkId: XzCheckId

  DecodeBlockShared = object
    offset: csize_t
    length: csize_t
    expectedUnpadded: uint64
    expectedUncompressed: uint64
    checkId: XzCheckId

  DecodeConfigShared = object
    maxDecompressedSize: uint64
    maxMemoryUsage: uint64
    maxCompressionRatio: cdouble
    allowConcatenatedStreams: cint
    verifyChecks: cint
    blockLimit: uint64
    dataPtr: ptr UncheckedArray[byte]

  DecodeJobShared = object
    outPtr: ptr byte
    outCap: csize_t
    outLen: csize_t
    produced: uint64
    errCode: cint
    errLen: cint
    errMsg: array[WorkerErrMsgLen, byte]

  DecodeCtx = object
    cfg: DecodeConfigShared
    blocks: ptr UncheckedArray[DecodeBlockShared]
    jobs: ptr UncheckedArray[ptr DecodeJobShared]
    nextIdx: Atomic[int]
    completed: Atomic[int]
    release: Atomic[int]
    count: int

proc tryScanXzBlocks(data: openArray[byte]; opts: XzDecodeOptions;
                     blocks: var seq[ParallelBlockInfo];
                     totalCompressed: var uint64;
                     totalDeclared: var uint64): bool =
  ## Non-decoding structural scan using the footer/index to locate every
  ## block. Returns false on any inconsistency so the caller can use the
  ## sequential decoder (which produces the authoritative error).
  try:
    if data.len == 0:
      return false
    var endPos = data.len
    var streamCount = 0
    var streamsBlocks: seq[seq[ParallelBlockInfo]] = @[]
    totalCompressed = 0'u64
    totalDeclared = 0'u64
    while endPos > 0:
      while endPos >= 4 and data[endPos - 4] == 0'u8 and
          data[endPos - 3] == 0'u8 and data[endPos - 2] == 0'u8 and
          data[endPos - 1] == 0'u8:
        endPos -= 4
      if endPos == 0:
        break
      if endPos < XzStreamFooterSize:
        return false
      let footerStart = endPos - XzStreamFooterSize
      let footer = xzParseFooter(
        data.toOpenArray(footerStart, endPos - 1))
      let indexSize = footer.indexSize
      if indexSize < 8'u64 or indexSize > uint64(footerStart):
        return false
      let indexStart = footerStart - int(indexSize)
      if data[indexStart] != 0'u8:
        return false
      let bodyLen = int(indexSize) - 4
      if bodyLen < 3 or (bodyLen and 3) != 0:
        return false
      if readU32LEAt(data, indexStart + bodyLen) !=
          crc32(data.toOpenArray(indexStart, indexStart + bodyLen - 1)):
        return false
      var pos = 1
      var count = 0'u64
      if not tryDecodeXzVarint(
          data.toOpenArray(indexStart, indexStart + bodyLen - 1), pos, count):
        return false
      if count > uint64(bodyLen div 2):
        return false
      var records = newSeq[XzIndexRecord](int(count))
      var blocksBytes = 0'u64
      for i in 0 ..< int(count):
        var unpadded = 0'u64
        var uncompressed = 0'u64
        if not tryDecodeXzVarint(
              data.toOpenArray(indexStart, indexStart + bodyLen - 1),
              pos, unpadded) or
            not tryDecodeXzVarint(
              data.toOpenArray(indexStart, indexStart + bodyLen - 1),
              pos, uncompressed):
          return false
        if unpadded < 5'u64 or unpadded > high(uint64) - 3'u64:
          return false
        let rounded = (unpadded + 3'u64) and not 3'u64
        if rounded > high(uint64) - blocksBytes:
          return false
        blocksBytes += rounded
        if uncompressed > high(uint64) - totalDeclared:
          return false
        totalDeclared += uncompressed
        records[i] = XzIndexRecord(unpaddedSize: unpadded,
                                   uncompressedSize: uncompressed)
      if pos > bodyLen:
        return false
      for i in pos ..< bodyLen:
        if data[indexStart + i] != 0'u8:
          return false
      let overhead = blocksBytes + uint64(XzStreamHeaderSize)
      if overhead > uint64(indexStart):
        return false
      let streamStart = indexStart - int(overhead)
      let headerFlags = xzParseStreamHeader(
        data.toOpenArray(streamStart, streamStart + XzStreamHeaderSize - 1))
      if headerFlags.check != footer.flags.check:
        return false
      let checkSize = uint64(xzCheckSize(headerFlags.check))
      var streamBlocks = newSeq[ParallelBlockInfo](int(count))
      var blockPos = streamStart + XzStreamHeaderSize
      for i, rec in records:
        if blockPos >= indexStart or data[blockPos] == 0'u8:
          return false
        let hdrLen = (int(data[blockPos]) + 1) * 4
        if blockPos + hdrLen > indexStart:
          return false
        discard xzParseBlockHeader(
          data.toOpenArray(blockPos, blockPos + hdrLen - 1))
        if rec.unpaddedSize < uint64(hdrLen) + checkSize + 1'u64:
          return false
        let compressedSize = rec.unpaddedSize - uint64(hdrLen) - checkSize
        let pad = (4'u64 - (compressedSize and 3'u64)) and 3'u64
        let total = uint64(hdrLen) + compressedSize + pad + checkSize
        if total > uint64(indexStart - blockPos):
          return false
        streamBlocks[i] = ParallelBlockInfo(
          offset: blockPos,
          length: int(total),
          unpadded: rec.unpaddedSize,
          uncompressed: rec.uncompressedSize,
          checkId: headerFlags.check)
        blockPos += int(total)
      if blockPos != indexStart:
        return false
      let streamBytes = uint64(endPos - streamStart)
      if streamBytes > high(uint64) - totalCompressed:
        return false
      totalCompressed += streamBytes
      streamsBlocks.add streamBlocks
      inc streamCount
      endPos = streamStart

    if streamCount == 0:
      return false
    if not opts.allowConcatenatedStreams and streamCount > 1:
      return false
    blocks = @[]
    for i in countdown(streamsBlocks.len - 1, 0):
      for b in streamsBlocks[i]:
        blocks.add b
    result = true
  except PackitError:
    result = false

when compileOption("threads"):
  proc decodeWorker(ctx: ptr DecodeCtx) {.thread, gcsafe.} =
    var opts = defaultXzDecodeOptions()
    opts.maxDecompressedSize = ctx.cfg.maxDecompressedSize
    opts.maxMemoryUsage = ctx.cfg.maxMemoryUsage
    opts.maxCompressionRatio = ctx.cfg.maxCompressionRatio
    opts.allowConcatenatedStreams = ctx.cfg.allowConcatenatedStreams != 0
    opts.verifyChecks = ctx.cfg.verifyChecks != 0
    opts.workers = 0
    while true:
      let i = ctx.nextIdx.fetchAdd(1)
      if i >= ctx.count:
        break
      let job = ctx.jobs[i]
      let blk = ctx.blocks[i]
      try:
        let p = cast[ptr UncheckedArray[byte]](
          cast[uint](ctx.cfg.dataPtr) + uint(blk.offset))
        var res: DecodedXzBlock
        {.cast(gcsafe).}:
          res = decodeXzBlockToMem(p.toOpenArray(0, int(blk.length) - 1),
                                   opts, blk.checkId,
                                   ctx.cfg.blockLimit,
                                   blk.expectedUncompressed)
        if res.uncompressed != blk.expectedUncompressed or
            res.unpaddedSize != blk.expectedUnpadded:
          raise packitFormat("XZ index record does not match block")
        if csize_t(res.data.len) > job.outCap:
          raise packitFormat("XZ decoded block exceeds index size")
        job.produced = res.uncompressed
        job.outLen = csize_t(res.data.len)
        if res.data.len > 0:
          copyMem(job.outPtr, unsafeAddr res.data[0], res.data.len)
        job.errCode = 0
      except CatchableError as e:
        storeError(e.msg, job.errMsg, job.errLen, job.errCode, e)
      discard ctx.completed.fetchAdd(1)
    while ctx.release.load() == 0:
      sleep(1)

proc xzDecodeMemoryParallel*(data: openArray[byte];
                             opts: XzDecodeOptions): seq[byte] =
  ## Memory-buffer XZ decoding with parallel block decoding. Falls back to
  ## the sequential decoder when there is no parallel work, threading is
  ## unavailable, or the stream structure cannot be scanned up front.
  if opts.workers <= 1:
    return xzDecodeMemory(data, opts)
  var blocks: seq[ParallelBlockInfo] = @[]
  var totalCompressed = 0'u64
  var totalDeclared = 0'u64
  if not tryScanXzBlocks(data, opts, blocks, totalCompressed,
                         totalDeclared) or blocks.len <= 1:
    var seqOpts = opts
    seqOpts.workers = 0
    return xzDecodeMemory(data, seqOpts)
  let workers = resolvedXzWorkers(opts.workers, blocks.len)
  if workers <= 1:
    var seqOpts = opts
    seqOpts.workers = 0
    return xzDecodeMemory(data, seqOpts)

  when compileOption("threads"):
    # The direct-output fast path allocates the final buffer from the
    # non-validating index hint, bounded exactly like the sequential
    # preallocation (64 MiB, 1024x input, configured limits). Larger streams
    # use the sequential decoder (still fully validated).
    const MaxParallelPrealloc = 64'u64 * 1024'u64 * 1024'u64
    var cap = min(totalDeclared, MaxParallelPrealloc)
    if data.len > 0:
      let n = uint64(data.len)
      let ratioCap =
        if n > (high(uint64) shr 10): high(uint64) else: n shl 10
      if cap > ratioCap:
        cap = ratioCap
    if opts.maxDecompressedSize > 0'u64 and cap > opts.maxDecompressedSize:
      cap = opts.maxDecompressedSize
    if opts.maxCompressionRatio > 0.0:
      let ratioLimit = float64(data.len) * opts.maxCompressionRatio
      if ratioLimit < float64(cap):
        cap = if ratioLimit <= 0.0: 0'u64 else: uint64(ratioLimit)
    if totalDeclared > cap or totalDeclared > uint64(high(int)):
      var seqOpts = opts
      seqOpts.workers = 0
      return xzDecodeMemory(data, seqOpts)

    result = newSeqUninit[byte](int(totalDeclared))
    let blockLimit = opts.maxDecompressedSize
    var jobs = newSeq[ptr DecodeJobShared](blocks.len)
    var outPos = 0
    for i in 0 ..< blocks.len:
      let job = cast[ptr DecodeJobShared](allocShared0(sizeof(DecodeJobShared)))
      jobs[i] = job
      let expected = int(blocks[i].uncompressed)
      job.outCap = csize_t(expected)
      if expected > 0:
        job.outPtr = cast[ptr byte](addr result[outPos])
      outPos += expected
    let ctx = cast[ptr DecodeCtx](allocShared0(sizeof(DecodeCtx)))
    ctx.cfg.maxDecompressedSize = opts.maxDecompressedSize
    ctx.cfg.maxMemoryUsage = opts.maxMemoryUsage
    ctx.cfg.maxCompressionRatio = cdouble(opts.maxCompressionRatio)
    ctx.cfg.allowConcatenatedStreams =
      if opts.allowConcatenatedStreams: 1 else: 0
    ctx.cfg.verifyChecks = if opts.verifyChecks: 1 else: 0
    ctx.cfg.blockLimit = blockLimit
    if data.len > 0:
      ctx.cfg.dataPtr = cast[ptr UncheckedArray[byte]](unsafeAddr data[0])
    ctx.count = blocks.len
    ctx.blocks = cast[ptr UncheckedArray[DecodeBlockShared]](
      allocShared0(blocks.len * sizeof(DecodeBlockShared)))
    for i, b in blocks:
      cast[ptr UncheckedArray[DecodeBlockShared]](ctx.blocks)[i] =
        DecodeBlockShared(
          offset: csize_t(b.offset),
          length: csize_t(b.length),
          expectedUnpadded: b.unpadded,
          expectedUncompressed: b.uncompressed,
          checkId: b.checkId)
    ctx.jobs = cast[ptr UncheckedArray[ptr DecodeJobShared]](
      allocShared0(blocks.len * sizeof(ptr DecodeJobShared)))
    for i in 0 ..< blocks.len:
      cast[ptr UncheckedArray[ptr DecodeJobShared]](ctx.jobs)[i] = jobs[i]
    ctx.nextIdx.store(0)
    ctx.completed.store(0)
    ctx.release.store(0)
    var threads: seq[Thread[ptr DecodeCtx]] =
      newSeq[Thread[ptr DecodeCtx]](workers)
    for t in 0 ..< workers:
      createThread(threads[t], decodeWorker, ctx)
    while ctx.completed.load() < blocks.len:
      sleep(1)

    var firstErr = -1
    var firstErrCode = XzErrFormat
    var firstMsg = ""
    var totalOut = 0'u64
    for i, job in jobs:
      if job.errCode != 0 and firstErr < 0:
        firstErr = i
        firstErrCode = job.errCode
        firstMsg = loadError(job.errMsg, job.errLen)
    if firstErr < 0:
      for job in jobs:
        if job.produced > high(uint64) - totalOut:
          firstErr = 0
          firstErrCode = XzErrLimit
          firstMsg = "XZ decompressed size exceeds limit"
          break
        totalOut += job.produced
      if firstErr < 0 and opts.maxDecompressedSize > 0'u64 and
          totalOut > opts.maxDecompressedSize:
        firstErr = 0
        firstErrCode = XzErrLimit
        firstMsg = "XZ decompressed size exceeds limit"
    if firstErr < 0 and totalOut > uint64(high(int)):
      firstErr = 0
      firstErrCode = XzErrLimit
      firstMsg = "XZ decompressed size exceeds limit"
    if firstErr < 0:
      for job in jobs:
        if job.outLen != job.outCap:
          firstErr = 0
          firstErrCode = XzErrFormat
          firstMsg = "XZ index record does not match block"
          break
    ctx.release.store(1)
    for th in threads.mitems:
      joinThread(th)
    deallocShared(ctx.jobs)
    deallocShared(ctx.blocks)
    deallocShared(ctx)
    for job in jobs:
      deallocShared(job)
    if firstErr >= 0:
      raiseXzWorkerError(firstErrCode, firstMsg)
    if opts.maxCompressionRatio > 0.0:
      if totalCompressed == 0'u64:
        if totalOut > 0'u64:
          raise packitLimit("XZ compression ratio exceeds limit")
      elif float64(totalOut) >
          float64(totalCompressed) * opts.maxCompressionRatio:
        raise packitLimit("XZ compression ratio exceeds limit")
    return result
  else:
    var seqOpts = opts
    seqOpts.workers = 0
    return xzDecodeMemory(data, seqOpts)
