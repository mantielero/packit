## ZIP entry payload reading (decompression, streaming, raw-copy).

import std/streams
import std/strutils
import std/sequtils
import ../types
import ../errors
import ../io
import ../cp437
import ../fsutil
import ../codecs/codec_base
import ../codecs/registry
import ./zip_format
import ./zip_ranges
import ./zip_writer
export zip_format, zip_ranges

proc readEntryData*(z: ZipArchive; index: int): seq[byte] =
  ## Read and decompress an entry by index.
  if index < 0 or index >= z.entries.len:
    raise packitFormat("ZIP entry index out of range: " & $index)
  let rec = z.entries[index]
  if rec.info.kind == ekDirectory:
    return @[]

  let (off, compSize, checkByte) = readLocalPayloadRangeEx(z, rec)
  let plainPayload =
    if compSize <= 0:
      decryptEntryPayload(z, rec, [], checkByte)
    else:
      let (owned, borrowedPtr, borrowedLen) = z.archivePayloadView(off, compSize)
      if borrowedPtr != nil:
        decryptEntryPayload(z, rec, cast[ptr UncheckedArray[byte]](borrowedPtr).toOpenArray(0, borrowedLen - 1), checkByte)
      else:
        decryptEntryPayload(z, rec, owned, checkByte)
  let outData = decompressEntryPayload(z, rec, plainPayload)

  if z.opts.verifyCrc and rec.methodId != ZipMethodAes:
    let actual = crc32(outData)
    if actual != rec.info.crc32:
      raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)

  # Enforce total decompressed limit if configured (caller can track externally too).
  if z.opts.maxTotalDecompressed > 0'u64 and uint64(outData.len) > z.opts.maxTotalDecompressed:
    # This checks per-call; extractAll will check cumulative.
    raise packitLimit("Decompressed size exceeds total limit for entry: " & rec.info.name)

  outData

proc readEntryData*(z: ZipArchive; name: string): seq[byte] =
  ## Read and decompress an entry by name.
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  readEntryData(z, idx)

