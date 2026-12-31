## TAR (USTAR) container implementation.
##
## Supports reading and writing uncompressed tar archives with regular files
## and directories. GNU long names ('L') are read; pax extended headers are
## parsed for `path`/`mtime` on a best-effort basis. Compression (tar.gz) is a
## separate wrapper (see `gzip.nim` and the `TarGz*` helpers below).

import std/[os, streams, strutils, times]
import ../types
import ../errors
import ../io
import ../names
import ../fsutil
import ../codecs/xz_enc
import ./gzip
import ./xz

const
  TarBlockSize* = 512
  TarNameLen = 100
  TarLinkLen = 100
  TarPrefixLen = 155
  TarMagic = "ustar\0"
  TarVersion = "00"

type
  TarSourceKind* = enum
    tskBytes
    tskFile

  TarEntryRecord* = object
    info*: EntryInfo
    dataOffset*: uint64
    typeflag*: char
    mode*: uint32
    linkName*: string
    sparseMap*: seq[tuple[offset: uint64, numBytes: uint64]] # GNU 'S' segments

  TarArchive* = object
    sourceKind*: TarSourceKind
    data*: seq[byte]
    sourcePath*: string
    sourceSize*: int64
    sourceHandle*: Stream
    entries*: seq[TarEntryRecord]
    closed*: bool

  TarWriter* = ref object
    stream*: Stream
    ownsStream*: bool
    path*: string
    closed*: bool
    gzipPath*: string   # set for tar.gz writers
    gzipLevel*: int
    xzPath*: string     # set for tar.xz writers
    xzOpts*: XzOptions
    xzActive: bool      # true while writing through the streaming XZ encoder
    xzWriter: XzStreamWriter

# -----------------------------
# Header parsing
# -----------------------------

proc fieldString(data: openArray[byte]; offset, length: int): string =
  var last = offset + length
  var i = offset
  while i < last and data[i] != 0'u8:
    inc i
  result = newString(i - offset)
  if result.len > 0:
    copyMem(addr result[0], unsafeAddr data[offset], result.len)

