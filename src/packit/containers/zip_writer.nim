## ZIP writer implementation.

import std/os
import std/streams
import std/strutils
import std/sysrand
import ../types
import ../errors
import ../io
import ../fsutil
import ../codecs/codec_base
import ./zip_format
import ./zip_crypto
when defined(packitAes):
  import ./zip_aes
export zip_format

proc newZipWriter*(stream: Stream; opts: ZipWriteOptions = defaultZipWriteOptions();
                   ownsStream: bool = false; path: string = ""): ZipWriter =
  ## Create a ZIP writer targeting an open stream.
  if stream.isNil:
    raise packitIO("ZIP writer stream is nil")
  ZipWriter(stream: stream, ownsStream: ownsStream, path: path, opts: opts, entries: @[], closed: false)

proc newZipFileWriter*(path: string; opts: ZipWriteOptions = defaultZipWriteOptions()): ZipWriter =
  ## Create a ZIP writer that writes to `path`.
  let s = newFileStream(path, fmWrite)
  if s.isNil:
    raise packitIO("Cannot open ZIP file for writing: " & path)
  newZipWriter(s, opts, ownsStream = true, path = path)

proc ensureOpen*(w: ZipWriter) =
  if w.isNil:
    raise packitIO("ZIP writer is nil")
  if w.closed:
    raise packitIO("ZIP writer is already closed")
  if w.inEntry:
    raise packitIO("Cannot start another entry while a streaming entry is open")

proc writeLocalHeader*(s: Stream; name: string; flags, methodId: uint16;
                      dosTime, dosDate: uint16; crc32v: uint32;
                      compSize, uncompSize: uint64; versionNeeded: uint16; extra: seq[byte] = @[]) =
  var h = initByteWriter(30 + name.len + extra.len)
  h.writeU32LE(SigLocalHeader)
  h.writeU16LE(versionNeeded)
  h.writeU16LE(flags)
  h.writeU16LE(methodId)
  h.writeU16LE(dosTime)
  h.writeU16LE(dosDate)
  h.writeU32LE(crc32v)
  let comp32 = if compSize >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(compSize)
  let uncomp32 = if uncompSize >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(uncompSize)
  h.writeU32LE(comp32)
  h.writeU32LE(uncomp32)
  h.writeU16LE(uint16(name.len))
  h.writeU16LE(uint16(extra.len))
  h.writeStr(name)
  if extra.len > 0:
    h.writeBytes(extra)
  s.writeAllBytes(h.data)

proc hasEntryName*(w: ZipWriter; name: string): bool =
  for e in w.entries:
    if e.info.name == name:
      return true
  false

proc addEntry*(w: ZipWriter; name: string; data: openArray[byte];
               compression: CodecKind = w.opts.compression;
               level: CompressionLevel = w.opts.level;
               modified: OptionTime = noneTime();
               comment: string = "";
               unixMode: uint32 = 0'u32) =
  ## Add an entry to the ZIP archive.
  ensureOpen(w)
  let normalized = normalizeZipName(name)
  let isDir = isDirName(normalized)
  let entryName = if isDir: normalized else: normalized
  if w.hasEntryName(entryName):
    raise packitFormat("Duplicate ZIP entry name: " & entryName)

  var methodId = methodFromCodec(compression)
  var versionNeeded = if compression == ccDeflate: ZipVersionDefault else: ZipVersionStore
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()

  let uncompSize = uint64(data.len)
  let crc = crc32(data)

  let codec = makeCodec(compression)
  var cOpts = defaultCodecOptions()
  cOpts.level = level
  var compressed =
    if isDir:
      @[]
    else:
      codec.compress(data, cOpts)

  var flags = FlagUtf8
  if not isDir and w.opts.encryption == encZipCrypto:
    if w.opts.password.len == 0:
      raise packitUnsupported("ZipCrypto encryption requires a non-empty password")
    var header = urandom(ZipCryptoHeaderSize)
    if header.len != ZipCryptoHeaderSize:
      raise packitIO("Failed to generate ZipCrypto header randomness")
    header[ZipCryptoHeaderSize - 1] = byte((crc shr 24) and 0xff'u32)
    compressed = encryptZipCrypto(w.opts.password.toOpenArrayByte(0, w.opts.password.len - 1),
                                   header, compressed)
    flags = flags or FlagEncrypted
  var aesExtra: seq[byte] = @[]
  if not isDir and w.opts.encryption == encAes:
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
  let needs64 = needsZip64(uncompSize, compSize, localOffset)
  if needs64:
    versionNeeded = ZipVersionZip64
    localExtra.add(buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false))
    centralExtra.add(buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true))
  if modified.hasValue:
    centralExtra.add(buildExtendedTimestamp(modified.value))
    centralExtra.add(buildNtfsTimestamp(modified.value))
  if w.opts.unixUid != 0'u32 or w.opts.unixGid != 0'u32:
    centralExtra.add(buildUxIds(w.opts.unixUid, w.opts.unixGid))

  writeLocalHeader(w.stream, entryName, flags, methodId, dosTime, dosDate, crc, compSize, uncompSize, versionNeeded, localExtra)
  if compressed.len > 0:
    w.stream.writeAllBytes(compressed)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: entryName,
      kind: if isDir: ekDirectory else: ekFile,
      size: uncompSize,
      compressedSize: compSize,
      crc32: crc,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: compression,
      comment: comment,
      unixMode: unixMode
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: (unixMode and 0xffff'u32) shl 16,
    extra: centralExtra
  ))

