## ZIP writer implementation.

import std/os
import std/streams
import std/strutils
import ../types
import ../errors
import ../io
import ../codecs/codec_base
import ./zip_format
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

proc ensureOpen(w: ZipWriter) =
  if w.isNil:
    raise packitIO("ZIP writer is nil")
  if w.closed:
    raise packitIO("ZIP writer is already closed")

proc writeLocalHeader(s: Stream; name: string; flags, methodId: uint16;
                      dosTime, dosDate: uint16; crc32v: uint32;
                      compSize, uncompSize: uint64; versionNeeded: uint16) =
  var h = initByteWriter(30 + name.len)
  h.writeU32LE(SigLocalHeader)
  h.writeU16LE(versionNeeded)
  h.writeU16LE(flags)
  h.writeU16LE(methodId)
  h.writeU16LE(dosTime)
  h.writeU16LE(dosDate)
  h.writeU32LE(crc32v)
  h.writeU32LE(uint32(compSize))    # ZIP64 not used in Phase 1
  h.writeU32LE(uint32(uncompSize))
  h.writeU16LE(uint16(name.len))
  h.writeU16LE(0'u16) # extra len
  h.writeStr(name)
  s.writeAllBytes(h.data)

proc hasEntryName(w: ZipWriter; name: string): bool =
  for e in w.entries:
    if e.info.name == name:
      return true
  false

proc addEntry*(w: ZipWriter; name: string; data: openArray[byte];
               compression: CodecKind = w.opts.compression;
               level: CompressionLevel = w.opts.level;
               modified: OptionTime = noneTime();
               comment: string = "") =
  ## Add an entry to the ZIP archive.
  ensureOpen(w)
  let normalized = normalizeZipName(name)
  let isDir = isDirName(normalized)
  let entryName = if isDir: normalized else: normalized
  if w.hasEntryName(entryName):
    raise packitFormat("Duplicate ZIP entry name: " & entryName)

  let methodId = methodFromCodec(compression)
  let versionNeeded = if compression == ccDeflate: ZipVersionDefault else: ZipVersionStore
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()

  let uncompSize = uint64(data.len)
  let crc = crc32(data)

  let codec = makeCodec(compression)
  var cOpts = defaultCodecOptions()
  cOpts.level = level
  let compressed =
    if isDir:
      @[]
    else:
      codec.compress(data, cOpts)

  let compSize = uint64(compressed.len)
  if compSize > uint64(high(uint32)) or uncompSize > uint64(high(uint32)):
    raise packitUnsupported("ZIP64 is not supported in Phase 1 (entry too large): " & entryName)

  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())

  writeLocalHeader(w.stream, entryName, flags, methodId, dosTime, dosDate, crc, compSize, uncompSize, versionNeeded)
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
      comment: comment
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: 0'u32,
    extra: @[]
  ))

proc addDir*(w: ZipWriter; name: string; modified: OptionTime = noneTime(); comment: string = "") =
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
  let versionNeeded = ZipVersionStore
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()
  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())

  writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate, 0'u32, 0'u64, 0'u64, versionNeeded)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: ekDirectory,
      size: 0'u64,
      compressedSize: 0'u64,
      crc32: 0'u32,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: ccStore,
      comment: comment
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: 0'u32,
    extra: @[]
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

proc close*(w: ZipWriter) =
  ## Finalize the ZIP archive (write central directory and EOCD).
  ensureOpen(w)
  let cdOffset = uint64(w.stream.getPosition())
  var cd = initByteWriter()

  for rec in w.entries:
    let name = rec.info.name
    let comment = rec.info.comment
    cd.writeU32LE(SigCentralHeader)
    cd.writeU16LE(ZipVersionDefault) # version made by
    cd.writeU16LE(rec.versionNeeded)
    cd.writeU16LE(rec.flags)
    cd.writeU16LE(rec.methodId)
    let (dosTime, dosDate) =
      if rec.info.modified.hasValue: toDosDateTime(rec.info.modified.value)
      else: defaultDosDateTime()
    cd.writeU16LE(dosTime)
    cd.writeU16LE(dosDate)
    cd.writeU32LE(rec.info.crc32)
    if rec.info.compressedSize > uint64(high(uint32)) or rec.info.size > uint64(high(uint32)):
      raise packitUnsupported("ZIP64 is not supported in Phase 1")
    cd.writeU32LE(uint32(rec.info.compressedSize))
    cd.writeU32LE(uint32(rec.info.size))
    cd.writeU16LE(uint16(name.len))
    cd.writeU16LE(uint16(rec.extra.len))
    cd.writeU16LE(uint16(comment.len))
    cd.writeU16LE(0'u16) # disk number start
    cd.writeU16LE(0'u16) # internal attrs
    cd.writeU32LE(rec.externalAttrs)
    cd.writeU32LE(uint32(rec.localHeaderOffset))
    cd.writeStr(name)
    if rec.extra.len > 0:
      cd.writeBytes(rec.extra)
    if comment.len > 0:
      cd.writeStr(comment)

  if cd.data.len > 0:
    w.stream.writeAllBytes(cd.data)
  let cdSize = uint64(cd.data.len)

  if w.entries.len > int(high(uint16)):
    raise packitUnsupported("ZIP64 is not supported in Phase 1 (too many entries)")
  if cdOffset > uint64(high(uint32)) or cdSize > uint64(high(uint32)):
    raise packitUnsupported("ZIP64 is not supported in Phase 1 (archive too large)")

  var eocd = initByteWriter(22 + w.opts.comment.len)
  eocd.writeU32LE(SigEndOfCentralDir)
  eocd.writeU16LE(0'u16) # disk no
  eocd.writeU16LE(0'u16) # disk start
  eocd.writeU16LE(uint16(w.entries.len))
  eocd.writeU16LE(uint16(w.entries.len))
  eocd.writeU32LE(uint32(cdSize))
  eocd.writeU32LE(uint32(cdOffset))
  let comment = w.opts.comment
  if comment.len > 0xffff:
    raise packitFormat("ZIP comment too long")
  eocd.writeU16LE(uint16(comment.len))
  if comment.len > 0:
    eocd.writeStr(comment)
  w.stream.writeAllBytes(eocd.data)

  w.stream.flush()
  if w.ownsStream:
    w.stream.close()
  w.closed = true
