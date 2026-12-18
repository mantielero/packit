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
when defined(packitAes):
  import ./zip_aes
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
      inLen: csize_t
      outPtr: ptr byte
      outLen: csize_t
      compression: cint
      level: cint
      errCode: cint

    CompressCtx = object
      jobs: ptr UncheckedArray[ptr CompressJobShared]
      nextIdx: Atomic[int]
      completed: Atomic[int]
      release: Atomic[int]
      count: int

  proc compressWorker(ctx: ptr CompressCtx) {.thread, gcsafe.} =
    # Output buffers are allocated here and freed here once the caller has
    # copied them. Freeing worker-allocated shared memory from the main
    # thread after the worker exits crashes on Windows with ORC (Nim 2.2.4).
    var ownedOut: seq[ptr byte] = @[]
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
        job.outLen = csize_t(compressed.len)
        if compressed.len > 0:
          job.outPtr = cast[ptr byte](allocShared0(compressed.len))
          copyMem(job.outPtr, unsafeAddr compressed[0], compressed.len)
          ownedOut.add(job.outPtr)
        job.errCode = 0
      except CatchableError:
        job.errCode = 1
      discard ctx.completed.fetchAdd(1)
    while ctx.release.load() == 0:
      sleep(1)
    for p in ownedOut:
      deallocShared(p)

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
        job.inLen = csize_t(e.data.len)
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
      ctx.completed.store(0)
      ctx.release.store(0)
      var threads: seq[Thread[ptr CompressCtx]] = newSeq[Thread[ptr CompressCtx]](workers)
      for t in 0 ..< workers:
        createThread(threads[t], compressWorker, ctx)
      while ctx.completed.load() < entries.len:
        sleep(1)
      var firstErr = -1
      for i, job in sharedJobs:
        if job.errCode != 0:
          if firstErr < 0:
            firstErr = i
        elif job.outLen > 0:
          compressedAll[i] = newSeq[byte](int(job.outLen))
          copyMem(addr compressedAll[i][0], job.outPtr, int(job.outLen))
      ctx.release.store(1)
      for th in threads.mitems:
        joinThread(th)
      deallocShared(ctx.jobs)
      deallocShared(ctx)
      for job in sharedJobs:
        if job.inPtr != nil:
          deallocShared(job.inPtr)
        deallocShared(job)
      if firstErr >= 0:
        raise packitCodec("parallel compression failed for entry " & entries[firstErr].name)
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
    if e.modified.hasValue:
      centralExtra.add(buildExtendedTimestamp(e.modified.value))
      centralExtra.add(buildNtfsTimestamp(e.modified.value))
    if w.opts.unixUid != 0'u32 or w.opts.unixGid != 0'u32:
      centralExtra.add(buildUxIds(w.opts.unixUid, w.opts.unixGid))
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
      outLen: csize_t
      errCode: cint
      errBuf: array[256, byte]
      errLen: cint

    ReadEntryWork = object
      ## Precomputed per-entry work, built once on the caller thread.
      off: int64
      compSize: cint
      checkByte: byte
      isDir: bool
      expectedSize: uint64
      crcExpected: uint32
      codec: CodecKind
      flags: uint16
      methodId: uint16
      extraPtr: ptr byte
      extraLen: int
      namePtr: ptr byte
      nameLen: int

    ReadCtx = object
      jobs: ptr UncheckedArray[ptr ReadJobShared]
      work: ptr UncheckedArray[ReadEntryWork]
      nextIdx: Atomic[int]
      completed: Atomic[int]
      release: Atomic[int]
      count: int
      archivePath: cstring
      pathLen: int
      sourceKind: cint
      optsPassword: cstring
      pwLen: int
      ignoreEnc: cint
      verifyCrc: cint
      maxEntryDecompressed: culonglong
      maxTotalDecompressed: culonglong
      maxCompressionRatio: cuint
      dataPtr: ptr byte
      dataLen: csize_t

  proc readWorker(ctx: ptr ReadCtx) {.thread, gcsafe.} =
    # See compressWorker: output buffers are freed by the worker itself.
    var ownedOut: seq[ptr byte] = @[]
    while true:
      let i = ctx.nextIdx.fetchAdd(1)
      if i >= ctx.count:
        break
      let job = ctx.jobs[i]
      let wk = ctx.work[i]
      try:
        if wk.isDir:
          job.outLen = csize_t(0)
          job.errCode = 0
          discard ctx.completed.fetchAdd(1)
          continue
        var cipher: seq[byte] = @[]
        if wk.compSize > 0:
          if ctx.dataPtr != nil:
            # Bytes archive or mmap-backed file: shared read-only view.
            cipher.setLen(int(wk.compSize))
            copyMem(addr cipher[0], cast[pointer](cast[uint](ctx.dataPtr) + uint(wk.off)), int(wk.compSize))
          else:
            let pathStr = if ctx.pathLen > 0: $ctx.archivePath else: ""
            cipher = readFileRange(pathStr, wk.off, int(wk.compSize))
        # Reconstruct a minimal record for decrypt/decompress helpers.
        var rec: ZipEntryRecord
        if wk.nameLen > 0:
          rec.info.name.setLen(wk.nameLen)
          copyMem(addr rec.info.name[0], wk.namePtr, wk.nameLen)
        rec.info.kind = ekFile
        rec.info.size = wk.expectedSize
        rec.info.compressedSize = uint64(wk.compSize)
        rec.info.crc32 = wk.crcExpected
        rec.info.codec = wk.codec
        rec.methodId = wk.methodId
        rec.flags = wk.flags
        if wk.extraLen > 0:
          rec.extra.setLen(wk.extraLen)
          copyMem(addr rec.extra[0], wk.extraPtr, wk.extraLen)
        var arc: ZipArchive
        arc.sourceKind = ZipSourceKind(int(ctx.sourceKind))
        arc.opts = defaultZipReadOptions()
        arc.opts.password = if ctx.pwLen > 0: $ctx.optsPassword else: ""
        arc.opts.ignoreEncryptionFlag = ctx.ignoreEnc != 0
        arc.opts.verifyCrc = ctx.verifyCrc != 0
        arc.opts.maxEntryDecompressed = uint64(ctx.maxEntryDecompressed)
        arc.opts.maxTotalDecompressed = uint64(ctx.maxTotalDecompressed)
        arc.opts.maxCompressionRatio = uint32(ctx.maxCompressionRatio)
        let plain = arc.decryptEntryPayload(rec, cipher, wk.checkByte)
        let data = arc.decompressEntryPayload(rec, plain)
        if arc.opts.verifyCrc and rec.methodId != ZipMethodAes and crc32(data) != rec.info.crc32:
          raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)
        job.outLen = csize_t(data.len)
        if data.len > 0:
          job.outPtr = cast[ptr byte](allocShared0(data.len))
          copyMem(job.outPtr, unsafeAddr data[0], data.len)
          ownedOut.add(job.outPtr)
        job.errCode = 0
      except CatchableError as e:
        job.errCode = 1
        let msg = e.msg
        let n = min(msg.len, 255)
        for k in 0 ..< n:
          job.errBuf[k] = byte(msg[k])
        job.errLen = cint(n)
      discard ctx.completed.fetchAdd(1)
    while ctx.release.load() == 0:
      sleep(1)
    for p in ownedOut:
      deallocShared(p)