proc addSymlink*(w: ZipWriter; name, target: string;
                 modified: OptionTime = noneTime();
                 mode: uint32 = 0o120777'u32) =
  ## Add a symlink entry whose payload is `target`, storing Unix mode bits.
  if target.len == 0:
    raise packitFormat("Symlink target cannot be empty")
  w.addEntry(name, target.toOpenArrayByte(0, target.len - 1),
             compression = ccStore, modified = modified,
             unixMode = mode or 0o120000'u32)

proc addDir*(w: ZipWriter; name: string; modified: OptionTime = noneTime(); comment: string = "";
             unixMode: uint32 = 0'u32) =
  ## Add a directory entry to the ZIP archive.
  ensureOpen(w)
  var n = name.replace('\\', '/')
  if not n.endsWith("/"):
    n.add('/')
  # normalizeZipName rejects trailing-only weirdness; normalize base then re-add slash.
  let base = n.strip(leading = false, chars = {'/'})
  if base.len == 0:
    raise packitFormat("Directory name cannot be empty")
  let normalized = normalizeZipName(base) & "/"
  if w.hasEntryName(normalized):
    raise packitFormat("Duplicate ZIP entry name: " & normalized)

  let methodId = ZipMethodStore
  var versionNeeded = ZipVersionStore
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()
  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())
  var localExtra: seq[byte] = @[]
  var centralExtra: seq[byte] = @[]
  if needsZip64(0'u64, 0'u64, localOffset):
    versionNeeded = ZipVersionZip64
    localExtra = buildZip64Extra(0'u64, 0'u64, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(0'u64, 0'u64, localOffset, includeOffset = true)

  writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate, 0'u32, 0'u64, 0'u64, versionNeeded, localExtra)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: ekDirectory,
      size: 0'u64,
      compressedSize: 0'u64,
      crc32: 0'u32,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: ccStore,
      comment: comment,
      unixMode: unixMode
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: (unixMode and 0xffff'u32) shl 16,
    extra: centralExtra
  ))

proc addFile*(w: ZipWriter; srcPath: string; archiveName: string = "";
              compression: CodecKind = w.opts.compression;
              level: CompressionLevel = w.opts.level) =
  ## Add a file from disk to the archive.
  ensureOpen(w)
  let s = newFileStream(srcPath, fmRead)
  if s.isNil:
    raise packitIO("Cannot open source file: " & srcPath)
  try:
    let data = readAllBytes(s)
    let name =
      if archiveName.len > 0: archiveName
      else: srcPath.extractFilename()
    var mtime = noneTime()
    try:
      mtime = someTime(getLastModificationTime(srcPath))
    except CatchableError:
      mtime = noneTime()
    w.addEntry(name, data, compression = compression, level = level, modified = mtime)
  finally:
    s.close()

proc addRawEntry*(w: ZipWriter; name: string; payload: openArray[byte];
                  methodId: uint16; uncompSize: uint64; crc32v: uint32;
                  modified: OptionTime = noneTime();
                  comment: string = "";
                  unixMode: uint32 = 0'u32) =
  ## Add an entry whose payload is already compressed (raw-copy).
  ##
  ## The caller is responsible for supplying a payload/method/CRC/size that are
  ## consistent with each other. This is useful for copying entries from another
  ## ZIP without recompressing.
  ensureOpen(w)
  let normalized = normalizeZipName(name)
  if isDirName(normalized):
    raise packitFormat("Raw entry cannot be a directory name: " & name)
  if w.hasEntryName(normalized):
    raise packitFormat("Duplicate ZIP entry name: " & normalized)

  let compSize = uint64(payload.len)
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()
  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())
  let versionNeeded = if needsZip64(uncompSize, compSize, localOffset): ZipVersionZip64
                      elif methodId == ZipMethodDeflate: ZipVersionDefault
                      else: ZipVersionStore

  var localExtra: seq[byte] = @[]
  var centralExtra: seq[byte] = @[]
  if needsZip64(uncompSize, compSize, localOffset):
    localExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true)

  writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate,
                   crc32v, compSize, uncompSize, versionNeeded, localExtra)
  if payload.len > 0:
    w.stream.writeAllBytes(payload)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: ekFile,
      size: uncompSize,
      compressedSize: compSize,
      crc32: crc32v,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: codecKindFromMethod(methodId),
      comment: comment,
      unixMode: unixMode
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: (unixMode and 0xffff'u32) shl 16,
    extra: centralExtra
  ))

