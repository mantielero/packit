## ZIP reader/extractor implementation.

import std/os
import std/streams
import std/strutils
import std/tables
import ../types
import ../errors
import ../io
import ../cp437
import ../fsutil
import ../codecs/codec_base
import ./zip_format
import ./zip_writer
export zip_format

# -----------------------------
# ZIP reading
# -----------------------------

proc findEndOfCentralDir(data: openArray[byte]): int =
  ## Locate EOCD signature scanning backward (handles ZIP comments).
  let minPos = 0
  let maxComment = 0xffff
  let start = data.len - 22
  if start < 0:
    raise packitFormat("Data too small to be a ZIP archive")
  let lower = max(minPos, data.len - 22 - maxComment)
  var i = start
  while i >= lower:
    if data[i] == byte(SigEndOfCentralDir and 0xff) and
       data[i + 1] == byte((SigEndOfCentralDir shr 8) and 0xff) and
       data[i + 2] == byte((SigEndOfCentralDir shr 16) and 0xff) and
       data[i + 3] == byte((SigEndOfCentralDir shr 24) and 0xff):
      # Basic sanity check for comment length.
      let commentLen = int(data[i + 20]) or (int(data[i + 21]) shl 8)
      if i + 22 + commentLen <= data.len:
        return i
    dec i
  raise packitFormat("ZIP end of central directory not found")

proc buildNameIndex*(entries: seq[ZipEntryRecord]): Table[string, int] =
  result = initTable[string, int]()
  for i, e in entries:
    if not result.hasKey(e.info.name):
      result[e.info.name] = i


