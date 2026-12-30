## Parallel XZ block encoder.
##
## Splits the input at ``opts.blockSize`` boundaries and encodes complete
## XZ blocks concurrently. Each block is independent (own LZMA2 state,
## dictionary, filter chain and integrity check), so output bytes are
## identical to the sequential streaming writer.

import std/[atomics, os, streams]
import ../errors
import ../io
import ./xz_common
import ./xz_format
import ./xz_enc
import ./xz_parallel_common

func effectiveXzBlockSize(opts: XzOptions): uint64 =
  if opts.blockSize == 0'u64: XzDefaultBlockSize else: opts.blockSize

func effectiveXzMemLimit(opts: XzOptions): uint64 =
  if opts.maxMemoryUsage == 0'u64: XzDefaultMaxMemoryUsage
  else: opts.maxMemoryUsage

type
  EncConfigShared = object
    level: cint
    checkId: XzCheckId
    memLimit: uint64
    dictSize: uint32
    filterCount: cint
    filterIds: array[XzMaxFilters, uint64]
    filterPropLen: array[XzMaxFilters, cint]
    filterProps: array[XzMaxFilters, array[4, byte]]

  EncodeJobShared = object
    inPtr: ptr UncheckedArray[byte]
    inLen: csize_t
    outPtr: ptr byte
    outLen: csize_t
    unpadded: uint64
    uncompressed: uint64
    errCode: cint
    errLen: cint
    errMsg: array[WorkerErrMsgLen, byte]

  EncodeCtx = object
    cfg: EncConfigShared
    jobs: ptr UncheckedArray[ptr EncodeJobShared]
    nextIdx: Atomic[int]
    completed: Atomic[int]
    release: Atomic[int]
    count: int

proc fillEncConfig(opts: XzOptions): EncConfigShared =
  let built = buildXzEncoderFilters(opts)
  result.level = cint(opts.level)
  result.checkId = opts.check
  result.memLimit = effectiveXzMemLimit(opts)
  result.dictSize = built.dictSize
  result.filterCount = cint(built.filters.len)
  for i, f in built.filters:
    if f.properties.len > 4:
      raise packitFormat("XZ filter properties are too long for parallel encoding")
    result.filterIds[i] = uint64(f.id)
    result.filterPropLen[i] = cint(f.properties.len)
    for j in 0 ..< f.properties.len:
      result.filterProps[i][j] = f.properties[j]

proc decodeEncFilters(cfg: EncConfigShared): seq[XzFilter] =
  result = newSeq[XzFilter](int(cfg.filterCount))
  for i in 0 ..< int(cfg.filterCount):
    var f = XzFilter(id: XzFilterId(cfg.filterIds[i]))
    let n = int(cfg.filterPropLen[i])
    if n > 0:
      f.properties = newSeq[byte](n)
      for j in 0 ..< n:
        f.properties[j] = cfg.filterProps[i][j]
    result[i] = f

proc encodeBlocksSequential(data: openArray[byte]; blockSize: uint64;
                            filters: openArray[XzFilter];
                            cfg: EncConfigShared): seq[EncodedXzBlock] =
  if data.len == 0:
    return @[]
  let checkId = cfg.checkId
  var off = 0'u64
  let total = uint64(data.len)
  while off < total:
    let take = uint64(min(blockSize, total - off))
    let start = int(off)
    let stop = start + int(take) - 1
    result.add encodeXzBlock(data.toOpenArray(start, stop), filters,
                             cfg.dictSize, checkId, int(cfg.level),
                             cfg.memLimit)
    off += take

