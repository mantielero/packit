## ZIP format constants and small helpers.
##
## Internal module used by the ZIP container implementation.

import std/[streams, times, tables, math, memfiles]
import ../types
import ../errors
import ../names
import ../codecs/registry
export registry
export names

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
  ZipMethodLzma* = 14'u16          # LZMA (ZIP-specific framing; not exposed)
  ZipMethodZstd* = 93'u16          # Zstandard (own codec; -d:packitZstd = libzstd)
  ZipMethodXz* = 95'u16            # XZ (top-level stream format; not a ZIP codec)
  ZipMethodAes* = 99'u16           # WinZip AES (extra field 0x9901)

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
    sourceMap*: MemFile     # read-only mmap of sourcePath when available
    sourceMapped*: bool     # true when sourceMap is live (zero-copy slices)
    entries*: seq[ZipEntryRecord]
    nameIndex*: Table[string, int]
    comment*: string
    opts*: ZipReadOptions
    cdOffset*: uint64
    cdSize*: uint64

  ZipWriter* = ref object
    ## Streaming/buffered ZIP writer.
    stream*: Stream
    ownsStream*: bool
    path*: string
    opts*: ZipWriteOptions
    entries*: seq[ZipEntryRecord]
    closed*: bool
    inEntry*: bool       # true while a streaming entry is open
    appendMode*: bool    # true for in-place append: close truncates the stale tail

proc codecKindFromMethod*(methodId: uint16): CodecKind =
  case methodId
  of ZipMethodStore: ccStore
  of ZipMethodDeflate: ccDeflate
  of ZipMethodZstd: ccZstd
  of ZipMethodAes: ccUnknown # real codec is in the 0x9901 extra; resolved by the AES-aware reader paths
  else: ccUnknown

proc codecKindFromMethodStrict*(methodId: uint16): CodecKind =
  case methodId
  of ZipMethodLzma:
    raise packitUnsupported(
      "ZIP LZMA method (14) is not supported; use standalone .lzma/.xz streams")
  of ZipMethodXz:
    raise packitUnsupported(
      "ZIP XZ method (95) is not supported; use the top-level .xz stream API")
  else:
    discard
  let k = codecKindFromMethod(methodId)
  if k == ccUnknown:
    raise packitUnsupported("Unsupported ZIP compression methodId: " & $methodId)
  k

proc methodFromCodec*(kind: CodecKind): uint16 =
  case kind
  of ccStore: ZipMethodStore
  of ccDeflate: ZipMethodDeflate
  of ccZstd: ZipMethodZstd
  else:
    raise packitUnsupported("Unsupported ZIP codec: " & $kind)

proc toIntSafe*(v: uint64; ctx: string): int =
  if v > uint64(high(int)):
    raise packitFormat("Value out of range for " & ctx)
  int(v)