proc readCentralDirEntry(cr: var ByteReader): ZipEntryRecord =
  let versionMade = cr.readU16LE()
  let versionNeeded = cr.readU16LE()
  let flags = cr.readU16LE()
  let methodId = cr.readU16LE()
  let mtime = cr.readU16LE()
  let mdate = cr.readU16LE()
  let crc = cr.readU32LE()
  var compSize = uint64(cr.readU32LE())
  var uncompSize = uint64(cr.readU32LE())
  let nameLen = int(cr.readU16LE())
  let extraLen = int(cr.readU16LE())
  let commentLen2 = int(cr.readU16LE())
  let diskStartNum = cr.readU16LE()
  discard cr.readU16LE() # internal attrs
  let externalAttrs = cr.readU32LE()
  var localOffset = uint64(cr.readU32LE())
  discard versionMade
  discard diskStartNum

  var name = cr.readStr(nameLen)
  let extra = cr.readBytes(extraLen)
  var entryComment =
    if commentLen2 > 0: cr.readStr(commentLen2) else: ""
  # General purpose bit 11 marks UTF-8 names/comments. When it is clear the
  # ZIP specification says the strings are CP437.
  if (flags and FlagUtf8) == 0'u16:
    name = decodeCp437(name)
    entryComment = decodeCp437(entryComment)

  # ZIP64 extra overrides
  let needU = uncompSize == uint64(Zip64Sentinel32)
  let needC = compSize == uint64(Zip64Sentinel32)
  let needO = localOffset == uint64(Zip64Sentinel32)
  if needU or needC or needO:
    parseZip64Extra(extra, needU, needC, needO, uncompSize, compSize, localOffset)

  let rawName = name.replace('\\', '/')
  let kind = if rawName.endsWith("/"): ekDirectory else: ekFile
  let codecKind = codecKindFromMethod(methodId)
  let normBase =
    if kind == ekDirectory:
      let trimmed = rawName.strip(leading = false, chars = {'/'})
      if trimmed.len == 0:
        rawName
      else:
        try:
          normalizeZipName(trimmed) & "/"
        except PackitFormatError:
          trimmed & "/"
    else:
      try:
        normalizeZipName(rawName)
      except PackitFormatError:
        # Keep parseable for malformed/crafted fixtures; extraction still
        # performs its own safety checks.
        rawName

  ZipEntryRecord(
    info: EntryInfo(
      name: normBase,
      kind: kind,
      size: uncompSize,
      compressedSize: compSize,
      crc32: crc,
      modified: fromDosDateTime(mtime, mdate),
      codec: codecKind,
      comment: entryComment,
      unixMode: (externalAttrs shr 16) and 0xffff'u32
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: externalAttrs,
    extra: extra
  )
type
  EocdFields = object
    diskNo, diskStart: uint16
    entriesOnDisk, totalEntries, cdSize, cdOffset: uint64
    comment: string

proc parseEocdAt(data: seq[byte]; eocdPos: int): EocdFields =
  var r = initByteReader(data)
  r.pos = eocdPos
  let sig = r.readU32LE()
  if sig != SigEndOfCentralDir:
    raise packitFormat("Invalid EOCD signature")
  result.diskNo = r.readU16LE()
  result.diskStart = r.readU16LE()
  result.entriesOnDisk = uint64(r.readU16LE())
  result.totalEntries = uint64(r.readU16LE())
  result.cdSize = uint64(r.readU32LE())
  result.cdOffset = uint64(r.readU32LE())
  let commentLen = int(r.readU16LE())
  if commentLen > 0:
    if not r.canRead(commentLen):
      raise packitFormat("Truncated ZIP comment")
    result.comment = r.readStr(commentLen)
  else:
    result.comment = ""


proc parseZip64EocdRecord(data: seq[byte]; pos: int = 0): tuple[entriesOnDisk, totalEntries, cdSize, cdOffset: uint64] =
  var zr = initByteReader(data)
  zr.pos = pos
  if zr.readU32LE() != SigZip64EndOfCentralDir:
    raise packitFormat("Invalid ZIP64 EOCD signature")
  discard zr.readU64LE() # size of zip64 eocd record
  discard zr.readU16LE() # version made by
  discard zr.readU16LE() # version needed
  discard zr.readU32LE() # disk number
  discard zr.readU32LE() # disk start
  result.entriesOnDisk = zr.readU64LE()
  result.totalEntries = zr.readU64LE()
  result.cdSize = zr.readU64LE()
  result.cdOffset = zr.readU64LE()
proc parseCentralDirectory(data: seq[byte]; opts: ZipReadOptions): ZipArchive =
  var eocdPos = findEndOfCentralDir(data)
  let eocd = parseEocdAt(data, eocdPos)
  let diskNo = eocd.diskNo
  let diskStart = eocd.diskStart
  var entriesOnDisk = eocd.entriesOnDisk
  var totalEntries = eocd.totalEntries
  var cdSize = eocd.cdSize
  var cdOffset = eocd.cdOffset
  let comment = eocd.comment


  # ZIP64: if sentinel values are present, read ZIP64 EOCD locator/record.
  let needsZip64 = (entriesOnDisk == uint64(Zip64Sentinel16) or
                    totalEntries == uint64(Zip64Sentinel16) or
                    cdSize == uint64(Zip64Sentinel32) or
                    cdOffset == uint64(Zip64Sentinel32))
  if needsZip64:
    var zip64EocdPos = -1
    let locPos = eocdPos - 20
    if locPos >= 0:
      var lr = initByteReader(data)
      lr.pos = locPos
      let locSig = lr.readU32LE()
      if locSig == SigZip64EndOfCentralDirLocator:
        discard lr.readU32LE() # disk with zip64 eocd
        let zip64EocdOffset = lr.readU64LE()
        discard lr.readU32LE() # total disks
        if zip64EocdOffset < uint64(data.len) and zip64EocdOffset <= uint64(high(int)):
          var zr = initByteReader(data)
          zr.pos = int(zip64EocdOffset)
          if zr.readU32LE() == SigZip64EndOfCentralDir:
            zip64EocdPos = int(zip64EocdOffset)
    # Fallback: scan backward from EOCD/locator for ZIP64 EOCD signature.
    if zip64EocdPos < 0:
      var i = max(0, eocdPos - 20 - 1024)
      var j = eocdPos - 4
      while j >= i:
        if data[j] == byte(SigZip64EndOfCentralDir and 0xff) and
           data[j + 1] == byte((SigZip64EndOfCentralDir shr 8) and 0xff) and
           data[j + 2] == byte((SigZip64EndOfCentralDir shr 16) and 0xff) and
           data[j + 3] == byte((SigZip64EndOfCentralDir shr 24) and 0xff):
          zip64EocdPos = j
          break
        dec j
    if zip64EocdPos >= 0:
      let z = parseZip64EocdRecord(data, zip64EocdPos)
      entriesOnDisk = z.entriesOnDisk
      totalEntries = z.totalEntries
      cdSize = z.cdSize
      cdOffset = z.cdOffset
    # If we couldn't find ZIP64 EOCD, keep sentinel-derived values only if they
    # are usable; otherwise parsing below will fail with a clear error.

  if diskNo != 0'u16 or diskStart != 0'u16:
    if totalEntries != entriesOnDisk:
      raise packitUnsupported("Multi-disk ZIP archives are not supported")

  # Tolerate malformed offsets: try fallbacks if the CD signature is not at cdOffset.
  var actualCdOffset = cdOffset
  if actualCdOffset + 4 <= uint64(data.len) and actualCdOffset <= uint64(high(int)):
    let aoff = int(actualCdOffset)
    let s0 = uint32(data[aoff]) or (uint32(data[aoff+1]) shl 8) or
             (uint32(data[aoff+2]) shl 16) or (uint32(data[aoff+3]) shl 24)
    if s0 != SigCentralHeader:
      # Try eocdPos - cdSize
      let alt = int(eocdPos) - toIntSafe(min(cdSize, uint64(high(int))), "central directory size")
      if alt >= 0 and alt + 4 <= data.len:
        let s1 = uint32(data[alt]) or (uint32(data[alt+1]) shl 8) or
                 (uint32(data[alt+2]) shl 16) or (uint32(data[alt+3]) shl 24)
        if s1 == SigCentralHeader:
          actualCdOffset = uint64(alt)
        else:
          # Scan forward for a central directory signature.
          var j = 0
          var found = false
          while j + 4 <= data.len:
            if data[j] == byte(SigCentralHeader and 0xff) and
               data[j+1] == byte((SigCentralHeader shr 8) and 0xff) and
               data[j+2] == byte((SigCentralHeader shr 16) and 0xff) and
               data[j+3] == byte((SigCentralHeader shr 24) and 0xff):
              actualCdOffset = uint64(j)
              found = true
              break
            inc j
          if not found:
            discard
  if actualCdOffset + cdSize > uint64(data.len) and totalEntries > 0:
    # Allow parsing to proceed; bounds checks happen per-entry.
    discard

  var cr = initByteReader(data)
  cr.pos = toIntSafe(actualCdOffset, "central directory offset")
  var entries: seq[ZipEntryRecord] = @[]
  var count: uint64 = 0
  while count < totalEntries:
    if not cr.canRead(46):
      # Truncated central directory: stop if we've read something reasonable? No, be strict.
      raise packitFormat("Truncated central directory header")
    let csig = cr.readU32LE()
    if csig != SigCentralHeader:
      raise packitFormat("Invalid central directory signature")
    entries.add(readCentralDirEntry(cr))
    inc count

  ZipArchive(sourceKind: zskBytes, data: data, sourcePath: "", sourceSize: int64(data.len), entries: entries, nameIndex: buildNameIndex(entries), comment: comment, opts: opts, cdOffset: actualCdOffset, cdSize: cdSize)

proc openZipBytes*(data: seq[byte]; opts: ZipReadOptions = defaultZipReadOptions()): ZipArchive =
  ## Parse a ZIP archive from in-memory bytes.
  if data.len < 22:
    raise packitFormat("Data too small to be a ZIP archive")
  parseCentralDirectory(data, opts)

proc findEndOfCentralDirInBuf(data: openArray[byte]): int =
  if data.len < 22:
    raise packitFormat("ZIP data too small")
  let minPos = max(0, data.len - (22 + 65535))
  var i = data.len - 22
  while i >= minPos:
    if data[i] == 0x50'u8 and data[i + 1] == 0x4b'u8 and
       data[i + 2] == 0x05'u8 and data[i + 3] == 0x06'u8:
      let commentLen = int(uint16(data[i + 20]) or (uint16(data[i + 21]) shl 8))
      if i + 22 + commentLen <= data.len:
        return i
    dec i
  raise packitFormat("End of central directory record not found")

proc openZipFileFast(path: string; opts: ZipReadOptions): ZipArchive =
  ## Read EOCD + central directory only; entry payloads are read on demand.
  let fileSize = getFileSize(path)
  if fileSize < 0'i64:
    # Fallback
    let data = readFileBytes(path)
    return openZipBytes(data, opts)
  if fileSize < 22'i64:
    raise packitFormat("Data too small to be a ZIP archive")

  let s = newFileStream(path, fmRead)
  if s.isNil:
    raise packitIO("Cannot open ZIP file for reading: " & path)
  var own = true
  defer:
    if own and s != nil:
      s.close()

  proc readRangeFromStream(ss: Stream; offset: int64; nbytes: int): seq[byte] =
    if nbytes < 0:
      raise packitFormat("Invalid read range length")
    if nbytes == 0:
      return @[]
    ss.setPosition(int(offset))
    result = newSeq[byte](nbytes)
    var readTotal = 0
    while readTotal < nbytes:
      let m = ss.readData(addr result[readTotal], nbytes - readTotal)
      if m <= 0:
        raise packitIO("Unexpected end of file while reading ZIP range")
      inc readTotal, m

  let tailMax = 22 + 65535 + 1024
  let tailSize = int(min(fileSize, int64(tailMax)))
  let tailBase = fileSize - int64(tailSize)
  let tail = readRangeFromStream(s, tailBase, tailSize)

  # Parse EOCD from tail.
  let eocdPosInTail = findEndOfCentralDirInBuf(tail)
  let eocd = parseEocdAt(tail, eocdPosInTail)
  let diskNo = eocd.diskNo
  let diskStart = eocd.diskStart
  var entriesOnDisk = eocd.entriesOnDisk
  var totalEntries = eocd.totalEntries
  var cdSize = eocd.cdSize
  var cdOffset = eocd.cdOffset
  let comment = eocd.comment

  # ZIP64 locator/record may be in tail (common) or before tail.
  let needsZip64 = (entriesOnDisk == uint64(Zip64Sentinel16) or
                    totalEntries == uint64(Zip64Sentinel16) or
                    cdSize == uint64(Zip64Sentinel32) or
                    cdOffset == uint64(Zip64Sentinel32))
  if needsZip64:
    # Prefer locator in tail.
    let locPosInTail = eocdPosInTail - 20
    var zip64EocdOffset: uint64 = 0'u64
    var haveZip64Off = false
    if locPosInTail >= 0:
      var lr = initByteReader(tail)
      lr.pos = locPosInTail
      if lr.readU32LE() == SigZip64EndOfCentralDirLocator:
        discard lr.readU32LE()
        zip64EocdOffset = lr.readU64LE()
        discard lr.readU32LE()
        haveZip64Off = true
    if haveZip64Off and zip64EocdOffset < uint64(fileSize):
      let zrec = readRangeFromStream(s, int64(zip64EocdOffset), 56)
      let z = parseZip64EocdRecord(zrec, 0)
      entriesOnDisk = z.entriesOnDisk
      totalEntries = z.totalEntries
      cdSize = z.cdSize
      cdOffset = z.cdOffset
    # else: keep sentinel-derived values; parsing may fail clearly if unusable.

  if diskNo != 0'u16 or diskStart != 0'u16:
    if totalEntries != entriesOnDisk:
      raise packitUnsupported("Multi-disk ZIP archives are not supported")

  # Read central directory range (only).
  if cdOffset > uint64(fileSize):
    raise packitFormat("Central directory offset is beyond archive size")
  if cdSize > uint64(fileSize) - cdOffset:
    # clamp/allow; per-entry bounds checks will catch issues
    cdSize = uint64(fileSize) - cdOffset
  let cdBytes = readRangeFromStream(s, int64(cdOffset), int(cdSize))

  # Parse central directory entries from cdBytes (base offset 0).
  var cr = initByteReader(cdBytes)
  var entries: seq[ZipEntryRecord] = @[]
  var count: uint64 = 0
  while count < totalEntries and cr.canRead(46):
    let csig = cr.readU32LE()
    if csig != SigCentralHeader:
      # tolerate if no entries expected
      if count == 0 and totalEntries == 0: break
      raise packitFormat("Invalid central directory signature")
    entries.add(readCentralDirEntry(cr))
    inc count

  own = false
  ZipArchive(
    sourceKind: zskFile,
    data: @[],
    sourcePath: path,
    sourceSize: fileSize,
    sourceHandle: s,
    entries: entries,
    nameIndex: buildNameIndex(entries),
    comment: comment,
    opts: opts,
    cdOffset: cdOffset,
    cdSize: cdSize
  )

proc openZipFile*(path: string; opts: ZipReadOptions = defaultZipReadOptions()): ZipArchive =
  ## Read and parse a ZIP archive from disk.
  ## Fast path: reads EOCD + central directory only; payloads read on demand.
  ## Falls back to full in-memory parse for malformed/odd archives.
  try:
    result = openZipFileFast(path, opts)
  except PackitError, OSError, IOError:
    let data = readFileBytes(path)
    result = openZipBytes(data, opts)

proc entryCount*(z: ZipArchive): int =
  z.entries.len

proc getEntries*(z: ZipArchive): seq[EntryInfo] =
  ## Return metadata for all entries.
  result = newSeqOfCap[EntryInfo](z.entries.len)
  for e in z.entries:
    result.add(e.info)

proc findEntryIndex*(z: ZipArchive; name: string): int =
  ## Find an entry by name. Returns -1 if not found.
  let needle =
    try: normalizeZipName(name)
    except PackitFormatError: name.replace('\\', '/')
  if z.nameIndex.len > 0 or z.entries.len == 0:
    if z.nameIndex.hasKey(needle): return z.nameIndex[needle]
    if needle.len > 0 and not needle.endsWith("/"):
      let needleDir = needle & "/"
      if z.nameIndex.hasKey(needleDir): return z.nameIndex[needleDir]
    if needle != name and z.nameIndex.hasKey(name): return z.nameIndex[name]
    return -1
  # Fallback (no index built)
  for i, e in z.entries:
    if e.info.name == needle:
      return i
  if needle.len > 0 and not needle.endsWith("/"):
    let needleDir = needle & "/"
    for i, e in z.entries:
      if e.info.name == needleDir:
        return i
  for i, e in z.entries:
    if e.info.name == name:
      return i
  -1

proc getEntry*(z: ZipArchive; name: string): EntryInfo =
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  z.entries[idx].info

proc archiveSize(z: ZipArchive): int64 =
  case z.sourceKind
  of zskBytes: z.data.len.int64
  of zskFile: z.sourceSize

proc readArchiveRange(z: ZipArchive; offset: int64; nbytes: int): seq[byte] =
  if nbytes < 0:
    raise packitFormat("Invalid read range length")
  if nbytes == 0:
    return @[]
  case z.sourceKind
  of zskBytes:
    let off = int(offset)
    if off < 0 or off + nbytes > z.data.len:
      raise packitFormat("Archive read range out of bounds")
    result = newSeq[byte](nbytes)
    copyMem(addr result[0], unsafeAddr z.data[off], nbytes)
  of zskFile:
    if offset < 0 or offset + nbytes.int64 > z.sourceSize:
      raise packitFormat("Archive read range out of bounds")
    if z.sourceHandle != nil:
      z.sourceHandle.setPosition(int(offset))
      result = newSeq[byte](nbytes)
      var readTotal = 0
      while readTotal < nbytes:
        let m = z.sourceHandle.readData(addr result[readTotal], nbytes - readTotal)
        if m <= 0:
          raise packitIO("Unexpected end of file while reading ZIP range")
        inc readTotal, m
    else:
      result = readFileRange(z.sourcePath, offset, nbytes)

proc close*(z: var ZipArchive) =
  ## Close backing file handle if this archive was opened from disk.
  if z.sourceHandle != nil:
    z.sourceHandle.close()
    z.sourceHandle = nil

proc readArchiveU32LE(z: ZipArchive; offset: int64): uint32 =
  let b = z.readArchiveRange(offset, 4)
  uint32(b[0]) or (uint32(b[1]) shl 8) or (uint32(b[2]) shl 16) or (uint32(b[3]) shl 24)

proc readLocalPayloadRange(z: ZipArchive; rec: ZipEntryRecord): (int64, int) =
  ## Return (offset, length) of compressed payload within archive.
  var off = int64(toIntSafe(rec.localHeaderOffset, "local header offset"))
  var found = false
  let size = z.archiveSize()
  if off >= 0 and off + 30 <= size:
    let sig = z.readArchiveU32LE(off)
    if sig == SigLocalHeader:
      found = true
  if not found and z.sourceKind == zskBytes:
    # Fallback: scan in-memory for local header with matching name.
    var j = 0
    let target = rec.info.name
    while j + 30 <= z.data.len:
      if z.data[j] == byte(SigLocalHeader and 0xff) and
         z.data[j+1] == byte((SigLocalHeader shr 8) and 0xff) and
         z.data[j+2] == byte((SigLocalHeader shr 16) and 0xff) and
         z.data[j+3] == byte((SigLocalHeader shr 24) and 0xff):
        let localFlags = uint16(z.data[j+6]) or (uint16(z.data[j+7]) shl 8)
        var rh = initByteReader(z.data)
        rh.pos = j + 26
        let nlen = int(rh.readU16LE())
        let xlen = int(rh.readU16LE())
        if j + 30 + nlen <= z.data.len:
          var nm = (if nlen > 0: z.data[j+30 ..< j+30+nlen].toString() else: "")
          if (localFlags and FlagUtf8) == 0'u16:
            nm = decodeCp437(nm)
          if nm == target or nm.replace('\\','/') == target:
            off = int64(j)
            found = true
            discard xlen
            break
      inc j
  if not found:
    raise packitFormat("Invalid local header signature for entry: " & rec.info.name)

  let hdr = z.readArchiveRange(off, 30)
  var r = initByteReader(hdr)
  let sig = r.readU32LE()
  if sig != SigLocalHeader:
    raise packitFormat("Invalid local header signature for entry: " & rec.info.name)
  discard r.readU16LE() # version needed
  let flags = r.readU16LE()
  let methodId = r.readU16LE()
  discard r.readU16LE() # mtime
  discard r.readU16LE() # mdate
  discard r.readU32LE() # crc
  let compSizeLocal = r.readU32LE()
  let uncompSizeLocal = r.readU32LE()
  let nameLen = int(r.readU16LE())
  let extraLen = int(r.readU16LE())
  let dataOffset = off + 30 + int64(nameLen) + int64(extraLen)
  if dataOffset > size:
    raise packitFormat("Local header extends beyond archive data for entry: " & rec.info.name)

  if (flags and FlagEncrypted) != 0'u16 and not z.opts.ignoreEncryptionFlag:
    raise packitUnsupported("Encrypted ZIP entries are not supported: " & rec.info.name)
  if methodId != rec.methodId:
    raise packitFormat("Local/Central compression methodId mismatch for entry: " & rec.info.name)

  # Central directory is authoritative. If bit 3 is set, local sizes may be 0.
  var compSize = rec.info.compressedSize
  let hasDataDescriptor = (flags and FlagDataDescriptor) != 0'u16
  if not hasDataDescriptor and compSizeLocal != Zip64Sentinel32:
    # Validate local header against central directory when both are present.
    if uint64(compSizeLocal) != rec.info.compressedSize:
      raise packitFormat("Local/Central compressed size mismatch for entry: " & rec.info.name)
  discard uncompSizeLocal

  let compSizeInt = toIntSafe(compSize, "compressed size")
  if compSizeInt < 0 or dataOffset + int64(compSizeInt) > size:
    raise packitFormat("Compressed data extends beyond archive for entry: " & rec.info.name)
  (dataOffset, compSizeInt)

proc codecOptionsForEntry(z: ZipArchive; rec: ZipEntryRecord): CodecOptions =
  ## Codec options carrying the per-entry and compression-ratio limits.
  result = defaultCodecOptions()
  if z.opts.maxEntryDecompressed > 0'u64:
    result.maxDecompressedSize = z.opts.maxEntryDecompressed
  # Ratio guard (only when compressed size > 0).
  if z.opts.maxCompressionRatio > 0'u32 and rec.info.compressedSize > 0'u64:
    let maxByRatio = rec.info.compressedSize * uint64(z.opts.maxCompressionRatio)
    if result.maxDecompressedSize == 0'u64 or maxByRatio < result.maxDecompressedSize:
      result.maxDecompressedSize = maxByRatio

proc decompressEntryPayload(z: ZipArchive; rec: ZipEntryRecord; payload: openArray[byte]): seq[byte] =
  let codec = makeCodec(rec.info.codec)
  let opts = codecOptionsForEntry(z, rec)
  result = codec.decompress(payload, opts)

  # If central dir declared a size, validate it (helps detect corruption).
  if rec.info.kind == ekFile and rec.info.size != 0'u64:
    # Some producers may store 0 for certain cases; but generally size is known.
    discard
  if uint64(result.len) != rec.info.size and not ((rec.flags and 0x0008'u16) != 0'u16 and rec.info.size == 0'u64):
    # Be strict when we have a declared size.
    # But allow empty entries and tolerate if both are zero.
    if rec.info.size != uint64(result.len):
      # Only enforce when size was meaningfully known.
      # Central directory is authoritative; mismatch indicates corruption.
      # Some edge cases exist, but for MVP be strict.
      if rec.info.size > 0'u64 or result.len > 0:
        # Check mismatch.
        if rec.info.size != uint64(result.len):
          raise packitFormat("Uncompressed size mismatch for entry: " & rec.info.name &
            " (expected " & $rec.info.size & ", got " & $result.len & ")")

proc readEntryData*(z: ZipArchive; index: int): seq[byte] =
  ## Read and decompress an entry by index.
  if index < 0 or index >= z.entries.len:
    raise packitFormat("ZIP entry index out of range: " & $index)
  let rec = z.entries[index]
  if rec.info.kind == ekDirectory:
    return @[]

  let (off, compSize) = readLocalPayloadRange(z, rec)
  let outData =
    if compSize <= 0:
      decompressEntryPayload(z, rec, [])
    else:
      case z.sourceKind
      of zskBytes:
        let ioff = int(off)
        decompressEntryPayload(z, rec, z.data.toOpenArray(ioff, ioff + compSize - 1))
      of zskFile:
        let payload = z.readArchiveRange(off, compSize)
        decompressEntryPayload(z, rec, payload)

  if z.opts.verifyCrc:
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

  let (off, compSize) = readLocalPayloadRange(z, rec)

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
      case z.sourceKind
      of zskBytes:
        let ioff = int(off)
        total = codec.decompressToSink(z.data.toOpenArray(ioff, ioff + compSize - 1), sink, opts)
      of zskFile:
        let payload = z.readArchiveRange(off, compSize)
        total = codec.decompressToSink(payload, sink, opts)
    if z.opts.maxEntryDecompressed > 0'u64 and total > z.opts.maxEntryDecompressed:
      raise packitLimit("Decompressed size exceeds per-entry limit for entry: " & rec.info.name)
    if z.opts.verifyCrc and crc32Finish(crcState) != rec.info.crc32:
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
  if z.opts.verifyCrc and crc32Finish(crcState) != rec.info.crc32:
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