proc addRawEntry*(w: ZipWriter; name: string; payload: Stream; compSize: uint64;
                  methodId: uint16; uncompSize: uint64; crc32v: uint32;
                  modified: OptionTime = noneTime();
                  comment: string = "";
                  unixMode: uint32 = 0'u32) =
  ## Add a raw (already-compressed) entry by streaming `compSize` bytes from `payload`.
  ##
  ## This avoids buffering the compressed payload in memory.
  ensureOpen(w)
  if payload.isNil:
    raise packitIO("Raw payload stream is nil")
  let normalized = normalizeZipName(name)
  if isDirName(normalized):
    raise packitFormat("Raw entry cannot be a directory name: " & name)
  if w.hasEntryName(normalized):
    raise packitFormat("Duplicate ZIP entry name: " & normalized)

  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()
  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())
  let versionNeeded = if needsZip64(uncompSize, compSize, localOffset): ZipVersionZip64
                      elif methodId == ZipMethodDeflate: ZipVersionDefault
                      else: ZipVersionStore

  var localExtra: seq[byte] = @[]
  var centralExtra: seq[byte] = @[]
  if needsZip64(uncompSize, compSize, localOffset):
    localExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true)

  writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate,
                   crc32v, compSize, uncompSize, versionNeeded, localExtra)

  var remaining = compSize
  var buf {.noinit.}: array[64 * 1024, byte]
  while remaining > 0'u64:
    let want = int(min(remaining, uint64(buf.len)))
    let got = payload.readData(addr buf[0], want)
    if got <= 0:
      raise packitIO("Unexpected end of raw payload stream while copying ZIP entry: " & normalized)
    w.stream.writeData(addr buf[0], got)
    remaining -= uint64(got)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: ekFile,
      size: uncompSize,
      compressedSize: compSize,
      crc32: crc32v,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: codecKindFromMethod(methodId),
      comment: comment,
      unixMode: unixMode
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: (unixMode and 0xffff'u32) shl 16,
    extra: centralExtra
  ))

proc addRawEntry*(w: ZipWriter; rec: ZipEntryRecord; payload: openArray[byte];
                  name: string = "") =
  ## Add an existing ZIP record as a raw-copied entry.
  ##
  ## Preserves method, CRC, sizes, timestamps, comment, and Unix mode. If
  ## `name` is non-empty it replaces the entry name.
  ensureOpen(w)
  let targetName = if name.len > 0: normalizeZipName(name) else: rec.info.name
  if w.hasEntryName(targetName):
    raise packitFormat("Duplicate ZIP entry name: " & targetName)
  let isDir = isDirName(targetName) or rec.info.kind == ekDirectory
  let normalized = if isDir and not targetName.endsWith("/"): targetName & "/" else: targetName

  let compSize = uint64(payload.len)
  let uncompSize = rec.info.size
  let crc32v = rec.info.crc32
  let (dosTime, dosDate) =
    if rec.info.modified.hasValue: toDosDateTime(rec.info.modified.value) else: defaultDosDateTime()
  let flags = rec.flags or FlagUtf8
  let localOffset = uint64(w.stream.getPosition())
  let versionNeeded = if needsZip64(uncompSize, compSize, localOffset): ZipVersionZip64 else: rec.versionNeeded

  var localExtra: seq[byte] = @[]
  var centralExtra: seq[byte] = @[]
  if needsZip64(uncompSize, compSize, localOffset):
    localExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true)

  writeLocalHeader(w.stream, normalized, flags, rec.methodId, dosTime, dosDate,
                   crc32v, compSize, uncompSize, versionNeeded, localExtra)
  if payload.len > 0:
    w.stream.writeAllBytes(payload)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: if isDir: ekDirectory else: ekFile,
      size: if isDir: 0'u64 else: uncompSize,
      compressedSize: if isDir: 0'u64 else: compSize,
      crc32: if isDir: 0'u32 else: crc32v,
      modified: rec.info.modified,
      codec: codecKindFromMethod(rec.methodId),
      comment: rec.info.comment,
      unixMode: rec.info.unixMode
    ),
    methodId: if isDir: ZipMethodStore else: rec.methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: rec.externalAttrs,
    extra: centralExtra
  ))

