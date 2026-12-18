## ZIP archive range access and on-demand file opening.
##
## Handles lazy file-backed reads: EOCD + central directory at open time,
## payload ranges read on demand.

import std/os
import std/streams
import std/strutils
import std/tables
import std/memfiles
import ../types
import ../errors
import ../io
import ../cp437
import ./zip_format
import ./zip_central
import ./zip_crypto
when defined(packitAes):
  import ./zip_aes
export zip_central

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

proc archiveSize*(z: ZipArchive): int64 =
  case z.sourceKind
  of zskBytes: z.data.len.int64
  of zskFile: z.sourceSize

proc readArchiveRange*(z: ZipArchive; offset: int64; nbytes: int): seq[byte]

proc archiveRangePtr*(z: ZipArchive; offset: int64; nbytes: int): tuple[ptrArg: ptr byte, len: int, owned: bool] =
  ## Zero-copy view of `[offset, offset+nbytes)` when the archive is
  ## memory-backed or mmap-backed.
  ##
  ## Returns `(ptr, len, true)` for a borrowed view the caller must
  ## not free (valid while `z` lives), or `(nil, 0, false)` when no
  ## contiguous mapping exists (plain file handle without mmap) —
  ## callers then fall back to `readArchiveRange` (one copy).
  if nbytes < 0:
    raise packitFormat("Invalid read range length")
  if nbytes == 0:
    return (nil, 0, true)
  case z.sourceKind
  of zskBytes:
    let off = int(offset)
    if off < 0 or off + nbytes > z.data.len:
      raise packitFormat("Archive read range out of bounds")
    (cast[ptr byte](unsafeAddr z.data[off]), nbytes, true)
  of zskFile:
    if offset < 0 or offset + nbytes.int64 > z.sourceSize:
      raise packitFormat("Archive read range out of bounds")
    if z.sourceMapped:
      (cast[ptr byte](cast[uint](z.sourceMap.mem) + uint(offset)), nbytes, true)
    else:
      (nil, 0, false)

proc archivePayloadView*(z: ZipArchive; offset: int64; nbytes: int): tuple[data: seq[byte], borrowed: ptr byte, borrowedLen: int] =
  ## Payload bytes for `[offset, offset+nbytes)`.
  ##
  ## When a zero-copy view exists, returns `(empty, ptr, len)` with
  ## `borrowed != nil`: the caller must consume synchronously while
  ## `z` lives and must not free it. Otherwise returns
  ## `(copy, nil, 0)` owning the bytes.
  let (ptrArg, n, borrowed) = z.archiveRangePtr(offset, nbytes)
  if borrowed and n > 0:
    (@[], ptrArg, n)
  elif borrowed:
    (@[], nil, 0)
  else:
    (z.readArchiveRange(offset, nbytes), nil, 0)

proc readArchiveRange*(z: ZipArchive; offset: int64; nbytes: int): seq[byte] =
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
  if z.sourceMapped:
    z.sourceMap.close()
    z.sourceMapped = false
  if z.sourceHandle != nil:
    z.sourceHandle.close()
    z.sourceHandle = nil

proc readArchiveU32LE*(z: ZipArchive; offset: int64): uint32 =
  let b = z.readArchiveRange(offset, 4)
  uint32(b[0]) or (uint32(b[1]) shl 8) or (uint32(b[2]) shl 16) or (uint32(b[3]) shl 24)