when compileOption("threads"):
  proc encodeWorker(ctx: ptr EncodeCtx) {.thread, gcsafe.} =
    var ownedOut: seq[ptr byte] = @[]
    let filters = decodeEncFilters(ctx.cfg)
    let checkId = ctx.cfg.checkId
    while true:
      let i = ctx.nextIdx.fetchAdd(1)
      if i >= ctx.count:
        break
      let job = ctx.jobs[i]
      try:
        if job.inLen == 0:
          raise packitCodec("Empty XZ block in parallel encoder")
        var encoded: EncodedXzBlock
        {.cast(gcsafe).}:
          encoded = encodeXzBlock(job.inPtr.toOpenArray(0, int(job.inLen) - 1),
                                  filters, ctx.cfg.dictSize, checkId,
                                  int(ctx.cfg.level), ctx.cfg.memLimit)
        job.unpadded = encoded.record.unpaddedSize
        job.uncompressed = encoded.record.uncompressedSize
        job.outLen = csize_t(encoded.bytes.len)
        if encoded.bytes.len > 0:
          let p = cast[ptr byte](allocShared0(encoded.bytes.len))
          copyMem(p, unsafeAddr encoded.bytes[0], encoded.bytes.len)
          job.outPtr = p
          ownedOut.add(p)
        job.errCode = 0
      except CatchableError as e:
        storeError(e.msg, job.errMsg, job.errLen, job.errCode, e)
      discard ctx.completed.fetchAdd(1)
    while ctx.release.load() == 0:
      sleep(1)
    for p in ownedOut:
      deallocShared(p)

proc xzEncodeBlocksParallel*(data: openArray[byte]; opts: XzOptions;
                             overrideBlockSize: uint64 = 0'u64):
                             seq[EncodedXzBlock] =
  ## Encode ``data`` as one or more complete XZ blocks in parallel.
  ## Block boundaries use ``opts.blockSize`` (or ``overrideBlockSize`` when
  ## non-zero). The returned block bytes are byte-identical to ``XzStreamWriter``.
  let cfg = fillEncConfig(opts)
  let blockSize =
    if overrideBlockSize > 0'u64: overrideBlockSize
    else: effectiveXzBlockSize(opts)
  if blockSize == 0'u64:
    raise packitFormat("XZ block size cannot be zero")
  if data.len == 0:
    return @[]
  let blockCount =
    if uint64(data.len) <= blockSize: 1
    else: int(1'u64 + (uint64(data.len) - 1'u64) div blockSize)
  let workers = resolvedXzWorkers(opts.workers, blockCount)
  if workers <= 1:
    when compileOption("threads"):
      let filters = decodeEncFilters(cfg)
    else:
      let filters = decodeEncFilters(cfg)
    return encodeBlocksSequential(data, blockSize, filters, cfg)

  when compileOption("threads"):
    var jobs = newSeq[ptr EncodeJobShared](blockCount)
    for i in 0 ..< blockCount:
      let job = cast[ptr EncodeJobShared](allocShared0(sizeof(EncodeJobShared)))
      let off = uint64(i) * blockSize
      let take = uint64(min(blockSize, uint64(data.len) - off))
      job.inPtr = cast[ptr UncheckedArray[byte]](
        cast[uint](unsafeAddr data[0]) + cast[uint](off))
      job.inLen = csize_t(take)
      jobs[i] = job
    let ctx = cast[ptr EncodeCtx](allocShared0(sizeof(EncodeCtx)))
    ctx.cfg = cfg
    ctx.count = blockCount
    ctx.jobs = cast[ptr UncheckedArray[ptr EncodeJobShared]](
      allocShared0(blockCount * sizeof(ptr EncodeJobShared)))
    for i in 0 ..< blockCount:
      cast[ptr UncheckedArray[ptr EncodeJobShared]](ctx.jobs)[i] = jobs[i]
    ctx.nextIdx.store(0)
    ctx.completed.store(0)
    ctx.release.store(0)
    var threads: seq[Thread[ptr EncodeCtx]] =
      newSeq[Thread[ptr EncodeCtx]](workers)
    for t in 0 ..< workers:
      createThread(threads[t], encodeWorker, ctx)
    while ctx.completed.load() < blockCount:
      sleep(1)

    var firstErr = -1
    var firstErrCode = XzErrFormat
    var firstMsg = ""
    for i, job in jobs:
      if job.errCode != 0 and firstErr < 0:
        firstErr = i
        firstErrCode = job.errCode
        firstMsg = loadError(job.errMsg, job.errLen)
    result = newSeq[EncodedXzBlock](blockCount)
    if firstErr < 0:
      for i, job in jobs:
        if job.outLen > 0:
          let n = int(job.outLen)
          result[i].bytes = newSeq[byte](n)
          copyMem(addr result[i].bytes[0], job.outPtr, n)
        result[i].record = XzIndexRecord(
          unpaddedSize: job.unpadded,
          uncompressedSize: job.uncompressed)
    ctx.release.store(1)
    for th in threads.mitems:
      joinThread(th)
    deallocShared(ctx.jobs)
    deallocShared(ctx)
    for job in jobs:
      deallocShared(job)
    if firstErr >= 0:
      raiseXzWorkerError(firstErrCode,
        "parallel XZ block encoding failed for block " & $firstErr &
        ": " & firstMsg)
    return result
  else:
    let filters = decodeEncFilters(cfg)
    return encodeBlocksSequential(data, blockSize, filters, cfg)