proc close*(w: ZipWriter) =
  ## Finalize the ZIP archive (write central directory and EOCD/ZIP64 EOCD).
  ensureOpen(w)
  let cdOffset = uint64(w.stream.getPosition())
  var cd = initByteWriter()

  for rec in w.entries:
    let name = rec.info.name
    let comment = rec.info.comment
    let comp32 = if rec.info.compressedSize >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.info.compressedSize)
    let uncomp32 = if rec.info.size >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.info.size)
    let off32 = if rec.localHeaderOffset >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.localHeaderOffset)

    cd.writeU32LE(SigCentralHeader)
    cd.writeU16LE(ZipVersionZip64) # version made by
    cd.writeU16LE(max(rec.versionNeeded, ZipVersionDefault))
    cd.writeU16LE(rec.flags)
    cd.writeU16LE(rec.methodId)
    let (dosTime, dosDate) =
      if rec.info.modified.hasValue: toDosDateTime(rec.info.modified.value)
      else: defaultDosDateTime()
    cd.writeU16LE(dosTime)
    cd.writeU16LE(dosDate)
    cd.writeU32LE(rec.info.crc32)
    cd.writeU32LE(comp32)
    cd.writeU32LE(uncomp32)
    cd.writeU16LE(uint16(name.len))
    cd.writeU16LE(uint16(rec.extra.len))
    cd.writeU16LE(uint16(comment.len))
    cd.writeU16LE(0'u16) # disk number start
    cd.writeU16LE(0'u16) # internal attrs
    cd.writeU32LE(rec.externalAttrs)
    cd.writeU32LE(off32)
    cd.writeStr(name)
    if rec.extra.len > 0:
      cd.writeBytes(rec.extra)
    if comment.len > 0:
      cd.writeStr(comment)

  if cd.data.len > 0:
    w.stream.writeAllBytes(cd.data)
  let cdSize = uint64(cd.data.len)
  let totalEntries = uint64(w.entries.len)
  var needZip64 = totalEntries >= uint64(Zip64Sentinel16) or
                  cdOffset >= uint64(Zip64Sentinel32) or
                  cdSize >= uint64(Zip64Sentinel32)
  if not needZip64:
    for it in w.entries:
      if it.localHeaderOffset >= uint64(Zip64Sentinel32) or it.info.size >= uint64(Zip64Sentinel32) or it.info.compressedSize >= uint64(Zip64Sentinel32):
        needZip64 = true
        break

  if needZip64:
    let zip64EocdOffset = uint64(w.stream.getPosition())
    var z = initByteWriter(56)
    z.writeU32LE(SigZip64EndOfCentralDir)
    z.writeU64LE(44'u64) # size of remaining zip64 eocd record
    z.writeU16LE(ZipVersionZip64) # version made by
    z.writeU16LE(ZipVersionZip64) # version needed
    z.writeU32LE(0'u32) # disk number
    z.writeU32LE(0'u32) # disk with start of cd
    z.writeU64LE(totalEntries)
    z.writeU64LE(totalEntries)
    z.writeU64LE(cdSize)
    z.writeU64LE(cdOffset)
    w.stream.writeAllBytes(z.data)

    var loc = initByteWriter(20)
    loc.writeU32LE(SigZip64EndOfCentralDirLocator)
    loc.writeU32LE(0'u32) # disk with zip64 eocd
    loc.writeU64LE(zip64EocdOffset)
    loc.writeU32LE(1'u32) # total disks
    w.stream.writeAllBytes(loc.data)

  var eocd = initByteWriter(22 + w.opts.comment.len)
  eocd.writeU32LE(SigEndOfCentralDir)
  eocd.writeU16LE(0'u16) # disk no
  eocd.writeU16LE(0'u16) # disk start
  let entries16 = if totalEntries >= uint64(Zip64Sentinel16): Zip64Sentinel16 else: uint16(totalEntries)
  eocd.writeU16LE(entries16)
  eocd.writeU16LE(entries16)
  eocd.writeU32LE(if cdSize >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(cdSize))
  eocd.writeU32LE(if cdOffset >= uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(cdOffset))
  let comment = w.opts.comment
  if comment.len > 0xffff:
    raise packitFormat("ZIP comment too long")
  eocd.writeU16LE(uint16(comment.len))
  if comment.len > 0:
    eocd.writeStr(comment)
  w.stream.writeAllBytes(eocd.data)

  w.stream.flush()
  let finalPos = w.stream.getPosition()
  if w.ownsStream:
    w.stream.close()
  w.closed = true
  if w.appendMode and w.path.len > 0:
    # In-place append overwrote the old central directory; drop any
    # stale tail beyond the new EOCD.
    truncateFileTo(w.path, int64(finalPos))
