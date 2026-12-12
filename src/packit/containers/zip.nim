## ZIP container (Phase 1).
##
## Supports reading and writing .zip archives with Store (0) and Deflate (8).
## The design keeps container logic separate from codec implementations.

import std/os
import std/streams
import std/times
import std/strutils
import std/math
import std/tables
import ../types
import ../errors
import ../io
import ../codecs/codec_base
import ../codecs/store
when defined(packitZippyDeflate):
  import ../codecs/zippy_deflate
else:
  import ../codecs/deflate

const
  SigLocalHeader* = 0x04034b50'u32
  SigCentralHeader* = 0x02014b50'u32
  SigEndOfCentralDir* = 0x06054b50'u32
  SigDataDescriptor* = 0x08074b50'u32
  SigZip64EndOfCentralDir* = 0x06064b50'u32
  SigZip64EndOfCentralDirLocator* = 0x07064b50'u32

  ZipVersionDefault* = 20'u16      # 2.0 (deflate)
  ZipVersionStore* = 10'u16        # 1.0
  ZipVersionZip64* = 45'u16        # 4.5
  ZipMethodStore* = 0'u16
  ZipMethodDeflate* = 8'u16

  FlagUtf8* = 0x0800'u16           # Language encoding flag (UTF-8)
  FlagEncrypted* = 0x0001'u16
  FlagDataDescriptor* = 0x0008'u16

  Zip64ExtraId* = 0x0001'u16
  Zip64Sentinel16* = 0xffff'u16
  Zip64Sentinel32* = 0xffffffff'u32

type
  ZipEntryRecord* = object
    ## Internal record combining central directory info and data location.
    info*: EntryInfo
    methodId*: uint16
    flags*: uint16
    versionNeeded*: uint16
    localHeaderOffset*: uint64
    externalAttrs*: uint32
    extra*: seq[byte]

  ZipSourceKind* = enum
    zskBytes
    zskFile

  ZipArchive* = object
    ## Parsed ZIP archive view.
    ## For file-backed archives, payloads are read on demand (seek+read).
    sourceKind*: ZipSourceKind
    data*: seq[byte]        # used for zskBytes
    sourcePath*: string     # used for zskFile
    sourceSize*: int64
    sourceHandle*: Stream   # optional open handle for zskFile
    entries*: seq[ZipEntryRecord]
    nameIndex*: Table[string, int]
    comment*: string
    opts*: ZipReadOptions

  ZipWriter* = ref object
    ## Streaming/buffered ZIP writer.
    stream*: Stream
    ownsStream*: bool
    path*: string
    opts*: ZipWriteOptions
    entries*: seq[ZipEntryRecord]
    closed*: bool

proc codecKindFromMethod(methodId: uint16): CodecKind =
  case methodId
  of ZipMethodStore: ccStore
  of ZipMethodDeflate: ccDeflate
  else: ccUnknown

proc codecKindFromMethodStrict(methodId: uint16): CodecKind =
  let k = codecKindFromMethod(methodId)
  if k == ccUnknown:
    raise packitUnsupported("Unsupported ZIP compression methodId: " & $methodId)
  k

proc methodFromCodec(kind: CodecKind): uint16 =
  case kind
  of ccStore: ZipMethodStore
  of ccDeflate: ZipMethodDeflate
  else:
    raise packitUnsupported("Unsupported ZIP codec: " & $kind)

proc makeCodec(kind: CodecKind): Codec =
  case kind
  of ccStore: Codec(newStoreCodec())
  of ccDeflate:
    when defined(packitZippyDeflate):
      Codec(newZippyDeflateCodec())
    else:
      Codec(newDeflateCodec())
  else:
    raise packitUnsupported("No codec implementation for: " & $kind)

