## Parallel per-entry ZIP compression/decompression.
##
## Entries are independent, so batch operations parallelise cleanly:
## compression happens in worker threads, local headers/payloads are
## still written sequentially in submission order (deterministic
## archives); decompression reads payload ranges concurrently
## (file-backed archives use per-thread pread via `readFileRange`).
##
## Parallelism is opt-in (`workers` in ZipWriteOptions/ZipReadOptions,
## 0 = sequential default) and requires `--threads:on`. Without
## threads every proc falls back to the sequential path with
## identical results.
##
## Thread-safety model (ORC): ordinary `ref`/`seq` values must never
## be touched from worker threads. Each job therefore owns raw
## shared buffers (`allocShared0`) for input/output bytes plus plain
## scalar metadata; workers write only their own slot, and the
## caller copies results back after joining. Writers mutate state
## only on the calling thread; readers get results indexed by entry
## order and the first error (lowest index) is re-raised there.

import std/os
import std/concurrency/cpuinfo
import std/streams
import std/strutils
import std/sequtils
import std/sysrand
import std/atomics
import ../types
import ../errors
import ../io
import ./zip_format
import ./zip_writer
import ./zip_ranges
import ./zip_crypto
import ./zip_reader

export zip_format

type
  ZipEntryData* = object
    ## One entry to write in a parallel batch.
    name*: string
    data*: seq[byte]
    compression*: CodecKind
    level*: CompressionLevel
    modified*: OptionTime
    comment*: string
    unixMode*: uint32