proc parseZip64Extra*(extra: seq[byte]; needUncomp, needComp, needOffset: bool;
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

proc toDosDateTime*(t: Time): (uint16, uint16) =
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

proc fromDosDateTime*(dosTime, dosDate: uint16): OptionTime =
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

proc defaultDosDateTime*(): (uint16, uint16) =
  # 1980-01-01 00:00:00
  (0'u16, uint16((0 shl 9) or (1 shl 5) or 1))


proc buildZip64Extra*(uncomp, comp: uint64; localOffset: uint64; includeOffset: bool): seq[byte] =
  ## Build ZIP64 extended information extra field.
  ## Order: uncompressed size, compressed size, local header offset (optional).
  var payload: seq[byte] = @[]
  for k in 0 .. 7: payload.add(byte((uncomp shr (8 * k)) and 0xff'u64))
  for k in 0 .. 7: payload.add(byte((comp shr (8 * k)) and 0xff'u64))
  if includeOffset:
    for k in 0 .. 7: payload.add(byte((localOffset shr (8 * k)) and 0xff'u64))
  result = @[]
  result.add(byte(Zip64ExtraId and 0xff'u16))
  result.add(byte((Zip64ExtraId shr 8) and 0xff'u16))
  let ds = uint16(payload.len)
  result.add(byte(ds and 0xff'u16))
  result.add(byte((ds shr 8) and 0xff'u16))
  result.add(payload)

proc needsZip64*(uncomp, comp, localOffset: uint64): bool =
  uncomp >= uint64(Zip64Sentinel32) or comp >= uint64(Zip64Sentinel32) or localOffset >= uint64(Zip64Sentinel32)

const UtExtraId* = 0x5455'u16 # "UT" extended timestamp

proc parseExtendedTimestamp*(extra: openArray[byte]): tuple[found: bool, mtime: OptionTime] =
  ## Parse the Info-ZIP extended timestamp extra (0x5455).
  ##
  ## Body: flags(1) + [mtime(4) if bit0] + [atime(4) if bit1] +
  ## [ctime(4) if bit2] (central directory only carries mtime when
  ## bit0 set). Malformed/truncated fields are ignored (found=false)
  ## so a corrupt extra never breaks listing — matching the
  ## `extended_timestamp_bad.zip` fixture expectation.
  var i = 0
  while i + 4 <= extra.len:
    let hid = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
    let dsz = int(uint16(extra[i + 2]) or (uint16(extra[i + 3]) shl 8))
    i += 4
    if i + dsz > extra.len:
      break
    if hid == UtExtraId:
      if dsz < 1:
        return (false, noneTime())
      let flags = extra[i]
      if (flags and 0x01'u8) == 0'u8 or dsz < 5:
        return (false, noneTime())
      var v: uint32 = 0
      for k in 0 ..< 4:
        v = v or (uint32(extra[i + 1 + k]) shl (8 * k))
      return (true, someTime(fromUnix(int64(v))))
    i += dsz
  (false, noneTime())

const NtfsExtraId* = 0x000a'u16
const UxExtraId* = 0x7875'u16 # "ux" Unix UID/GID

proc parseNtfsTimestamp*(extra: openArray[byte]): tuple[found: bool, mtime: OptionTime] =
  ## Parse the NTFS extra (0x000a) modification FILETIME (tag 0x0001).
  ##
  ## Body: reserved(4) + [tag(2) + size(2) + data]*; tag 1 carries
  ## mtime/atime/ctime FILETIMEs (8 bytes each, 100ns since 1601).
  ## Malformed fields are ignored (found=false).
  var i = 0
  while i + 4 <= extra.len:
    let hid = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
    let dsz = int(uint16(extra[i + 2]) or (uint16(extra[i + 3]) shl 8))
    i += 4
    if i + dsz > extra.len:
      break
    if hid == NtfsExtraId:
      var p = i + 4 # skip reserved
      let bodyEnd = i + dsz
      while p + 4 <= bodyEnd:
        let tag = uint16(extra[p]) or (uint16(extra[p + 1]) shl 8)
        let tsz = int(uint16(extra[p + 2]) or (uint16(extra[p + 3]) shl 8))
        p += 4
        if p + tsz > bodyEnd:
          break
        if tag == 0x0001'u16 and tsz >= 8:
          var ft: uint64 = 0
          for k in 0 ..< 8:
            ft = ft or (uint64(extra[p + k]) shl (8 * k))
          # FILETIME epoch 1601 -> Unix epoch delta in 100ns units.
          const EpochDelta100ns = 116444736000000000'u64
          if ft >= EpochDelta100ns:
            let unix100ns = ft - EpochDelta100ns
            return (true, someTime(fromUnix(int64(unix100ns div 10000000'u64))))
          return (false, noneTime())
        p += tsz
      return (false, noneTime())
    i += dsz
  (false, noneTime())

proc parseUxIds*(extra: openArray[byte]): tuple[found: bool, uid: uint32, gid: uint32] =
  ## Parse the Unix UID/GID extra (0x7875): version(1)=1,
  ## uidSize(1)+uid(LE), gidSize(1)+gid(LE). Tolerates truncation.
  var i = 0
  while i + 4 <= extra.len:
    let hid = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
    let dsz = int(uint16(extra[i + 2]) or (uint16(extra[i + 3]) shl 8))
    i += 4
    if i + dsz > extra.len:
      break
    if hid == UxExtraId:
      if dsz < 1:
        return (false, 0'u32, 0'u32)
      var p = i + 1 # skip version
      let bodyEnd = i + dsz
      if p >= bodyEnd:
        return (false, 0'u32, 0'u32)
      let uidSize = int(extra[p]); inc p
      if p + uidSize > bodyEnd:
        return (false, 0'u32, 0'u32)
      var uid: uint32 = 0
      for k in 0 ..< uidSize:
        uid = uid or (uint32(extra[p + k]) shl (8 * k))
      p += uidSize
      if p >= bodyEnd:
        return (true, uid, 0'u32)
      let gidSize = int(extra[p]); inc p
      if p + gidSize > bodyEnd:
        return (true, uid, 0'u32)
      var gid: uint32 = 0
      for k in 0 ..< gidSize:
        gid = gid or (uint32(extra[p + k]) shl (8 * k))
      return (true, uid, gid)
    i += dsz
  (false, 0'u32, 0'u32)

proc buildNtfsTimestamp*(mtime: Time): seq[byte] =
  ## Build an NTFS extra (0x000a) with tag 1 FILETIMEs (mtime repeated
  ## for atime/ctime; only mtime is parsed back by packit).
  let ft = uint64(mtime.toUnix) * 10000000'u64 + 116444736000000000'u64
  var body: seq[byte] = @[]
  for k in 0 ..< 4: body.add(0'u8) # reserved
  body.add(1'u8); body.add(0'u8) # tag 1
  body.add(24'u8); body.add(0'u8) # size 24 = 3 x FILETIME
  for _ in 0 ..< 3:
    for k in 0 ..< 8:
      body.add(byte((ft shr (8 * k)) and 0xff'u64))
  result = @[]
  result.add(byte(NtfsExtraId and 0xff'u16))
  result.add(byte((NtfsExtraId shr 8) and 0xff'u16))
  result.add(byte(body.len and 0xff))
  result.add(byte((body.len shr 8) and 0xff))
  result.add(body)

proc buildUxIds*(uid: uint32; gid: uint32): seq[byte] =
  ## Build a UX extra (0x7875): version 1, uid/gid as minimal LE.
  proc enc(v: uint32): seq[byte] =
    result = @[]
    var x = v
    while true:
      result.add(byte(x and 0xff'u32))
      x = x shr 8
      if x == 0: break
  let u = enc(uid)
  let g = enc(gid)
  result = @[]
  result.add(byte(UxExtraId and 0xff'u16))
  result.add(byte((UxExtraId shr 8) and 0xff'u16))
  let bodyLen = 1 + 1 + u.len + 1 + g.len
  result.add(byte(bodyLen and 0xff))
  result.add(byte((bodyLen shr 8) and 0xff))
  result.add(1'u8) # version
  result.add(byte(u.len)); result.add(u)
  result.add(byte(g.len)); result.add(g)

proc buildExtendedTimestamp*(mtime: Time): seq[byte] =
  ## Build a central-directory UT extra carrying only mtime (flags=1).
  result = @[]
  result.add(byte(UtExtraId and 0xff'u16))
  result.add(byte((UtExtraId shr 8) and 0xff'u16))
  result.add(5'u8); result.add(0'u8) # data size
  result.add(1'u8) # flags: mtime present
  let v = uint32(max(0'i64, mtime.toUnix))
  for k in 0 ..< 4:
    result.add(byte((v shr (8 * k)) and 0xff'u32))