proc normalizeZipName(name: string): string =
  ## Normalize an entry name for ZIP use.
  ## - converts backslashes to slashes
  ## - rejects absolute paths / drive prefixes / NUL
  ## - rejects empty names and path traversal
  if name.len == 0:
    raise packitFormat("ZIP entry name cannot be empty")
  if name.contains('\0'):
    raise packitFormat("ZIP entry name contains NUL")
  var n = name.replace('\\', '/')
  # Reject absolute paths (unsafe in archives).
  if n.startsWith('/'):
    raise packitFormat("ZIP entry name is absolute: " & name)
  if n.len >= 2 and n[1] == ':':
    raise packitFormat("ZIP entry name has drive prefix: " & name)

  let parts = n.split('/')
  var clean: seq[string] = @[]
  for p in parts:
    if p.len == 0:
      continue
    if p == ".":
      continue
    if p == "..":
      raise packitFormat("ZIP entry name contains path traversal: " & name)
    clean.add(p)
  if clean.len == 0:
    raise packitFormat("ZIP entry name resolves to empty: " & name)
  result = clean.join("/")

proc isDirName(name: string): bool =
  name.len > 0 and name[name.len - 1] == '/'

proc toIntSafe(v: uint64; ctx: string): int =
  if v > uint64(high(int)):
    raise packitFormat("Value out of range for " & ctx)
  int(v)

proc parseZip64Extra(extra: seq[byte]; needUncomp, needComp, needOffset: bool;
                     uncomp, comp, offset: var uint64) =
  ## Parse ZIP64 extended information extra field (0x0001).
  ## Fields appear in order: uncompressed size, compressed size,
  ## local header offset, disk start number (only those whose 32-bit
  ## fields are set to 0xFFFF/0xFFFFFFFF).
  var i = 0
  while i + 4 <= extra.len:
    let headerId = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
    let dataSize = int(uint16(extra[i + 2]) or (uint16(extra[i + 3]) shl 8))
    i += 4
    if i + dataSize > extra.len:
      break
    if headerId == Zip64ExtraId:
      var p = i
      if needUncomp:
        if p + 8 > i + dataSize: return
        var v: uint64 = 0
        for k in 0 .. 7: v = v or (uint64(extra[p + k]) shl (8 * k))
        uncomp = v
        p += 8
      if needComp:
        if p + 8 > i + dataSize: return
        var v: uint64 = 0
        for k in 0 .. 7: v = v or (uint64(extra[p + k]) shl (8 * k))
        comp = v
        p += 8
      if needOffset:
        if p + 8 > i + dataSize: return
        var v: uint64 = 0
        for k in 0 .. 7: v = v or (uint64(extra[p + k]) shl (8 * k))
        offset = v
        p += 8
      return
    i += dataSize

# -----------------------------
# DOS time/date
# -----------------------------