proc readEntryTo*(z: ZipArchive; index: int; dest: Stream): uint64 =
  ## Stream an entry's uncompressed payload into `dest`.
  ##
  ## Stored entries are copied in fixed-size chunks (constant memory).
  ## Compressed entries currently fall back to in-memory decompression.
  ## Returns the number of uncompressed bytes written.
  ##
  ## When `verifyCrc` is enabled, `dest` has already received the payload
  ## before a checksum error is raised.
  if dest.isNil:
    raise packitIO("Destination stream is nil")
  if index < 0 or index >= z.entries.len:
    raise packitFormat("ZIP entry index out of range: " & $index)
  let rec = z.entries[index]
  if rec.info.kind == ekDirectory:
    return 0'u64

  let (off, compSize, checkByte) = readLocalPayloadRangeEx(z, rec)
  let isEncrypted = not z.opts.ignoreEncryptionFlag and
    (rec.flags and FlagEncrypted) != 0'u16

  if isEncrypted:
    # Decrypt the whole compressed payload first (bounded by the
    # entry's compressed size), then decompress from memory. The
    # stored fast-path below only applies to plaintext entries.
    let (ownedCipher, borrowedPtr, borrowedLen) =
      if compSize <= 0: (@[], nil, 0) else: z.archivePayloadView(off, compSize)
    let plain =
      if borrowedPtr != nil:
        decryptEntryPayload(z, rec,
          cast[ptr UncheckedArray[byte]](borrowedPtr).toOpenArray(0, borrowedLen - 1), checkByte)
      else:
        decryptEntryPayload(z, rec, ownedCipher, checkByte)
    let codec = makeCodec(effectiveCodec(rec))
    let opts = codecOptionsForEntry(z, rec)
    var crcState = crc32Init()
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len == 0:
        return
      crcState = crc32Feed(crcState, chunk)
      dest.writeData(unsafeAddr chunk[0], chunk.len)
    let total = codec.decompressToSink(plain, sink, opts)
    if z.opts.maxEntryDecompressed > 0'u64 and total > z.opts.maxEntryDecompressed:
      raise packitLimit("Decompressed size exceeds per-entry limit for entry: " & rec.info.name)
    if z.opts.verifyCrc and rec.methodId != ZipMethodAes and crc32Finish(crcState) != rec.info.crc32:
      raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)
    if rec.info.size != 0'u64 and total != rec.info.size:
      raise packitFormat("Uncompressed size mismatch for entry: " & rec.info.name &
        " (expected " & $rec.info.size & ", got " & $total & ")")
    return total

  if rec.info.codec != ccStore:
    # Streaming decompression: compressed input stays in memory, but the
    # uncompressed output is emitted in chunks (bounded output memory).
    let codec = makeCodec(rec.info.codec)
    let opts = codecOptionsForEntry(z, rec)
    var crcState = crc32Init()
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len == 0:
        return
      crcState = crc32Feed(crcState, chunk)
      dest.writeData(unsafeAddr chunk[0], chunk.len)
    var total: uint64 = 0
    if compSize <= 0:
      total = codec.decompressToSink([], sink, opts)
    else:
      let (ownedPayload, borrowedPtr, borrowedLen) = z.archivePayloadView(off, compSize)
      if borrowedPtr != nil:
        total = codec.decompressToSink(
          cast[ptr UncheckedArray[byte]](borrowedPtr).toOpenArray(0, borrowedLen - 1), sink, opts)
      else:
        total = codec.decompressToSink(ownedPayload, sink, opts)
    if z.opts.maxEntryDecompressed > 0'u64 and total > z.opts.maxEntryDecompressed:
      raise packitLimit("Decompressed size exceeds per-entry limit for entry: " & rec.info.name)
    if z.opts.verifyCrc and rec.methodId != ZipMethodAes and crc32Finish(crcState) != rec.info.crc32:
      raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)
    if rec.info.size != 0'u64 and total != rec.info.size:
      raise packitFormat("Uncompressed size mismatch for entry: " & rec.info.name &
        " (expected " & $rec.info.size & ", got " & $total & ")")
    return total

  var total: uint64 = 0
  var crcState = crc32Init()
  var remaining = compSize
  var pos = off

  case z.sourceKind
  of zskBytes:
    let start = int(off)
    var done = 0
    while done < compSize:
      let want = min(compSize - done, 64 * 1024)
      crcState = crc32Feed(crcState, z.data.toOpenArray(start + done, start + done + want - 1))
      dest.writeData(unsafeAddr z.data[start + done], want)
      inc done, want
    total = uint64(compSize)
  of zskFile:
    if z.sourceMapped:
      # Zero-copy: stream straight from the mapping in chunks.
      let base = cast[ptr UncheckedArray[byte]](z.sourceMap.mem)
      var done = 0
      while done < compSize:
        let want = min(compSize - done, 64 * 1024)
        crcState = crc32Feed(crcState,
          base.toOpenArray(int(off) + done, int(off) + done + want - 1))
        dest.writeData(unsafeAddr base[int(off) + done], want)
        inc total, uint64(want)
        inc done, want
    else:
      var buf {.noinit.}: array[64 * 1024, byte]
      while remaining > 0:
        let want = min(remaining, buf.len)
        let chunk = z.readArchiveRange(pos, want)
        crcState = crc32Feed(crcState, chunk)
        if chunk.len > 0:
          dest.writeData(addr chunk[0], chunk.len)
        inc total, uint64(chunk.len)
        inc pos, int64(chunk.len)
        dec remaining, chunk.len

  if z.opts.maxEntryDecompressed > 0'u64 and total > z.opts.maxEntryDecompressed:
    raise packitLimit("Decompressed size exceeds per-entry limit for entry: " & rec.info.name)
  if z.opts.verifyCrc and rec.methodId != ZipMethodAes and crc32Finish(crcState) != rec.info.crc32:
    raise packitChecksum("CRC32 mismatch for entry: " & rec.info.name)
  if rec.info.size != 0'u64 and total != rec.info.size:
    raise packitFormat("Uncompressed size mismatch for entry: " & rec.info.name &
      " (expected " & $rec.info.size & ", got " & $total & ")")

  total