proc newZipEntryData*(name: string; data: openArray[byte];
                      compression: CodecKind = ccDeflate;
                      level: CompressionLevel = defaultCompressionLevel;
                      modified: OptionTime = noneTime();
                      comment: string = "";
                      unixMode: uint32 = 0'u32): ZipEntryData =
  ## Convenience constructor for `addEntriesParallel` (`data` copied).
  ZipEntryData(name: name, data: @data, compression: compression,
               level: level, modified: modified, comment: comment,
               unixMode: unixMode)

proc resolvedWorkers*(requested: int; itemCount: int): int =
  ## Effective worker count for `itemCount` items.
  ##
  ## 0/negative requested means sequential (1). Without
  ## `--threads:on` always 1. Otherwise clamp to item count and to
  ## online CPUs, minimum 1.
  if itemCount <= 1 or requested <= 1:
    return 1
  when compileOption("threads"):
    result = min(requested, itemCount)
    let cpus = countProcessors()
    if cpus > 0:
      result = min(result, cpus)
    if result < 1:
      result = 1
  else:
    result = 1

when compileOption("threads"):
  type
    CompressJobShared = object
      inPtr: ptr byte
      inLen: cint
      outPtr: ptr byte
      outLen: cint
      compression: cint
      level: cint
      errCode: cint

    CompressCtx = object
      jobs: ptr UncheckedArray[ptr CompressJobShared]
      nextIdx: Atomic[int]
      count: int

  proc compressWorker(ctx: ptr CompressCtx) {.thread, gcsafe.} =
    while true:
      let i = ctx.nextIdx.fetchAdd(1)
      if i >= ctx.count:
        break
      let job = ctx.jobs[i]
      try:
        var opts = defaultCodecOptions()
        opts.level = CompressionLevel(int(job.level))
        let codec = makeCodec(CodecKind(int(job.compression)))
        var inArr: seq[byte] = @[]
        if job.inLen > 0:
          inArr.setLen(int(job.inLen))
          copyMem(addr inArr[0], job.inPtr, int(job.inLen))
        let compressed = codec.compress(inArr, opts)
        job.outLen = cint(compressed.len)
        if compressed.len > 0:
          job.outPtr = cast[ptr byte](allocShared0(compressed.len))
          copyMem(job.outPtr, unsafeAddr compressed[0], compressed.len)
        job.errCode = 0
      except CatchableError:
        job.errCode = 1

proc addEntriesParallel*(w: ZipWriter; entries: openArray[ZipEntryData]) =
  ## Add many entries, compressing payloads in parallel.
  ##
  ## Compression runs in worker threads; headers, encryption and
  ## payload writes stay on the caller thread in submission order,
  ## so the resulting archive matches sequential `addEntry` calls
  ## (same order, same per-entry codec/level). Duplicates are
  ## rejected before any byte is written.
  ensureOpen(w)
  if entries.len == 0:
    return
  var seen: seq[string] = @[]
  for e in entries:
    let normalized = normalizeZipName(e.name)
    if isDirName(normalized):
      raise packitFormat("Parallel batch entries cannot be directories: " & e.name)
    if w.hasEntryName(normalized):
      raise packitFormat("Duplicate ZIP entry name: " & normalized)
    if normalized in seen:
      raise packitFormat("Duplicate ZIP entry name: " & normalized)
    seen.add(normalized)

  let workers = resolvedWorkers(w.opts.workers, entries.len)
  var compressedAll: seq[seq[byte]] = newSeq[seq[byte]](entries.len)
  var crcs: seq[uint32] = newSeq[uint32](entries.len)
  for i, e in entries:
    crcs[i] = crc32(e.data)

  when compileOption("threads"):
    if workers > 1:
      var sharedJobs: seq[ptr CompressJobShared] = @[]
      sharedJobs.setLen(entries.len)
      for i, e in entries:
        let job = cast[ptr CompressJobShared](allocShared0(sizeof(CompressJobShared)))
        job.inLen = cint(e.data.len)
        if e.data.len > 0:
          job.inPtr = cast[ptr byte](allocShared0(e.data.len))
          copyMem(job.inPtr, unsafeAddr e.data[0], e.data.len)
        job.compression = cint(ord(e.compression))
        job.level = cint(int(e.level))
        sharedJobs[i] = job
      let ctx = cast[ptr CompressCtx](allocShared0(sizeof(CompressCtx)))
      ctx.count = entries.len
      ctx.jobs = cast[ptr UncheckedArray[ptr CompressJobShared]](allocShared0(entries.len * sizeof(ptr CompressJobShared)))
      for i in 0 ..< entries.len:
        cast[ptr UncheckedArray[ptr CompressJobShared]](ctx.jobs)[i] = sharedJobs[i]
      ctx.nextIdx.store(0)
      var threads: seq[Thread[ptr CompressCtx]] = newSeq[Thread[ptr CompressCtx]](workers)
      for t in 0 ..< workers:
        createThread(threads[t], compressWorker, ctx)
      for th in threads.mitems:
        joinThread(th)
      deallocShared(ctx.jobs)
      deallocShared(ctx)
      for i, job in sharedJobs:
        if job.errCode != 0:
          raise packitCodec("parallel compression failed for entry " & entries[i].name)
        if job.outLen > 0:
          compressedAll[i] = newSeq[byte](int(job.outLen))
          copyMem(addr compressedAll[i][0], job.outPtr, int(job.outLen))
          deallocShared(job.outPtr)
        if job.inPtr != nil:
          deallocShared(job.inPtr)
        deallocShared(job)
    else:
      for i, e in entries:
        var opts = defaultCodecOptions()
        opts.level = e.level
        compressedAll[i] = makeCodec(e.compression).compress(e.data, opts)
  else:
    for i, e in entries:
      var opts = defaultCodecOptions()
      opts.level = e.level
      compressedAll[i] = makeCodec(e.compression).compress(e.data, opts)

  # Sequential write phase (encryption, headers, payloads, records).
  for i, e in entries:
    let normalized = normalizeZipName(e.name)
    var methodId = methodFromCodec(e.compression)
    var versionNeeded =
      if e.compression == ccDeflate: ZipVersionDefault else: ZipVersionStore
    let (dosTime, dosDate) =
      if e.modified.hasValue: toDosDateTime(e.modified.value) else: defaultDosDateTime()
    let uncompSize = uint64(e.data.len)
    let crc = crcs[i]
    var compressed = compressedAll[i]
    var flags = FlagUtf8
    var aesExtra: seq[byte] = @[]
    if w.opts.encryption == encZipCrypto:
      if w.opts.password.len == 0:
        raise packitUnsupported("ZipCrypto encryption requires a non-empty password")
      var header = urandom(ZipCryptoHeaderSize)
      if header.len != ZipCryptoHeaderSize:
        raise packitIO("Failed to generate ZipCrypto header randomness")
      header[ZipCryptoHeaderSize - 1] = byte((crc shr 24) and 0xff'u32)
      compressed = encryptZipCrypto(
        w.opts.password.toOpenArrayByte(0, w.opts.password.len - 1), header, compressed)
      flags = flags or FlagEncrypted
    elif w.opts.encryption == encAes:
      when defined(packitAes):
        let aes = encryptAesWinZip(w.opts.password, methodId, compressed)
        compressed = aes.payload
        aesExtra = aes.extra
        methodId = ZipMethodAes
        flags = flags or FlagEncrypted
      else:
        raise packitUnsupported("WinZip AES encryption requires -d:packitAes")
    let compSize = uint64(compressed.len)
    let localOffset = uint64(w.stream.getPosition())
    var localExtra: seq[byte] = @[]
    var centralExtra: seq[byte] = @[]
    if aesExtra.len > 0:
      localExtra.add(aesExtra)
      centralExtra.add(aesExtra)
    if needsZip64(uncompSize, compSize, localOffset):
      versionNeeded = ZipVersionZip64
      localExtra.add(buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false))
      centralExtra.add(buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true))
    writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate,
                     crc, compSize, uncompSize, versionNeeded, localExtra)
    if compressed.len > 0:
      w.stream.writeAllBytes(compressed)
    w.entries.add(ZipEntryRecord(
      info: EntryInfo(
        name: normalized, kind: ekFile, size: uncompSize,
        compressedSize: compSize, crc32: crc,
        modified: if e.modified.hasValue: e.modified else: noneTime(),
        codec: e.compression, comment: e.comment, unixMode: e.unixMode),
      methodId: methodId, flags: flags, versionNeeded: versionNeeded,
      localHeaderOffset: localOffset,
      externalAttrs: (e.unixMode and 0xffff'u32) shl 16,
      extra: centralExtra))

when compileOption("threads"):
  type
    ReadJobShared = object
      outPtr: ptr byte
      outLen: cint
      errCode: cint
      errBuf: array[256, byte]
      errLen: cint

    ReadCtx = object
      jobs: ptr UncheckedArray[ptr ReadJobShared]
      nextIdx: Atomic[int]
      count: int
      archivePath: cstring
      pathLen: int
      sourceKind: cint
      optsPassword: cstring
      pwLen: int
      ignoreEnc: cint
      verifyCrc: cint
      maxEntry: culonglong
      entries: ptr UncheckedArray[ZipEntryRecord]
      entryCount: int
      dataPtr: ptr byte
      dataLen: int

  proc readWorker(ctx: ptr ReadCtx) {.thread, gcsafe.} =
    while true:
      let i = ctx.nextIdx.fetchAdd(1)
      if i >= ctx.count:
        break
      let job = ctx.jobs[i]
      let rec = ctx.entries[i]
      try:
        if rec.info.kind == ekDirectory:
          job.outLen = 0
          job.errCode = 0
          continue
        var arc: ZipArchive
        arc.sourceKind = ZipSourceKind(int(ctx.sourceKind))
        if ctx.sourceKind == cint(ord(zskBytes)):
          arc.data.setLen(ctx.dataLen)
          if ctx.dataLen > 0:
            copyMem(addr arc.data[0], ctx.dataPtr, ctx.dataLen)
        arc.sourcePath = if ctx.pathLen > 0: $ctx.archivePath else: ""
        arc.sourceSize = if ctx.sourceKind == cint(ord(zskFile)):
                           getFileSize(arc.sourcePath) else: int64(ctx.dataLen)
        arc.entries.setLen(ctx.entryCount)
        for k in 0 ..< ctx.entryCount:
          arc.entries[k] = ctx.entries[k]
        arc.opts = defaultZipReadOptions()
        arc.opts.password = if ctx.pwLen > 0: $ctx.optsPassword else: ""
        arc.opts.ignoreEncryptionFlag = ctx.ignoreEnc != 0
        arc.opts.verifyCrc = ctx.verifyCrc != 0
        arc.opts.maxEntryDecompressed = uint64(ctx.maxEntry)
        let (off, compSize, checkByte) = arc.readLocalPayloadRangeEx(rec)
        let cipher =
          if compSize <= 0: @[]
          else:
            case arc.sourceKind
            of zskBytes: arc.data.toOpenArray(int(off), int(off) + compSize - 1).toSeq()
            of zskFile: readFileRange(arc.sourcePath, off, compSize)
        let plain = arc.decryptEntryPayload(rec, cipher, checkByte)
        let data = arc.decompressEntryPayload(rec, plain)
        if arc.opts.verifyCrc and crc32(data) != rec.info.crc32:
          raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)
        job.outLen = cint(data.len)
        if data.len > 0:
          job.outPtr = cast[ptr byte](allocShared0(data.len))
          copyMem(job.outPtr, unsafeAddr data[0], data.len)
        job.errCode = 0
      except CatchableError as e:
        job.errCode = 1
        let msg = e.msg
        let n = min(msg.len, 255)
        for k in 0 ..< n:
          job.errBuf[k] = byte(msg[k])
        job.errLen = cint(n)