proc toDosDateTime(t: Time): (uint16, uint16) =
  ## Convert Time to DOS date/time. Falls back to 1980-01-01 00:00:00.
  try:
    let dt = t.utc
    let year = dt.year
    let dosYear = if year < 1980: 0 else: min(year - 1980, 127)
    let month = clamp(dt.month.ord, 1, 12)
    let mday = clamp(dt.monthday, 1, 31)
    let hour = clamp(dt.hour, 0, 23)
    let minute = clamp(dt.minute, 0, 59)
    let second = clamp(dt.second, 0, 59)
    let dosTime = uint16((hour shl 11) or (minute shl 5) or (second div 2))
    let dosDate = uint16((dosYear shl 9) or (month shl 5) or mday)
    (dosTime, dosDate)
  except CatchableError:
    (0'u16, uint16((0 shl 9) or (1 shl 5) or 1)) # 1980-01-01

proc fromDosDateTime(dosTime, dosDate: uint16): OptionTime =
  ## Convert DOS date/time to Time. Returns noneTime() on invalid values.
  let second = int(dosTime and 0x1f'u16) * 2
  let minute = int((dosTime shr 5) and 0x3f'u16)
  let hour = int((dosTime shr 11) and 0x1f'u16)
  let day = int(dosDate and 0x1f'u16)
  let month = int((dosDate shr 5) and 0x0f'u16)
  let year = int((dosDate shr 9) and 0x7f'u16) + 1980
  if month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 59:
    return noneTime()
  try:
    let dt = dateTime(year, Month(month), day, hour, minute, second, 0, utc())
    someTime(dt.toTime)
  except CatchableError:
    noneTime()

proc defaultDosDateTime(): (uint16, uint16) =
  # 1980-01-01 00:00:00
  (0'u16, uint16((0 shl 9) or (1 shl 5) or 1))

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

proc parseCentralDirectory(data: seq[byte]; opts: ZipReadOptions): ZipArchive =
  var eocdPos = findEndOfCentralDir(data)
  var r = initByteReader(data)
  r.pos = eocdPos
  let sig = r.readU32LE()
  if sig != SigEndOfCentralDir:
    raise packitFormat("Invalid EOCD signature")
  let diskNo = r.readU16LE()
  let diskStart = r.readU16LE()
  var entriesOnDisk = uint64(r.readU16LE())
  var totalEntries = uint64(r.readU16LE())
  var cdSize = uint64(r.readU32LE())
  var cdOffset = uint64(r.readU32LE())
  let commentLen = int(r.readU16LE())
  let comment =
    if commentLen > 0:
      if not r.canRead(commentLen):
        raise packitFormat("Truncated ZIP comment")
      r.readStr(commentLen)
    else:
      ""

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
      var zr = initByteReader(data)
      zr.pos = zip64EocdPos
      let zsig = zr.readU32LE()
      if zsig != SigZip64EndOfCentralDir:
        raise packitFormat("Invalid ZIP64 EOCD signature")
      discard zr.readU64LE() # size of zip64 eocd record
      discard zr.readU16LE() # version made by
      discard zr.readU16LE() # version needed
      discard zr.readU32LE() # disk number
      discard zr.readU32LE() # disk start
      entriesOnDisk = zr.readU64LE()
      totalEntries = zr.readU64LE()
      cdSize = zr.readU64LE()
      cdOffset = zr.readU64LE()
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

    let name = cr.readStr(nameLen)
    let extra = cr.readBytes(extraLen)
    let entryComment =
      if commentLen2 > 0: cr.readStr(commentLen2) else: ""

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
    let finalName = normBase

    entries.add(ZipEntryRecord(
      info: EntryInfo(
        name: finalName,
        kind: kind,
        size: uncompSize,
        compressedSize: compSize,
        crc32: crc,
        modified: fromDosDateTime(mtime, mdate),
        codec: codecKind,
        comment: entryComment
      ),
      methodId: methodId,
      flags: flags,
      versionNeeded: versionNeeded,
      localHeaderOffset: localOffset,
      externalAttrs: externalAttrs,
      extra: extra
    ))
    inc count

  ZipArchive(sourceKind: zskBytes, data: data, sourcePath: "", sourceSize: int64(data.len), entries: entries, nameIndex: buildNameIndex(entries), comment: comment, opts: opts)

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
  var r = initByteReader(tail)
  r.pos = eocdPosInTail
  let sig = r.readU32LE()
  if sig != SigEndOfCentralDir:
    raise packitFormat("Invalid EOCD signature")
  let diskNo = r.readU16LE()
  let diskStart = r.readU16LE()
  var entriesOnDisk = uint64(r.readU16LE())
  var totalEntries = uint64(r.readU16LE())
  var cdSize = uint64(r.readU32LE())
  var cdOffset = uint64(r.readU32LE())
  let commentLen = int(r.readU16LE())
  let comment =
    if commentLen > 0 and r.canRead(commentLen): r.readStr(commentLen) else: ""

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
      var zr = initByteReader(zrec)
      if zr.readU32LE() == SigZip64EndOfCentralDir:
        discard zr.readU64LE()
        discard zr.readU16LE()
        discard zr.readU16LE()
        discard zr.readU32LE()
        discard zr.readU32LE()
        entriesOnDisk = zr.readU64LE()
        totalEntries = zr.readU64LE()
        cdSize = zr.readU64LE()
        cdOffset = zr.readU64LE()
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

    let name = cr.readStr(nameLen)
    let extra = cr.readBytes(extraLen)
    let entryComment =
      if commentLen2 > 0: cr.readStr(commentLen2) else: ""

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
          rawName
    let finalName = normBase

    entries.add(ZipEntryRecord(
      info: EntryInfo(
        name: finalName,
        kind: kind,
        size: uncompSize,
        compressedSize: compSize,
        crc32: crc,
        modified: fromDosDateTime(mtime, mdate),
        codec: codecKind,
        comment: entryComment
      ),
      methodId: methodId,
      flags: flags,
      versionNeeded: versionNeeded,
      localHeaderOffset: localOffset,
      externalAttrs: externalAttrs,
      extra: extra
    ))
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
    opts: opts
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
        var rh = initByteReader(z.data)
        rh.pos = j + 26
        let nlen = int(rh.readU16LE())
        let xlen = int(rh.readU16LE())
        if j + 30 + nlen <= z.data.len:
          let nm = (if nlen > 0: z.data[j+30 ..< j+30+nlen].toString() else: "")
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

proc decompressEntryPayload(z: ZipArchive; rec: ZipEntryRecord; payload: openArray[byte]): seq[byte] =
  let codec = makeCodec(rec.info.codec)
  var opts = defaultCodecOptions()
  # Enforce per-entry limit.
  if z.opts.maxEntryDecompressed > 0'u64:
    opts.maxDecompressedSize = z.opts.maxEntryDecompressed
  # Ratio guard (only when compressed size > 0).
  if z.opts.maxCompressionRatio > 0'u32 and rec.info.compressedSize > 0'u64:
    let maxByRatio = rec.info.compressedSize * uint64(z.opts.maxCompressionRatio)
    if opts.maxDecompressedSize == 0'u64 or maxByRatio < opts.maxDecompressedSize:
      opts.maxDecompressedSize = maxByRatio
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

proc isZipSymlink(rec: ZipEntryRecord): bool =
  ## Best-effort symlink detection from Unix external attributes.
  let mode = (rec.externalAttrs shr 16) and 0xffff'u32
  # S_IFLNK = 0120000 (octal)
  (mode and 0o170000'u32) == 0o120000'u32

proc validateExtractName(name: string; opts: ExtractOptions) =
  if name.len == 0:
    raise packitFormat("Refusing to extract empty entry name")
  if name.contains('\0'):
    raise packitFormat("Refusing to extract entry with NUL byte: " & name)
  # Reject absolute paths / drive prefixes / UNC.
  if name.startsWith("/") or name.startsWith("\\"):
    raise packitFormat("Refusing to extract absolute path: " & name)
  if name.len >= 2 and name[1] == ':':
    raise packitFormat("Refusing to extract drive-prefixed path: " & name)
  let parts = name.replace('\\', '/').split('/')
  var depth = 0
  for p in parts:
    if p.len == 0 or p == ".": continue
    if p == "..":
      raise packitFormat("Refusing to extract path traversal: " & name)
    inc depth
  if opts.maxPathDepth > 0 and depth > opts.maxPathDepth:
    raise packitLimit("Extraction path depth exceeds limit: " & name)

proc extractAll*(z: ZipArchive; destDir: string; opts: ExtractOptions = defaultExtractOptions()) =
  ## Extract all entries into `destDir`.
  ##
  ## Creates directories as needed. Rejects path traversal and unsafe paths.
  createDir(destDir)
  let normalizedDest = absolutePath(normalizedPath(destDir))
  var total: uint64 = 0
  for i, rec in z.entries:
    let name = rec.info.name
    validateExtractName(name, opts)

    let relPath = name.replace('\\', '/')
    let outPath = destDir / relPath.replace('/', DirSep)
    let normalizedOut = absolutePath(normalizedPath(outPath))
    if normalizedOut != normalizedDest and not normalizedOut.startsWith(normalizedDest & DirSep):
      raise packitFormat("Refusing to extract outside destination: " & name)

    if rec.info.kind == ekDirectory:
      createDir(outPath)
      continue

    if isZipSymlink(rec):
      case opts.symlinkPolicy
      of spReject:
        raise packitUnsupported("Refusing to extract symlink entry: " & name)
      of spSkip:
        continue

    let parent = parentDir(outPath)
    if parent.len > 0:
      createDir(parent)

    if not opts.overwrite and fileExists(outPath):
      raise packitIO("Refusing to overwrite existing file: " & outPath)

    let data = readEntryData(z, i)
    total += uint64(data.len)
    if z.opts.maxTotalDecompressed > 0'u64 and total > z.opts.maxTotalDecompressed:
      raise packitLimit("Total decompressed size exceeds limit")

    let s = newFileStream(outPath, fmWrite)
    if s.isNil:
      raise packitIO("Cannot open output file for writing: " & outPath)
    try:
      if data.len > 0:
        s.writeData(unsafeAddr data[0], data.len)
    finally:
      s.close()

# -----------------------------
# ZIP writing
# -----------------------------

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