proc xzCompressMemoryParallel*(data: openArray[byte];
                               opts: XzOptions): seq[byte] =
  ## Whole-buffer XZ compression with parallel block encoding. Produces the
  ## same stream bytes as ``xzCompress`` with ``workers == 0``.
  discard fillEncConfig(opts)
  let flags = XzStreamFlags(check: opts.check)
  let header = xzBuildStreamHeader(flags)
  if data.len == 0:
    let index = xzBuildIndex([])
    result = newSeqOfCap[byte](header.len + index.len + XzStreamFooterSize)
    result.add(header)
    result.add(index)
    result.add(xzBuildFooter(flags, uint64(index.len)))
    return result
  let blocks = xzEncodeBlocksParallel(data, opts)
  var records = newSeq[XzIndexRecord](blocks.len)
  var totalLen = header.len
  for i, b in blocks:
    records[i] = b.record
    totalLen += b.bytes.len
  let index = xzBuildIndex(records)
  totalLen += index.len + XzStreamFooterSize
  result = newSeqOfCap[byte](totalLen)
  result.add(header)
  for b in blocks:
    result.add(b.bytes)
  result.add(index)
  result.add(xzBuildFooter(flags, uint64(index.len)))

proc xzCompressToStreamParallel*(input, output: Stream;
                                 opts: XzOptions): uint64 =
  ## Streaming XZ compression with bounded waves of parallel-compressed
  ## blocks. Memory is bounded by ``workers * blockSize`` plus one encoded
  ## wave; block bytes are identical to the sequential writer.
  if input.isNil:
    raise packitIO("Input stream is nil")
  if output.isNil:
    raise packitIO("Output stream is nil")
  discard fillEncConfig(opts) # validate level/filters/dictionary up front
  let blockSize = effectiveXzBlockSize(opts)
  if blockSize == 0'u64:
    raise packitFormat("XZ block size cannot be zero")
  var workers = resolvedXzWorkers(opts.workers, opts.workers)
  if workers < 1:
    workers = 1
  # Fall back to the sequential streaming writer when the wave cannot be
  # represented as an int-sized buffer (extreme block sizes).
  if blockSize > uint64(high(int)) or
      uint64(workers) > uint64(high(int)) div max(1'u64, blockSize):
    var w = initXzStreamWriter(output, opts)
    var buf {.noinit.}: array[64 * 1024, byte]
    var total = 0'u64
    while true:
      let n = input.readData(addr buf[0], buf.len)
      if n <= 0:
        break
      w.write(buf.toOpenArray(0, n - 1))
      total += uint64(n)
    w.finish()
    return total

  let flags = XzStreamFlags(check: opts.check)
  output.writeAllBytes(xzBuildStreamHeader(flags))
  let waveTarget = int(uint64(workers) * blockSize)
  var records: seq[XzIndexRecord] = @[]
  var total = 0'u64
  var wave: seq[byte] = @[]
  var chunk: array[64 * 1024, byte]

  while true:
    wave.setLen(0)
    var eof = false
    while wave.len < waveTarget:
      let want = min(chunk.len, waveTarget - wave.len)
      let n = input.readData(addr chunk[0], want)
      if n <= 0:
        eof = true
        break
      let oldLen = wave.len
      wave.setLen(oldLen + n)
      copyMem(addr wave[oldLen], addr chunk[0], n)
    if wave.len > 0:
      total += uint64(wave.len)
      let blocks = xzEncodeBlocksParallel(wave, opts,
                                          overrideBlockSize = blockSize)
      for b in blocks:
        output.writeAllBytes(b.bytes)
        records.add(b.record)
    if eof:
      break

  let index = xzBuildIndex(records)
  output.writeAllBytes(index)
  output.writeAllBytes(xzBuildFooter(flags, uint64(index.len)))
  total