proc readAllEntriesParallel*(z: ZipArchive): seq[seq[byte]] =
  ## Read and decompress every entry, in parallel when configured.
  ##
  ## Results are returned in entry order. The first failing entry
  ## (lowest index) re-raises its error on the caller thread.
  ## Directory entries yield empty payloads.
  ##
  ## Cost is linear in entries+archive size: payload ranges are
  ## resolved once on the caller thread, and workers share the
  ## archive bytes / entry table by read-only pointer (no per-entry
  ## copies of either). In-flight memory is bounded by the workers'
  ## current entries (one decompressed payload per worker).
  result = newSeq[seq[byte]](z.entries.len)
  if z.entries.len == 0:
    return
  let workers = resolvedWorkers(z.opts.workers, z.entries.len)
  when compileOption("threads"):
    if workers > 1:
      # Precompute ranges once (also surfaces encrypted-without-password
      # and malformed-local-header errors before any thread starts).
      var workSeq: seq[ReadEntryWork] = @[]
      workSeq.setLen(z.entries.len)
      for i, rec in z.entries:
        if rec.info.kind == ekDirectory:
          workSeq[i].isDir = true
          continue
        let (off, compSize, checkByte) = z.readLocalPayloadRangeEx(rec)
        workSeq[i].off = off
        workSeq[i].compSize = cint(compSize)
        workSeq[i].checkByte = checkByte
        workSeq[i].expectedSize = rec.info.size
        workSeq[i].crcExpected = rec.info.crc32
        workSeq[i].codec = rec.info.codec
        workSeq[i].flags = rec.flags
        workSeq[i].methodId = rec.methodId
        if rec.extra.len > 0:
          workSeq[i].extraPtr = cast[ptr byte](allocShared0(rec.extra.len))
          copyMem(workSeq[i].extraPtr, unsafeAddr rec.extra[0], rec.extra.len)
          workSeq[i].extraLen = rec.extra.len
        if rec.info.name.len > 0:
          workSeq[i].namePtr = cast[ptr byte](allocShared0(rec.info.name.len))
          copyMem(workSeq[i].namePtr, unsafeAddr rec.info.name[0], rec.info.name.len)
          workSeq[i].nameLen = rec.info.name.len

      var jobs: seq[ptr ReadJobShared] = @[]
      jobs.setLen(z.entries.len)
      for i in 0 ..< z.entries.len:
        jobs[i] = cast[ptr ReadJobShared](allocShared0(sizeof(ReadJobShared)))

      let ctx = cast[ptr ReadCtx](allocShared0(sizeof(ReadCtx)))
      ctx.count = z.entries.len
      ctx.jobs = cast[ptr UncheckedArray[ptr ReadJobShared]](allocShared0(z.entries.len * sizeof(ptr ReadJobShared)))
      for i in 0 ..< z.entries.len:
        cast[ptr UncheckedArray[ptr ReadJobShared]](ctx.jobs)[i] = jobs[i]
      ctx.work = cast[ptr UncheckedArray[ReadEntryWork]](allocShared0(workSeq.len * sizeof(ReadEntryWork)))
      for i in 0 ..< workSeq.len:
        cast[ptr UncheckedArray[ReadEntryWork]](ctx.work)[i] = workSeq[i]
      ctx.sourceKind = cint(ord(z.sourceKind))
      ctx.pathLen = z.sourcePath.len
      ctx.archivePath = cstring(z.sourcePath)
      ctx.optsPassword = cstring(z.opts.password)
      ctx.pwLen = z.opts.password.len
      ctx.ignoreEnc = if z.opts.ignoreEncryptionFlag: 1 else: 0
      ctx.verifyCrc = if z.opts.verifyCrc: 1 else: 0
      ctx.maxEntryDecompressed = culonglong(z.opts.maxEntryDecompressed)
      ctx.maxTotalDecompressed = culonglong(z.opts.maxTotalDecompressed)
      ctx.maxCompressionRatio = cuint(z.opts.maxCompressionRatio)
      ctx.dataLen = csize_t(z.data.len)
      if z.data.len > 0:
        # Share caller buffer read-only: no copy. Caller must keep
        # `z` alive for the call duration (it does: by-value param).
        ctx.dataPtr = unsafeAddr z.data[0]
      elif z.sourceMapped:
        # mmap-backed file: share the mapping read-only, no copies.
        ctx.dataPtr = cast[ptr byte](z.sourceMap.mem)
        ctx.dataLen = csize_t(z.sourceSize)
      ctx.nextIdx.store(0)
      ctx.completed.store(0)
      ctx.release.store(0)
      var threads: seq[Thread[ptr ReadCtx]] = newSeq[Thread[ptr ReadCtx]](workers)
      for t in 0 ..< workers:
        createThread(threads[t], readWorker, ctx)
      while ctx.completed.load() < z.entries.len:
        sleep(1)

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
      ctx.release.store(1)
      for th in threads.mitems:
        joinThread(th)
      for job in jobs:
        deallocShared(job)
      # Destroy GC copies held by workSeq entries before freeing shared buffers.
      for i in 0 ..< workSeq.len:
        if workSeq[i].extraPtr != nil:
          deallocShared(workSeq[i].extraPtr)
        if workSeq[i].namePtr != nil:
          deallocShared(workSeq[i].namePtr)
      deallocShared(ctx.jobs)
      deallocShared(ctx.work)
      deallocShared(ctx)
      if firstErr >= 0:
        raise packitFormat("parallel read failed for entry " &
          z.entries[firstErr].info.name & ": " & firstMsg)
      return
  for i in 0 ..< z.entries.len:
    result[i] = z.readEntryData(i)
