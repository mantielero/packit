## ZIP central-directory parsing (EOCD / ZIP64 EOCD).
##
## Pure byte parsing: no file I/O. Produces `ZipArchive` values whose
## payload ranges are resolved later by `zip_reader`.

import std/strutils
import std/tables
import ../types
import ../errors
import ../io
import ../cp437
import ./zip_format

# ZIP reading
# -----------------------------

proc buildNameIndex*(entries: seq[ZipEntryRecord]): Table[string, int] =
  result = initTable[string, int]()
  for i, e in entries:
    if not result.hasKey(e.info.name):
      result[e.info.name] = i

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


proc readCentralDirEntry*(cr: var ByteReader): ZipEntryRecord =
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

  let (utFound, utMtime) = parseExtendedTimestamp(extra)
  let (ntfsFound, ntfsMtime) = parseNtfsTimestamp(extra)
  let (uxFound, uxUid, uxGid) = parseUxIds(extra)
  let entryModified =
    if utFound: utMtime
    elif ntfsFound: ntfsMtime
    else: fromDosDateTime(mtime, mdate)
  ZipEntryRecord(
    info: EntryInfo(
      name: normBase,
      kind: kind,
      size: uncompSize,
      compressedSize: compSize,
      crc32: crc,
      modified: entryModified,
      codec: codecKind,
      comment: entryComment,
      unixMode: (externalAttrs shr 16) and 0xffff'u32,
      unixUid: (if uxFound: uxUid else: 0'u32),
      unixGid: (if uxFound: uxGid else: 0'u32)
    ),
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: localOffset,
    externalAttrs: externalAttrs,
    extra: extra
  )
type
  EocdFields* = object
    diskNo*, diskStart*: uint16
    entriesOnDisk*, totalEntries*, cdSize*, cdOffset*: uint64
    comment*: string

proc parseEocdAt*(data: seq[byte]; eocdPos: int): EocdFields =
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


proc parseZip64EocdRecord*(data: seq[byte]; pos: int = 0): tuple[entriesOnDisk, totalEntries, cdSize, cdOffset: uint64] =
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
proc parseCentralDirectory*(data: seq[byte]; opts: ZipReadOptions): ZipArchive =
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


proc parseCentralDirectoryBytes*(data: seq[byte]; opts: ZipReadOptions): ZipArchive =
  ## Parse a ZIP archive from in-memory bytes.
  if data.len < 22:
    raise packitFormat("Data too small to be a ZIP archive")
  parseCentralDirectory(data, opts)