proc readEntryTo*(z: ZipArchive; name: string; dest: Stream): uint64 =
  ## Stream an entry's uncompressed payload into `dest` by name.
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  readEntryTo(z, idx, dest)

proc readEntryRaw*(z: ZipArchive; index: int): seq[byte] =
  ## Read an entry's compressed payload bytes without decompressing.
  ##
  ## Useful for raw-copying entries into another archive.
  if index < 0 or index >= z.entries.len:
    raise packitFormat("ZIP entry index out of range: " & $index)
  let rec = z.entries[index]
  if rec.info.kind == ekDirectory:
    return @[]
  let (off, compSize) = readLocalPayloadRange(z, rec)
  if compSize <= 0:
    return @[]
  z.readArchiveRange(off, compSize)

proc readEntryRaw*(z: ZipArchive; name: string): seq[byte] =
  ## Read an entry's compressed payload bytes without decompressing.
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  readEntryRaw(z, idx)

proc readEntryRawTo*(z: ZipArchive; index: int; dest: Stream): uint64 =
  ## Stream an entry's compressed payload bytes to `dest` without decompressing.
  ##
  ## Returns the number of compressed bytes written.
  if dest.isNil:
    raise packitIO("Destination stream is nil")
  if index < 0 or index >= z.entries.len:
    raise packitFormat("ZIP entry index out of range: " & $index)
  let rec = z.entries[index]
  if rec.info.kind == ekDirectory:
    return 0'u64
  let (off, compSize) = readLocalPayloadRange(z, rec)
  if compSize <= 0:
    return 0'u64
  var remaining = compSize
  var pos = off
  var buf {.noinit.}: array[64 * 1024, byte]
  while remaining > 0:
    let want = min(remaining, buf.len)
    let chunk = z.readArchiveRange(pos, want)
    if chunk.len <= 0:
      raise packitIO("Unexpected end of archive while reading raw entry")
    dest.writeData(unsafeAddr chunk[0], chunk.len)
    inc result, uint64(chunk.len)
    inc pos, int64(chunk.len)
    dec remaining, chunk.len

proc readEntryRawTo*(z: ZipArchive; name: string; dest: Stream): uint64 =
  ## Stream an entry's compressed payload bytes to `dest` without decompressing.
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  readEntryRawTo(z, idx, dest)