proc readLocalPayloadRangeEx*(z: ZipArchive; rec: ZipEntryRecord): (int64, int, byte) =
  ## Return (offset, length, checkByte) of the compressed payload.
  ##
  ## `checkByte` is the ZipCrypto password-verification byte: the high
  ## byte of the local DOS time when a data descriptor is used, else
  ## the high byte of the entry CRC32. It is only meaningful for
  ## encrypted entries.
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
  let dosTime = r.readU16LE() # mtime (check byte for ZipCrypto + DD)
  discard r.readU16LE() # mdate
  let localCrc = r.readU32LE() # crc
  let compSizeLocal = r.readU32LE()
  let uncompSizeLocal = r.readU32LE()
  let nameLen = int(r.readU16LE())
  let extraLen = int(r.readU16LE())
  let dataOffset = off + 30 + int64(nameLen) + int64(extraLen)
  if dataOffset > size:
    raise packitFormat("Local header extends beyond archive data for entry: " & rec.info.name)

  # NOTE: no password check here. This proc only resolves the raw
  # range; the password requirement belongs to decryptEntryPayload.
  # Raw-copy paths (readEntryRaw/copyEntriesTo) must work on
  # encrypted entries without a password, copying ciphertext as-is.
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
  let checkByte =
    if hasDataDescriptor: byte((dosTime shr 8) and 0xff'u16)
    else: byte((rec.info.crc32 shr 24) and 0xff'u32)
  discard localCrc
  (dataOffset, compSizeInt, checkByte)

proc readLocalPayloadRange*(z: ZipArchive; rec: ZipEntryRecord): (int64, int) =
  ## Return (offset, length) of compressed payload within archive.
  let (off, len, _) = z.readLocalPayloadRangeEx(rec)
  (off, len)

proc codecOptionsForEntry*(z: ZipArchive; rec: ZipEntryRecord): CodecOptions =
  ## Codec options carrying the per-entry and compression-ratio limits.
  result = defaultCodecOptions()
  result.expectedSize = rec.info.size
  if z.opts.maxEntryDecompressed > 0'u64:
    result.maxDecompressedSize = z.opts.maxEntryDecompressed
  # Ratio guard (only when compressed size > 0).
  if z.opts.maxCompressionRatio > 0'u32 and rec.info.compressedSize > 0'u64:
    let ratio = uint64(z.opts.maxCompressionRatio)
    let maxByRatio =
      if rec.info.compressedSize > high(uint64) div ratio: high(uint64)
      else: rec.info.compressedSize * ratio
    if result.maxDecompressedSize == 0'u64 or maxByRatio < result.maxDecompressedSize:
      result.maxDecompressedSize = maxByRatio

proc decryptEntryPayload*(z: ZipArchive; rec: ZipEntryRecord;
                          payload: openArray[byte]; checkByte: byte): seq[byte] =
  ## Return the plaintext compressed payload for `rec`.
  ##
  ## Plain entries are returned unchanged. ZipCrypto entries are
  ## decrypted with `z.opts.password` (wrong password raises
  ## `PackitAuthError`). WinZip AES entries (method 99) go through
  ## the AES backend when compiled in. `ignoreEncryptionFlag`
  ## archives are treated as plain.
  if z.opts.ignoreEncryptionFlag or (rec.flags and FlagEncrypted) == 0'u16:
    if payload.len == 0: return @[]
    result = newSeq[byte](payload.len)
    copyMem(addr result[0], unsafeAddr payload[0], payload.len)
    return
  if rec.methodId == ZipMethodAes:
    when defined(packitAes):
      return decryptAesWinZip(z.opts.password, rec, payload)
    else:
      raise packitUnsupported("WinZip AES entries require -d:packitAes: " & rec.info.name)
  if z.opts.password.len == 0:
    raise packitUnsupported("Encrypted ZIP entries require a password: " & rec.info.name)
  try:
    result = decryptZipCrypto(z.opts.password.toOpenArrayByte(0, z.opts.password.len - 1),
                              payload, checkByte)
  except PackitChecksumError:
    raise packitAuth("Incorrect password for encrypted ZIP entry: " & rec.info.name)

proc effectiveCodec*(rec: ZipEntryRecord): CodecKind =
  ## Codec to decompress `rec` with, after decryption.
  ##
  ## WinZip AES entries store method 99; the real codec is in the
  ## 0x9901 extra field. All other entries use the central-directory
  ## codec (which for AES written by packit is already the real one).
  if rec.methodId == ZipMethodAes:
    when defined(packitAes):
      let (_, realMethod) = parseAesExtra(rec.extra)
      return codecKindFromMethod(realMethod)
    else:
      return ccUnknown
  rec.info.codec

proc decompressEntryPayload*(z: ZipArchive; rec: ZipEntryRecord; payload: openArray[byte]): seq[byte] =
  let codec = makeCodec(effectiveCodec(rec))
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
  var arc = ZipArchive(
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
  # Zero-copy payload access via mmap when available; any failure
  # (empty file, unsupported platform) keeps the stream-handle path.
  if fileSize > 0:
    try:
      # `open` already maps the whole file; a second `mapMem` view would
      # never be unmapped and would keep the file locked on Windows.
      var mf = memfiles.open(path, fmRead)
      if not mf.mem.isNil:
        arc.sourceMap = mf
        arc.sourceMapped = true
      else:
        mf.close()
    except CatchableError:
      discard
  arc

proc openZipFile*(path: string; opts: ZipReadOptions = defaultZipReadOptions()): ZipArchive =
  ## Read and parse a ZIP archive from disk.
  ## Fast path: reads EOCD + central directory only; payloads read on demand.
  ## Falls back to full in-memory parse for malformed/odd archives.
  try:
    result = openZipFileFast(path, opts)
  except PackitError, OSError, IOError:
    let data = readFileBytes(path)
    result = openZipBytes(data, opts)