proc readAllEntriesParallel*(z: ZipArchive): seq[seq[byte]] =
  ## Read and decompress every entry, in parallel when configured.
  ##
  ## Results are returned in entry order. The first failing entry
  ## (lowest index) re-raises its error on the caller thread.
  ## Directory entries yield empty payloads.
  result = newSeq[seq[byte]](z.entries.len)
  if z.entries.len == 0:
    return
  let workers = resolvedWorkers(z.opts.workers, z.entries.len)
  when compileOption("threads"):
    if workers > 1:
      var jobs: seq[ptr ReadJobShared] = @[]
      jobs.setLen(z.entries.len)
      for i in 0 ..< z.entries.len:
        jobs[i] = cast[ptr ReadJobShared](allocShared0(sizeof(ReadJobShared)))
      var entriesArr = z.entries
      let ctx = cast[ptr ReadCtx](allocShared0(sizeof(ReadCtx)))
      ctx.count = z.entries.len
      ctx.jobs = cast[ptr UncheckedArray[ptr ReadJobShared]](allocShared0(z.entries.len * sizeof(ptr ReadJobShared)))
      for i in 0 ..< z.entries.len:
        cast[ptr UncheckedArray[ptr ReadJobShared]](ctx.jobs)[i] = jobs[i]
      ctx.entries = cast[ptr UncheckedArray[ZipEntryRecord]](allocShared0(z.entries.len * sizeof(ZipEntryRecord)))
      for i in 0 ..< z.entries.len:
        cast[ptr UncheckedArray[ZipEntryRecord]](ctx.entries)[i] = entriesArr[i]
      ctx.entryCount = entriesArr.len
      ctx.sourceKind = cint(ord(z.sourceKind))
      ctx.pathLen = z.sourcePath.len
      ctx.archivePath = cstring(z.sourcePath)
      ctx.optsPassword = cstring(z.opts.password)
      ctx.pwLen = z.opts.password.len
      ctx.ignoreEnc = if z.opts.ignoreEncryptionFlag: 1 else: 0
      ctx.verifyCrc = if z.opts.verifyCrc: 1 else: 0
      ctx.maxEntry = culonglong(z.opts.maxEntryDecompressed)
      ctx.dataLen = z.data.len
      if z.data.len > 0:
        ctx.dataPtr = cast[ptr byte](allocShared0(z.data.len))
        copyMem(ctx.dataPtr, unsafeAddr z.data[0], z.data.len)
      ctx.nextIdx.store(0)
      var threads: seq[Thread[ptr ReadCtx]] = newSeq[Thread[ptr ReadCtx]](workers)
      for t in 0 ..< workers:
        createThread(threads[t], readWorker, ctx)
      for th in threads.mitems:
        joinThread(th)
      deallocShared(ctx.jobs)
      deallocShared(ctx.entries)
      var firstErr = -1
      var firstMsg = ""
      for i, job in jobs:
        if job.errCode != 0 and firstErr < 0:
          firstErr = i
          firstMsg.setLen(int(job.errLen))
          for k in 0 ..< int(job.errLen):
            firstMsg[k] = char(job.errBuf[k])
      for i, job in jobs:
        if firstErr < 0:
          if job.outLen > 0:
            result[i] = newSeq[byte](int(job.outLen))
            copyMem(addr result[i][0], job.outPtr, int(job.outLen))
          else:
            result[i] = @[]
        if job.outPtr != nil:
          deallocShared(job.outPtr)
        deallocShared(job)
      if ctx.dataPtr != nil:
        deallocShared(ctx.dataPtr)
      deallocShared(ctx)
      if firstErr >= 0:
        raise packitFormat("parallel read failed for entry " &
          z.entries[firstErr].info.name & ": " & firstMsg)
      return
  for i in 0 ..< z.entries.len:
    result[i] = z.readEntryData(i)