proc parseOctal(data: openArray[byte]; offset, length: int): uint64 =
  ## Parse an octal tar numeric field. Supports GNU base-256 for large values.
  if length <= 0:
    return 0'u64
  if (data[offset] and 0x80'u8) != 0'u8:
    # GNU base-256: remaining bytes are big-endian.
    result = uint64(data[offset] and 0x7f'u8)
    for k in 1 ..< length:
      result = (result shl 8) or uint64(data[offset + k])
    return result
  var seen = false
  for k in 0 ..< length:
    let b = data[offset + k]
    if b == 0'u8 or b == 32'u8:
      if seen:
        break
      continue
    if b < byte('0') or b > byte('7'):
      raise packitFormat("Invalid octal field in tar header")
    seen = true
    result = result * 8'u64 + uint64(b - byte('0'))

proc headerChecksum(header: openArray[byte]): uint64 =
  for i in 0 ..< TarBlockSize:
    if i >= 148 and i < 156:
      result += 32'u64
    else:
      result += uint64(header[i])

proc verifyHeaderChecksum(header: openArray[byte]; where: string) =
  let stored = parseOctal(header, 148, 8)
  let computed = headerChecksum(header)
  if stored != computed:
    raise packitChecksum("Invalid tar header checksum at " & where)

proc allZero(data: openArray[byte]): bool =
  for b in data:
    if b != 0'u8:
      return false
  true

proc parseInlineDecimal(data: openArray[byte]; start, stop: int): uint64 =
  result = 0
  for i in start ..< stop:
    let b = data[i]
    if b < byte('0') or b > byte('9'):
      break
    result = result * 10 + uint64(b - byte('0'))

type
  PaxRecords = object
    path: string
    linkpath: string
    mtime: int64
    hasMtime: bool
    size: uint64
    hasSize: bool

proc parsePaxRecords(data: openArray[byte]): PaxRecords =
  ## Parse `key=value` records from a pax extended header payload.
  var i = 0
  while i < data.len:
    var j = i
    while j < data.len and data[j] != 32'u8: # space
      inc j
    if j >= data.len:
      break
    let recLen = int(parseInlineDecimal(data, i, j))
    if recLen <= 0 or i + recLen > data.len:
      break
    var k = j + 1
    var keyEnd = k
    while keyEnd < i + recLen and data[keyEnd] != byte('='):
      inc keyEnd
    if keyEnd < i + recLen:
      let key = fieldString(data, k, keyEnd - k)
      var valEnd = i + recLen
      # The record length includes a trailing newline (may include NULs).
      while valEnd > keyEnd + 1 and
            (data[valEnd - 1] == 0'u8 or data[valEnd - 1] == byte('\n') or
             data[valEnd - 1] == byte('\r')):
        dec valEnd
      let value = fieldString(data, keyEnd + 1, valEnd - keyEnd - 1)
      case key
      of "path":
        result.path = value
      of "linkpath":
        result.linkpath = value
      of "mtime":
        # Seconds since epoch, optionally with fractional part.
        var intPart = ""
        for ch in value:
          if ch == '.':
            break
          intPart.add(ch)
        try:
          result.mtime = parseInt(intPart)
          result.hasMtime = true
        except ValueError:
          discard
      of "size":
        try:
          result.size = uint64(parseInt(value))
          result.hasSize = true
        except ValueError:
          discard
      else:
        discard
    i += recLen

proc parsePaxPath(data: openArray[byte]): string =
  ## Extract the `path=` record from a pax extended header (best effort).
  parsePaxRecords(data).path

proc decodeTarName(name, prefix: string): string =
  ## Combine the ustar prefix/name fields. Names are kept as stored (including
  ## any unsafe components); path safety is enforced at extraction time.
  let combined = if prefix.len > 0: prefix & "/" & name else: name
  combined.replace('\\', '/')

proc parseTarHeader(header: openArray[byte]): TarEntryRecord =
  var nameBytes = fieldString(header, 0, TarNameLen)
  let prefix = fieldString(header, 345, TarPrefixLen)
  let typeflag = char(header[156])
  let kind =
    if typeflag == '5' or (nameBytes.len > 0 and nameBytes[^1] == '/'): ekDirectory
    else: ekFile
  var name = decodeTarName(nameBytes, prefix)
  if kind == ekDirectory and not name.endsWith("/"):
    name.add('/')

  var size = if kind == ekDirectory: 0'u64 else: parseOctal(header, 124, 12)
  var sparseMap: seq[tuple[offset: uint64, numBytes: uint64]] = @[]
  if typeflag == 'S':
    # GNU old sparse: map at 386 (offset,numbytes octal pairs, up to
    # 4 in-header), real size at 483. Continuation entries (isextended
    # byte at 504) are handled by the caller via following blocks.
    var p = 386
    for _ in 0 ..< 4:
      let off = parseOctal(header, p, 12)
      let nb = parseOctal(header, p + 12, 12)
      if nb == 0'u64:
        break
      sparseMap.add((off, nb))
      p += 24
    let realSize = parseOctal(header, 483, 12)
    if realSize > 0'u64:
      size = realSize
  let mtime = parseOctal(header, 136, 12)
  let mode = uint32(parseOctal(header, 100, 8))
  let linkName = fieldString(header, 157, 100)
  # The tar mode field normally stores permission bits only; add the Unix
  # file-type bits used by link detection.
  var unixMode = mode
  case typeflag
  of '2': unixMode = unixMode or 0o120000'u32
  of '5': unixMode = unixMode or 0o040000'u32
  else: unixMode = unixMode or 0o100000'u32
  result = TarEntryRecord(
    info: EntryInfo(
      name: name,
      kind: kind,
      size: size,
      compressedSize: size,
      crc32: 0'u32,
      modified: someTime(fromUnix(int64(mtime))),
      codec: ccStore,
      comment: "",
      unixMode: unixMode,
      linkTarget: linkName
    ),
    dataOffset: 0'u64,
    typeflag: typeflag,
    mode: mode,
    linkName: linkName,
    sparseMap: sparseMap
  )

# -----------------------------
# Reading
# -----------------------------

proc readRange(t: TarArchive; offset: int64; nbytes: int): seq[byte] =
  if nbytes <= 0:
    return @[]
  case t.sourceKind
  of tskBytes:
    let off = int(offset)
    if off < 0 or off + nbytes > t.data.len:
      raise packitFormat("Tar read range out of bounds")
    result = newSeq[byte](nbytes)
    copyMem(addr result[0], unsafeAddr t.data[off], nbytes)
  of tskFile:
    if offset < 0 or offset + nbytes.int64 > t.sourceSize:
      raise packitFormat("Tar read range out of bounds")
    if t.sourceHandle != nil:
      t.sourceHandle.setPosition(int(offset))
      result = newSeq[byte](nbytes)
      var readTotal = 0
      while readTotal < nbytes:
        let m = t.sourceHandle.readData(addr result[readTotal], nbytes - readTotal)
        if m <= 0:
          raise packitIO("Unexpected end of tar file")
        inc readTotal, m
    else:
      result = readFileRange(t.sourcePath, offset, nbytes)

proc parseTar(t: var TarArchive) =
  var pos = 0'i64
  var pendingLongName = ""
  var pendingPax: PaxRecords
  var hasPendingPax = false
  let total = if t.sourceKind == tskBytes: int64(t.data.len) else: t.sourceSize
  while pos + int64(TarBlockSize) <= total:
    var header = t.readRange(pos, TarBlockSize)
    if allZero(header):
      break
    verifyHeaderChecksum(header, "offset " & $pos)
    let typeflag = char(header[156])
    if typeflag == 'L':
      # GNU long name: payload is the next entry's name.
      let size = parseOctal(header, 124, 12)
      if pos + int64(TarBlockSize) + int64(size) > total:
        raise packitFormat("Truncated GNU long-name tar header")
      var nameData = t.readRange(pos + int64(TarBlockSize), int(size))
      var z = nameData.len
      while z > 0 and nameData[z - 1] == 0'u8:
        dec z
      pendingLongName = fieldString(nameData, 0, z)
      pos += int64(TarBlockSize) + int64((size + 511'u64) div 512'u64) * int64(TarBlockSize)
      continue
    if typeflag == 'x' or typeflag == 'g':
      let size = parseOctal(header, 124, 12)
      if pos + int64(TarBlockSize) + int64(size) > total:
        raise packitFormat("Truncated pax tar header")
      let meta = t.readRange(pos + int64(TarBlockSize), int(size))
      let recs = parsePaxRecords(meta)
      if recs.path.len > 0 or recs.linkpath.len > 0 or recs.hasMtime or recs.hasSize:
        pendingPax = recs
        hasPendingPax = true
      pos += int64(TarBlockSize) + int64((size + 511'u64) div 512'u64) * int64(TarBlockSize)
      continue

    var rec = parseTarHeader(header)
    if pendingLongName.len > 0:
      let isDir = rec.info.kind == ekDirectory
      rec.info.name = pendingLongName.replace('\\', '/')
      if isDir and not rec.info.name.endsWith("/"):
        rec.info.name.add('/')
      pendingLongName = ""
    if hasPendingPax:
      let isDir = rec.info.kind == ekDirectory
      if pendingPax.path.len > 0:
        rec.info.name = pendingPax.path.replace('\\', '/')
        if isDir and not rec.info.name.endsWith("/"):
          rec.info.name.add('/')
      if pendingPax.linkpath.len > 0:
        rec.linkName = pendingPax.linkpath
        rec.info.linkTarget = pendingPax.linkpath
      if pendingPax.hasMtime:
        rec.info.modified = someTime(fromUnix(pendingPax.mtime))
      if pendingPax.hasSize:
        rec.info.size = pendingPax.size
        rec.info.compressedSize = pendingPax.size
      hasPendingPax = false
      pendingPax = PaxRecords()

    rec.dataOffset = uint64(pos + int64(TarBlockSize))
    var rawSize = if typeflag == '5': 0'u64 else: parseOctal(header, 124, 12)
    if typeflag != '5' and typeflag != 'S' and rec.info.size != rawSize:
      # pax `size=` (applied above) governs the payload extent.
      # Sparse ('S') payload extent is the stored size; the expanded
      # size lives in rec.info.size and is reconstructed on read.
      rawSize = rec.info.size
    if rec.dataOffset + rawSize > uint64(total):
      raise packitFormat("Tar entry extends beyond archive data: " & rec.info.name)
    t.entries.add(rec)
    pos += int64(TarBlockSize) + int64((rawSize + 511'u64) div 512'u64) * int64(TarBlockSize)

proc openTarBytes*(data: seq[byte];
                   opts: ExtractOptions = defaultExtractOptions()): TarArchive =
  ## Parse a tar archive from memory.
  result.sourceKind = tskBytes
  result.data = data
  result.sourceSize = int64(data.len)
  parseTar(result)

proc openTarFile*(path: string;
                  opts: ExtractOptions = defaultExtractOptions()): TarArchive =
  ## Parse a tar archive from disk (payloads are read lazily).
  let size = getFileSize(path)
  if size < 0:
    raise packitIO("Cannot open tar file: " & path)
  let s = newFileStream(path, fmRead)
  if s.isNil:
    raise packitIO("Cannot open tar file for reading: " & path)
  result.sourceKind = tskFile
  result.sourcePath = path
  result.sourceSize = size
  result.sourceHandle = s
  try:
    parseTar(result)
  except CatchableError:
    s.close()
    raise

proc close*(t: var TarArchive) =
  ## Close the backing file handle if this archive was opened from disk.
  if t.sourceHandle != nil:
    t.sourceHandle.close()
    t.sourceHandle = nil

proc entryCount*(t: TarArchive): int = t.entries.len

proc getEntries*(t: TarArchive): seq[EntryInfo] =
  result = newSeq[EntryInfo](t.entries.len)
  for i, e in t.entries:
    result[i] = e.info

proc findEntryIndex*(t: TarArchive; name: string): int =
  let target = name.replace('\\', '/')
  for i, e in t.entries:
    if e.info.name == target:
      return i
  -1

proc getEntry*(t: TarArchive; name: string): EntryInfo =
  let idx = t.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("Tar entry not found: " & name)
  t.entries[idx].info

proc readEntryData*(t: TarArchive; index: int): seq[byte] =
  ## Read an entry's payload by index.
  if index < 0 or index >= t.entries.len:
    raise packitFormat("Tar entry index out of range: " & $index)
  let rec = t.entries[index]
  if rec.info.kind == ekDirectory or rec.typeflag == '2' or rec.typeflag == '1':
    return @[]
  if rec.info.size > uint64(high(int)):
    raise packitLimit("Tar entry size exceeds platform limit: " & rec.info.name)
  if rec.typeflag == 'S' and rec.sparseMap.len > 0:
    # Expand: stored payload holds only the non-hole segments.
    const MaxSparseExpanded = 1'u64 shl 31
    if rec.info.size > MaxSparseExpanded:
      raise packitLimit("Sparse tar entry expands beyond limit: " & rec.info.name)
    result = newSeq[byte](int(rec.info.size))
    var storedPos = rec.dataOffset
    for (off, nb) in rec.sparseMap:
      if off > rec.info.size or nb > rec.info.size - off:
        raise packitFormat("Sparse segment beyond expanded size: " & rec.info.name)
      let seg = t.readRange(int64(storedPos), int(nb))
      copyMem(addr result[int(off)], unsafeAddr seg[0], int(nb))
      storedPos += nb
    return
  result = t.readRange(int64(rec.dataOffset), int(rec.info.size))

proc readEntryData*(t: TarArchive; name: string): seq[byte] =
  ## Read an entry's payload by name.
  let idx = t.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("Tar entry not found: " & name)
  readEntryData(t, idx)

proc extractAll*(t: TarArchive; destDir: string;
                 opts: ExtractOptions = defaultExtractOptions()) =
  ## Extract all tar entries into `destDir` with path-safety checks.
  createDir(destDir)
  for i, rec in t.entries:
    let outPath = safeOutputPath(destDir, rec.info.name, opts)
    if rec.info.kind == ekDirectory:
      createDir(outPath)
      if opts.preservePermissions:
        applyUnixPermissions(outPath, rec.mode)
      continue
    if rec.typeflag == '2' or rec.typeflag == '1':
      case opts.symlinkPolicy
      of spReject:
        raise packitUnsupported("Refusing to extract link entry: " & rec.info.name)
      of spSkip:
        continue
      of spCreate:
        let parent = parentDir(outPath)
        if parent.len > 0:
          createDir(parent)
        if not opts.overwrite and (fileExists(outPath) or symlinkExists(outPath)):
          raise packitIO("Refusing to overwrite existing path: " & outPath)
        try:
          if rec.typeflag == '2':
            safeSymlinkTarget(destDir, outPath, rec.linkName)
            createSymlink(rec.linkName, outPath)
          else:
            # Hardlink targets are relative to the archive root.
            safeSymlinkTarget(destDir, destDir / rec.info.name, rec.linkName)
            let src = destDir / rec.linkName.replace('\\', '/').replace('/', DirSep)
            createHardlink(src, outPath)
        except PackitError:
          raise
        except CatchableError:
          raise packitUnsupported("Cannot create link entry: " & rec.info.name)
        continue
    let parent = parentDir(outPath)
    if parent.len > 0:
      createDir(parent)
    if not opts.overwrite and fileExists(outPath):
      raise packitIO("Refusing to overwrite existing file: " & outPath)
    let data = readEntryData(t, i)
    writeFile(outPath, toString(data))
    if opts.preserveTimestamps and rec.info.modified.hasValue:
      try:
        setLastModificationTime(outPath, rec.info.modified.value)
      except CatchableError:
        discard
    if opts.preservePermissions:
      applyUnixPermissions(outPath, rec.mode)

# -----------------------------
# Writing
# -----------------------------

proc setField(target: var openArray[byte]; offset: int; value: string) =
  for i in 0 ..< min(value.len, target.len - offset):
    target[offset + i] = byte(value[i])

proc writeOctal(target: var openArray[byte]; offset, length: int; value: uint64) =
  ## Write an octal field: zero-padded digits followed by NUL.
  let digits = length - 1
  var v = value
  for k in countdown(digits - 1, 0):
    target[offset + k] = byte('0') + byte(v and 7'u64)
    v = v shr 3
  target[offset + digits] = 0'u8

proc toOct(value: uint64; digits: int): string =
  result = newString(digits)
  var v = value
  for k in countdown(digits - 1, 0):
    result[k] = char(ord('0') + int(v and 7'u64))
    v = v shr 3

proc buildHeader(name: string; kind: EntryKind; size: uint64; mtime: OptionTime;
                 mode: uint32; typeflag: char; linkName: string = ""): array[TarBlockSize, byte] =
  var (base, prefix) = (name, "")
  if name.len > TarNameLen:
    # Try splitting into ustar prefix/name at a slash.
    var split = -1
    for i in countdown(name.len - 1, 0):
      if name[i] == '/' and i <= TarPrefixLen and name.len - i - 1 <= TarNameLen:
        split = i
        break
    if split < 0:
      raise packitUnsupported("Tar entry name too long for ustar: " & name)
    prefix = name[0 ..< split]
    base = name[split + 1 .. ^1]
  if base.len > TarNameLen or prefix.len > TarPrefixLen:
    raise packitUnsupported("Tar entry name too long for ustar: " & name)

  result.setField(0, base)
  result.writeOctal(100, 8, uint64(mode and 0o7777'u32))
  result.writeOctal(108, 8, 0'u64) # uid
  result.writeOctal(116, 8, 0'u64) # gid
  result.writeOctal(124, 12, size)
  let mt = if mtime.hasValue: uint64(max(0'i64, mtime.value.toUnix)) else: 0'u64
  result.writeOctal(136, 12, mt)
  result.setField(148, "        ") # checksum placeholder (spaces)
  result[156] = byte(typeflag)
  result.setField(157, linkName)
  result.setField(257, TarMagic)
  result.setField(263, TarVersion)
  result.setField(345, prefix)

  let sum = headerChecksum(result)
  let checksum = toOct(sum, 6) & "\0 "
  result.setField(148, checksum)

proc writeTarData(w: TarWriter; p: pointer; n: int) =
  if n <= 0:
    return
  if w.xzActive:
    let bytes = cast[ptr UncheckedArray[byte]](p)
    w.xzWriter.write(bytes.toOpenArray(0, n - 1))
  else:
    w.stream.writeData(p, n)

proc writeTarBytes(w: TarWriter; data: openArray[byte]) =
  if data.len == 0:
    return
  if w.xzActive:
    w.xzWriter.write(data)
  else:
    w.stream.writeAllBytes(data)

proc padTarToBlock(w: TarWriter; size: uint64) =
  let rem = int(size mod uint64(TarBlockSize))
  if rem != 0:
    var zeros: array[TarBlockSize, byte]
    w.writeTarData(addr zeros[0], TarBlockSize - rem)

proc fitsUstar(name: string): bool =
  ## True when `name` fits the USTAR prefix(155)/name(100) split.
  if name.len <= TarNameLen:
    return true
  for i in countdown(name.len - 1, 0):
    if name[i] == '/' and i <= TarPrefixLen and name.len - i - 1 <= TarNameLen:
      return true
  false

proc writeGnuLongName(w: TarWriter; longName: string; typeflag: char) =
  ## Write a GNU long-name/link entry ('L' name, 'K' link target):
  ## header named "././@LongLink" followed by the value + NUL,
  ## padded to a block. The next real header carries a truncated
  ## form; readers that understand GNU long names use this value.
  let payloadLen = uint64(longName.len + 1) # value + NUL terminator
  let header = buildHeader("././@LongLink", ekFile, payloadLen, noneTime(), 0o644'u32, typeflag)
  w.writeTarData(unsafeAddr header[0], TarBlockSize)
  w.writeTarBytes(longName.toOpenArrayByte(0, longName.len - 1))
  var nul: array[1, byte]
  w.writeTarData(addr nul[0], 1)
  w.padTarToBlock(payloadLen)

proc paxRecord(key, value: string): string =
  ## One pax record: `<len> <key>=<value>\n` where len includes itself.
  let body = key & "=" & value & "\n"
  var digits = 1
  while true:
    let totalLen = digits + 1 + body.len # digits + space + body
    var d = 0
    var v = totalLen
    while v > 0:
      inc d
      v = v div 10
    if d == digits:
      return $totalLen & " " & body
    digits = d

proc writePaxHeader(w: TarWriter; records: openArray[(string, string)]) =
  ## Write a pax extended header ('x') with the given records.
  var payload = ""
  for (k, v) in records:
    payload.add(paxRecord(k, v))
  let header = buildHeader("PaxHeaders.0/" & "pax_header", ekFile,
                           uint64(payload.len), noneTime(), 0o644'u32, 'x')
  w.writeTarData(unsafeAddr header[0], TarBlockSize)
  w.writeTarBytes(payload.toOpenArrayByte(0, payload.len - 1))
  w.padTarToBlock(uint64(payload.len))

proc ensureOpen(w: TarWriter) =
  if w.isNil:
    raise packitIO("Tar writer is nil")
  if w.closed:
    raise packitIO("Tar writer is already closed")

proc newTarWriter*(stream: Stream; ownsStream: bool = false;
                   path: string = ""): TarWriter =
  ## Create a tar writer targeting an open stream.
  if stream.isNil:
    raise packitIO("Tar writer stream is nil")
  TarWriter(stream: stream, ownsStream: ownsStream, path: path, closed: false,
            gzipPath: "", gzipLevel: 6, xzPath: "",
            xzOpts: defaultXzOptions(), xzActive: false)

proc newTarFileWriter*(path: string): TarWriter =
  ## Create a tar writer that writes to `path`.
  let s = newFileStream(path, fmWrite)
  if s.isNil:
    raise packitIO("Cannot open tar file for writing: " & path)
  newTarWriter(s, ownsStream = true, path = path)

proc addEntry*(w: TarWriter; name: string; data: openArray[byte];
               modified: OptionTime = noneTime(); mode: uint32 = 0o644'u32) =
  ## Add a regular file entry.
  ensureOpen(w)
  let normalized = normalizeEntryName(name)
  if isDirName(normalized):
    raise packitFormat("Tar file entry cannot end with '/': " & name)
  var headerName = normalized
  if not fitsUstar(normalized):
    w.writePaxHeader([("path", normalized)])
    headerName = normalized[0 ..< TarNameLen]
  let header = buildHeader(headerName, ekFile, uint64(data.len), modified, mode, '0')
  w.writeTarData(unsafeAddr header[0], TarBlockSize)
  w.writeTarBytes(data)
  w.padTarToBlock(uint64(data.len))

proc findSparseSegments(data: openArray[byte]; minHole: int = TarBlockSize): seq[tuple[offset: uint64, numBytes: uint64]] =
  ## Non-zero segments of `data`, treating zero runs >= `minHole` as holes.
  result = @[]
  var i = 0
  var segStart = -1
  var segEnd = 0
  while i <= data.len:
    let isZero = i < data.len and data[i] == 0'u8
    if not isZero:
      if segStart < 0:
        segStart = i
      segEnd = min(data.len, i + 1)
      inc i
      continue
    # Consume a zero run.
    var j = i
    while j < data.len and data[j] == 0'u8:
      inc j
    let runLen = j - i
    if runLen >= minHole:
      if segStart >= 0 and segEnd > segStart:
        result.add((uint64(segStart), uint64(segEnd - segStart)))
      segStart = -1
      segEnd = j
    else:
      if segStart < 0:
        segStart = i
      segEnd = j
    i = j
  if segStart >= 0 and segEnd > segStart:
    result.add((uint64(segStart), uint64(segEnd - segStart)))

proc addSparseEntry*(w: TarWriter; name: string; data: openArray[byte];
                     modified: OptionTime = noneTime(); mode: uint32 = 0o644'u32) =
  ## Add a regular file as a GNU sparse entry ('S').
  ##
  ## Zero runs of at least one block (512 B) become holes; the stored
  ## payload holds only non-hole segments. The GNU old-sparse map fits
  ## 4 segments in-header — more segments raise `PackitUnsupportedError`
  ## (use `addEntry` for dense data). An all-zero input yields an empty
  ## map with stored size 0 and real size = data length. Verified
  ## against GNU tar (`tar -tvf`) and our own reader.
  ensureOpen(w)
  let normalized = normalizeEntryName(name)
  if isDirName(normalized):
    raise packitFormat("Tar sparse entry cannot end with '/': " & name)
  var segments = findSparseSegments(data)
  # Merge interior holes that are not block-multiples into the
  # preceding segment (storing its zeros), as GNU tar does
  # effectively: only block-multiple holes remain holes. Leading
  # and trailing holes must already be block-multiples.
  if segments.len > 0:
    var merged: seq[tuple[offset: uint64, numBytes: uint64]] = @[]
    var cur = segments[0]
    for k in 1 ..< segments.len:
      let hole = segments[k].offset - (cur.offset + cur.numBytes)
      if hole mod 512'u64 == 0'u64:
        merged.add(cur)
        cur = segments[k]
      else:
        cur.numBytes = segments[k].offset + segments[k].numBytes - cur.offset
    merged.add(cur)
    segments = merged
  var aligned = true
  var cursor: uint64 = 0
  for s in segments:
    if s.offset < cursor or (s.offset - cursor) mod 512'u64 != 0'u64:
      aligned = false
      break
    cursor = s.offset + s.numBytes
  if cursor < uint64(data.len) and
     (uint64(data.len) - cursor) mod 512'u64 != 0'u64:
    aligned = false
  if not aligned or segments.len == 0:
    # All-zero or unaligned segments: regular entry, as GNU tar does.
    w.addEntry(name, data, modified, mode)
    return
  if segments.len > 4:
    raise packitUnsupported("Sparse entry needs " & $segments.len &
      " segments (max 4 in-header); use addEntry instead: " & name)
  var storedSize: uint64 = 0
  for s in segments:
    storedSize += s.numBytes
  var headerName = normalized
  if not fitsUstar(normalized):
    w.writePaxHeader([("path", normalized)])
    headerName = normalized[0 ..< TarNameLen]
  var header = buildHeader(headerName, ekFile, storedSize, modified, mode, 'S')
  # GNU sparse requires the GNU magic ("ustar " + version " \0"), not
  # POSIX ustar; GNU tar ignores the sparse map otherwise.
  header.setField(257, "ustar ")
  header.setField(263, " \0")
  # Sparse map at 386: (offset, numbytes) octal pairs; real size at 483.
  var p = 386
  for s in segments:
    header.writeOctal(p, 12, s.offset)
    header.writeOctal(p + 12, 12, s.numBytes)
    p += 24
  header.writeOctal(483, 12, uint64(data.len))
  # Recompute checksum after map injection.
  header.setField(148, "        ")
  let sum = headerChecksum(header)
  header.setField(148, toOct(sum, 6) & "\0 ")
  w.writeTarData(unsafeAddr header[0], TarBlockSize)
  for s in segments:
    w.writeTarBytes(data.toOpenArray(int(s.offset), int(s.offset + s.numBytes) - 1))
  w.padTarToBlock(storedSize)

proc addDir*(w: TarWriter; name: string; modified: OptionTime = noneTime();
             mode: uint32 = 0o755'u32) =
  ## Add a directory entry.
  ensureOpen(w)
  var normalized = normalizeEntryName(name)
  if not normalized.endsWith("/"):
    normalized.add('/')
  var headerName = normalized
  if not fitsUstar(normalized):
    w.writePaxHeader([("path", normalized)])
    headerName = normalized[0 ..< TarNameLen]
  let header = buildHeader(headerName, ekDirectory, 0'u64, modified, mode, '5')
  w.writeTarData(unsafeAddr header[0], TarBlockSize)

proc addSymlink*(w: TarWriter; name, target: string;
                 modified: OptionTime = noneTime();
                 mode: uint32 = 0o777'u32) =
  ## Add a symbolic link entry pointing at `target`.
  ensureOpen(w)
  let normalized = normalizeEntryName(name)
  if target.len == 0:
    raise packitFormat("Symlink target cannot be empty")
  var headerName = normalized
  var headerTarget = target
  var paxRecs: seq[(string, string)] = @[]
  if not fitsUstar(normalized):
    paxRecs.add(("path", normalized))
    headerName = normalized[0 ..< TarNameLen]
  if target.len > TarLinkLen:
    paxRecs.add(("linkpath", target))
    headerTarget = target[0 ..< TarLinkLen]
  if paxRecs.len > 0:
    w.writePaxHeader(paxRecs)
  let header = buildHeader(headerName, ekFile, 0'u64, modified, mode, '2', headerTarget)
  w.writeTarData(unsafeAddr header[0], TarBlockSize)

proc addFile*(w: TarWriter; srcPath: string; archiveName: string = "") =
  ## Add a file from disk.
  ensureOpen(w)
  let data = readFile(srcPath)
  var mtime = noneTime()
  try:
    mtime = someTime(getLastModificationTime(srcPath))
  except CatchableError:
    discard
  let name = if archiveName.len > 0: archiveName else: extractFilename(srcPath)
  if data.len == 0:
    w.addEntry(name, [], mtime)
  else:
    w.addEntry(name, data.toOpenArrayByte(0, data.len - 1), mtime)

proc addEntryFromStream*(w: TarWriter; name: string; src: Stream; size: uint64;
                         modified: OptionTime = noneTime(); mode: uint32 = 0o644'u32) =
  ## Add a regular file entry by copying exactly `size` bytes from `src`.
  ##
  ## The payload is streamed in chunks (no whole-buffer copy). The caller must
  ## provide the exact size up front because tar headers store it.
  ensureOpen(w)
  if src.isNil:
    raise packitIO("Source stream is nil")
  let normalized = normalizeEntryName(name)
  if isDirName(normalized):
    raise packitFormat("Tar file entry cannot end with '/': " & name)

  var headerName = normalized
  var paxRecs: seq[(string, string)] = @[]
  if not fitsUstar(normalized):
    paxRecs.add(("path", normalized))
    headerName = normalized[0 ..< TarNameLen]
  if paxRecs.len > 0:
    w.writePaxHeader(paxRecs)
  let header = buildHeader(headerName, ekFile, size, modified, mode, '0')
  w.writeTarData(unsafeAddr header[0], TarBlockSize)

  var remaining = size
  var buf {.noinit.}: array[64 * 1024, byte]
  while remaining > 0'u64:
    let want = int(min(remaining, uint64(buf.len)))
    let got = src.readData(addr buf[0], want)
    if got <= 0:
      raise packitIO("Unexpected end of source stream while adding tar entry: " & normalized)
    w.writeTarData(addr buf[0], got)
    remaining -= uint64(got)
  w.padTarToBlock(size)

proc newTarGzFileWriter*(path: string; level: int = 6): TarWriter =
  ## Create a writer that stores a gzip-compressed tar archive at `path`.
  ##
  ## The tar stream is built in memory and gzipped when `close` is called.
  result = newTarWriter(newStringStream(), ownsStream = true, path = path)
  result.gzipPath = path
  result.gzipLevel = level

proc newTarXzFileWriter*(path: string; opts: XzOptions): TarWriter =
  ## Create a streaming writer that stores an XZ-compressed tar archive at
  ## `path`.
  ##
  ## Tar headers and padded payloads are fed incrementally into the XZ stream
  ## encoder, so memory use is bounded by the XZ encoder state instead of the
  ## whole tar archive. ``close`` adds the end-of-archive blocks and writes
  ## the XZ index/footer. Parallel ``workers`` for this push-style writer are
  ## not used (the sequential XZ streaming encoder emits the same bytes).
  let s = newFileStream(path, fmWrite)
  if s.isNil:
    raise packitIO("Cannot open tar.xz file for writing: " & path)
  try:
    let xzWriter = initXzStreamWriter(s, opts)
    result = newTarWriter(s, ownsStream = true, path = path)
    result.xzPath = path
    result.xzOpts = opts
    result.xzActive = true
    result.xzWriter = xzWriter
  except CatchableError:
    s.close()
    if fileExists(path):
      try:
        removeFile(path)
      except CatchableError:
        discard
    raise

proc newTarXzFileWriter*(path: string; level: int = 6): TarWriter =
  ## Create a writer that stores an XZ-compressed tar archive at `path`
  ## using the default XZ options with the given compression `level`.
  var opts = defaultXzOptions()
  opts.level = level
  newTarXzFileWriter(path, opts)

proc close*(w: TarWriter) =
  ## Finalize the tar archive (two zero blocks) and close owned resources.
  ensureOpen(w)
  try:
    var zeros: array[TarBlockSize * 2, byte]
    w.writeTarData(addr zeros[0], zeros.len)
    if w.xzActive:
      w.xzWriter.finish()
    w.stream.flush()
    if w.gzipPath.len > 0:
      # tar.gz writer: the stream holds the raw tar bytes.
      w.stream.setPosition(0)
      let raw = w.stream.readAll()
      let compressed =
        if raw.len == 0: gzipCompress([])
        else: gzipCompress(raw.toOpenArrayByte(0, raw.len - 1), CompressionLevel(w.gzipLevel))
      writeFile(w.gzipPath, toString(compressed))
  finally:
    if w.ownsStream:
      w.stream.close()
    w.closed = true

proc openTarGzBytes*(data: openArray[byte];
                     opts: ExtractOptions = defaultExtractOptions()): TarArchive =
  ## Decompress a gzip-wrapped tar archive from memory.
  let raw = gzipDecompress(data)
  openTarBytes(raw, opts)

proc openTarGzFile*(path: string;
                    opts: ExtractOptions = defaultExtractOptions()): TarArchive =
  ## Decompress a gzip-wrapped tar archive from disk.
  let raw = gzipDecompress(readFileBytes(path))
  openTarBytes(raw, opts)

proc openTarXzBytes*(data: openArray[byte];
                     opts: XzDecodeOptions = defaultXzDecodeOptions()): TarArchive =
  ## Decompress an XZ-wrapped tar archive from memory.
  openTarBytes(xzDecompress(data, opts))

proc openTarXzBytes*(data: openArray[byte]; opts: ExtractOptions): TarArchive =
  ## Decompress an XZ-wrapped tar archive from memory (default XZ options).
  openTarBytes(xzDecompress(data), opts)

proc openTarXzFile*(path: string;
                    opts: XzDecodeOptions = defaultXzDecodeOptions()): TarArchive =
  ## Decompress an XZ-wrapped tar archive from disk.
  openTarBytes(xzDecompress(readFileBytes(path), opts))

proc openTarXzFile*(path: string; opts: ExtractOptions): TarArchive =
  ## Decompress an XZ-wrapped tar archive from disk (default XZ options).
  openTarBytes(xzDecompress(readFileBytes(path)), opts)