proc copyEntriesTo*(z: ZipArchive; w: ZipWriter; names: openArray[string] = []) =
  ## Append entries from `z` into `w` using raw-copy (no recompression).
  ##
  ## If `names` is empty, copies all entries. This is an in-memory/raw-copy
  ## helper (not a streaming splice) and requires the target writer to be open.
  if w.isNil:
    raise packitIO("ZIP writer is nil")
  if w.closed:
    raise packitIO("ZIP writer is already closed")
  var includeAll = names.len == 0
  for i, rec in z.entries:
    if not includeAll:
      var wanted = false
      for n in names:
        let needle = try: normalizeZipName(n) except PackitFormatError: n
        if rec.info.name == needle or rec.info.name == n:
          wanted = true
          break
      if not wanted:
        continue
    if rec.info.kind == ekDirectory:
      w.addDir(rec.info.name, modified = rec.info.modified, comment = rec.info.comment,
               unixMode = rec.info.unixMode)
    elif unixModeIsSymlink(rec.info.unixMode):
      let target = toString(z.readEntryData(i))
      w.addSymlink(rec.info.name, target, modified = rec.info.modified, mode = rec.info.unixMode)
    else:
      # Stream the compressed payload directly to the destination writer.
      let (off, compSize) = readLocalPayloadRange(z, rec)
      let normalized = rec.info.name
      if w.hasEntryName(normalized):
        raise packitFormat("Duplicate ZIP entry name: " & normalized)
      let uncompSize = rec.info.size
      let compSizeU = uint64(compSize)
      let crc32v = rec.info.crc32
      let (dosTime, dosDate) =
        if rec.info.modified.hasValue: toDosDateTime(rec.info.modified.value) else: defaultDosDateTime()
      let flags = rec.flags or FlagUtf8
      let localOffset = uint64(w.stream.getPosition())
      let versionNeeded = if needsZip64(uncompSize, compSizeU, localOffset): ZipVersionZip64 else: rec.versionNeeded
      var localExtra: seq[byte] = @[]
      var centralExtra: seq[byte] = @[]
      if needsZip64(uncompSize, compSizeU, localOffset):
        localExtra = buildZip64Extra(uncompSize, compSizeU, localOffset, includeOffset = false)
        centralExtra = buildZip64Extra(uncompSize, compSizeU, localOffset, includeOffset = true)
      else:
        # Preserve the original central extra (UT, AES 0x9901, ...)
        # byte-for-byte so encrypted entries stay valid after copy.
        centralExtra = rec.extra
      writeLocalHeader(w.stream, normalized, flags, rec.methodId, dosTime, dosDate,
                       crc32v, compSizeU, uncompSize, versionNeeded, localExtra)
      var remaining = compSize
      var pos = off
      var buf {.noinit.}: array[64 * 1024, byte]
      while remaining > 0:
        let want = min(remaining, buf.len)
        let chunk = z.readArchiveRange(pos, want)
        if chunk.len <= 0:
          raise packitIO("Unexpected end of archive while raw-copying ZIP entry")
        w.stream.writeData(unsafeAddr chunk[0], chunk.len)
        inc pos, int64(chunk.len)
        dec remaining, chunk.len
      w.entries.add(ZipEntryRecord(
        info: EntryInfo(
          name: normalized,
          kind: ekFile,
          size: uncompSize,
          compressedSize: compSizeU,
          crc32: crc32v,
          modified: rec.info.modified,
          codec: codecKindFromMethod(rec.methodId),
          comment: rec.info.comment,
          unixMode: rec.info.unixMode
        ),
        methodId: rec.methodId,
        flags: flags,
        versionNeeded: versionNeeded,
        localHeaderOffset: localOffset,
        externalAttrs: rec.externalAttrs,
        extra: centralExtra
      ))

proc newZipRewriteWriter*(src: ZipArchive; destPath: string;
                          opts: ZipWriteOptions = defaultZipWriteOptions()): ZipWriter =
  ## Create a writer for `destPath` preloaded with raw-copied entries from `src`.
  ##
  ## This enables safe "append by rewrite": copy existing entries without
  ## recompression, then add new entries, then close. It does not modify
  ## `src` in place.
  result = newZipFileWriter(destPath, opts)
  try:
    src.copyEntriesTo(result)
  except CatchableError:
    let err = getCurrentException()
    if not result.isNil and not result.closed:
      try:
        result.stream.flush()
        if result.ownsStream:
          result.stream.close()
        result.closed = true
      except CatchableError:
        discard
    raise err

proc openZipRewriteWriter*(srcPath, destPath: string;
                           readOpts: ZipReadOptions = defaultZipReadOptions();
                           writeOpts: ZipWriteOptions = defaultZipWriteOptions()): ZipWriter =
  ## Open `srcPath` and create a rewrite writer for `destPath`.
  ##
  ## Existing entries are raw-copied into the writer (no recompression). The
  ## caller can then add entries and `close()` the writer. The source archive is
  ## closed before returning. This is a portable append-by-rewrite path.
  var src = openZipFile(srcPath, readOpts)
  try:
    result = newZipRewriteWriter(src, destPath, writeOpts)
  finally:
    close(src)
