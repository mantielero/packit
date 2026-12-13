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
                      compSize, uncompSize: uint64; versionNeeded: uint16; extra: seq[byte] = @[]) =
  var h = initByteWriter(30 + name.len + extra.len)
  h.writeU32LE(SigLocalHeader)
  h.writeU16LE(versionNeeded)
  h.writeU16LE(flags)
  h.writeU16LE(methodId)
  h.writeU16LE(dosTime)
  h.writeU16LE(dosDate)
  h.writeU32LE(crc32v)
  let comp32 = if compSize > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(compSize)
  let uncomp32 = if uncompSize > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(uncompSize)
  h.writeU32LE(comp32)
  h.writeU32LE(uncomp32)
  h.writeU16LE(uint16(name.len))
  h.writeU16LE(uint16(extra.len))
  h.writeStr(name)
  if extra.len > 0:
    h.writeBytes(extra)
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
  var versionNeeded = if compression == ccDeflate: ZipVersionDefault else: ZipVersionStore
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
  let flags = FlagUtf8
  let localOffset = uint64(w.stream.getPosition())

  var localExtra: seq[byte] = @[]
  var centralExtra: seq[byte] = @[]
  let needs64 = needsZip64(uncompSize, compSize, localOffset)
  if needs64:
    versionNeeded = ZipVersionZip64
    localExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(uncompSize, compSize, localOffset, includeOffset = true)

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
      comment: comment
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: 0'u32,
    extra: centralExtra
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
      comment: comment
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: 0'u32,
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

proc addEntryFromStream*(w: ZipWriter; name: string; src: Stream; size: uint64;
                         modified: OptionTime = noneTime();
                         comment: string = ""; compression: CodecKind = ccStore;
                         level: CompressionLevel = w.opts.level) =
  ## Add an entry from a stream.
  ## Streaming (no full in-memory payload) is currently supported for Store only.
  ## For Deflate, the input is buffered.
  ensureOpen(w)
  if src.isNil:
    raise packitIO("Source stream is nil")
  if compression != ccStore:
    # Fallback: buffer then compress (deflate codec is not streaming yet).
    var data = readAllBytes(src)
    if uint64(data.len) != size:
      # trust actual bytes read
      discard
    w.addEntry(name, data, compression = compression, level = level, modified = modified, comment = comment)
    return

  let normalized = normalizeZipName(name)
  if isDirName(normalized):
    raise packitFormat("Stream entry cannot be a directory name: " & name)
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
  let needs64 = needsZip64(size, size, localOffset)
  if needs64:
    versionNeeded = ZipVersionZip64
    localExtra = buildZip64Extra(size, size, localOffset, includeOffset = false)
    centralExtra = buildZip64Extra(size, size, localOffset, includeOffset = true)

  # Write header with placeholder CRC/sizes (known size).
  writeLocalHeader(w.stream, normalized, flags, methodId, dosTime, dosDate, 0'u32, size, size, versionNeeded, localExtra)

  # Stream copy payload and compute CRC32.
  var crcState = crc32Init()
  var remaining = size
  var buf {.noinit.}: array[64 * 1024, byte]
  while remaining > 0'u64:
    let want = int(min(remaining, uint64(buf.len)))
    let got = src.readData(addr buf[0], want)
    if got <= 0:
      raise packitIO("Unexpected end of source stream while adding ZIP entry: " & normalized)
    crcState = crc32Feed(crcState, buf.toOpenArray(0, got - 1))
    w.stream.writeData(addr buf[0], got)
    remaining -= uint64(got)
  let crc = crc32Finish(crcState)

  # Patch local header CRC and sizes (sizes already known; CRC was unknown).
  let payloadEnd = w.stream.getPosition()
  # Local header layout: sig(4)+ver(2)+flags(2)+method(2)+time(2)+date(2)+crc(4)+comp(4)+uncomp(4)+namelen(2)+xlen(2)+name+extra
  let crcPos = int(localOffset) + 14
  w.stream.setPosition(crcPos)
  var patch = initByteWriter(12)
  patch.writeU32LE(crc)
  let comp32 = if size > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(size)
  let uncomp32 = comp32
  patch.writeU32LE(comp32)
  patch.writeU32LE(uncomp32)
  w.stream.writeAllBytes(patch.data)
  w.stream.setPosition(payloadEnd)

  w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: normalized,
      kind: ekFile,
      size: size,
      compressedSize: size,
      crc32: crc,
      modified: if modified.hasValue: modified else: noneTime(),
      codec: ccStore,
      comment: comment
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: 0'u32,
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
    let comp32 = if rec.info.compressedSize > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.info.compressedSize)
    let uncomp32 = if rec.info.size > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.info.size)
    let off32 = if rec.localHeaderOffset > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(rec.localHeaderOffset)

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
  var needZip64 = totalEntries > uint64(Zip64Sentinel16) or
                  cdOffset > uint64(Zip64Sentinel32) or
                  cdSize > uint64(Zip64Sentinel32)
  if not needZip64:
    for it in w.entries:
      if it.localHeaderOffset > uint64(Zip64Sentinel32) or it.info.size > uint64(Zip64Sentinel32) or it.info.compressedSize > uint64(Zip64Sentinel32):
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
  let entries16 = if totalEntries > uint64(Zip64Sentinel16): Zip64Sentinel16 else: uint16(totalEntries)
  eocd.writeU16LE(entries16)
  eocd.writeU16LE(entries16)
  eocd.writeU32LE(if cdSize > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(cdSize))
  eocd.writeU32LE(if cdOffset > uint64(Zip64Sentinel32): Zip64Sentinel32 else: uint32(cdOffset))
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
