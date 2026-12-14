## Streaming ZIP entry writer.
##
## Writes an entry without knowing its size up front by setting the data
## descriptor flag. The local header stores zeroed CRC/sizes; the real values
## are written in a data descriptor after the payload and in the central
## directory.
##
## Store entries are copied through. Deflate entries produced by the
## pure-Nim backend (level > 0) are compressed incrementally with
## bounded memory (32 KiB window). Other deflate backends, which do not
## expose an incremental API yet, fall back to buffering until
## `finishEntry`.

import std/streams
import std/sysrand
import ../types
import ../errors
import ../io
import ../codecs/codec_base
import ../codecs/deflate as deflate_codec
import ./zip_format
import ./zip_writer
import ./zip_crypto
when defined(packitAes):
  import ./zip_aes

type
  ZipEntryWriter* = ref object
    ## Handle for an in-progress streaming entry.
    w: ZipWriter
    name: string
    methodId: uint16
    flags: uint16
    versionNeeded: uint16
    localOffset: uint64
    crcState: uint32
    uncompressedSize*: uint64
    compressedSize*: uint64
    comment: string
    modified: OptionTime
    unixMode: uint32
    codec: Codec
    cOpts: CodecOptions
    buffer: seq[byte]
    deflater: deflate_codec.DeflateCompressor
    streamingDeflate: bool
    zipCrypto: bool
    cryptoKeys: ZipCryptoKeys
    aesActive: bool
    finished: bool
    when defined(packitAes):
      aesWriter: AesStreamWriter

proc streamingDeflateActive(e: ZipEntryWriter): bool {.inline.} =
  ## True when this entry streams through the incremental compressor.
  e.streamingDeflate

proc writeDataDescriptor(s: Stream; crc: uint32; comp, uncomp: uint64) =
  let zip64 = comp >= uint64(Zip64Sentinel32) or uncomp >= uint64(Zip64Sentinel32)
  var d = initByteWriter(if zip64: 24 else: 16)
  d.writeU32LE(SigDataDescriptor)
  d.writeU32LE(crc)
  if zip64:
    d.writeU64LE(comp)
    d.writeU64LE(uncomp)
  else:
    d.writeU32LE(uint32(comp))
    d.writeU32LE(uint32(uncomp))
  s.writeAllBytes(d.data)

proc startEntry*(w: ZipWriter; name: string;
                 compression: CodecKind = w.opts.compression;
                 level: CompressionLevel = w.opts.level;
                 modified: OptionTime = noneTime();
                 comment: string = "";
                 unixMode: uint32 = 0'u32): ZipEntryWriter =
  ## Begin streaming a new file entry. Call `writeEntry`/`write` for each
  ## chunk and `finishEntry` once done.
  ensureOpen(w)
  let normalized = normalizeZipName(name)
  if isDirName(normalized):
    raise packitFormat("Streaming entry cannot be a directory name: " & name)
  if w.hasEntryName(normalized):
    raise packitFormat("Duplicate ZIP entry name: " & normalized)

  let methodId = methodFromCodec(compression)
  let versionNeeded =
    if compression == ccDeflate: ZipVersionDefault else: ZipVersionStore
  let (dosTime, dosDate) =
    if modified.hasValue: toDosDateTime(modified.value) else: defaultDosDateTime()
  # CRC/sizes are unknown now; the data descriptor carries the real values.
  let useZipCrypto = w.opts.encryption == encZipCrypto
  if useZipCrypto and w.opts.password.len == 0:
    raise packitUnsupported("ZipCrypto encryption requires a non-empty password")
  let useAes = w.opts.encryption == encAes
  if useAes:
    when not defined(packitAes):
      raise packitUnsupported("WinZip AES encryption requires -d:packitAes")
  var flags = FlagUtf8 or FlagDataDescriptor
  if useZipCrypto or useAes:
    flags = flags or FlagEncrypted
  let localOffset = uint64(w.stream.getPosition())

  var aesLocalExtra: seq[byte] = @[]
  var aesHeaderSent: seq[byte] = @[]
  when defined(packitAes):
    var aesState: AesStreamWriter
  var aesMethodId = methodId
  when defined(packitAes):
    if useAes:
      let started = initAesStreamWriter(w.opts.password, methodId)
      aesState = started.writer
      aesHeaderSent = started.header
      aesLocalExtra = aesState.extra
      aesMethodId = ZipMethodAes
  writeLocalHeader(w.stream, normalized, flags, aesMethodId, dosTime, dosDate,
                   0'u32, 0'u64, 0'u64, versionNeeded, aesLocalExtra)

  var cOpts = defaultCodecOptions()
  cOpts.level = level

  let codec = makeCodec(compression)
  # The pure-Nim deflate backend compresses incrementally; other
  # backends (e.g. zippy) and level 0 keep the buffered path.
  let useStreaming =
    compression == ccDeflate and
    codec of deflate_codec.DeflateCodec and
    clampDeflateLevel(level) > 0

  w.inEntry = true
  result = ZipEntryWriter(
    w: w,
    name: normalized,
    methodId: methodId,
    flags: flags,
    versionNeeded: versionNeeded,
    localOffset: localOffset,
    crcState: crc32Init(),
    uncompressedSize: 0'u64,
    compressedSize: 0'u64,
    comment: comment,
    modified: modified,
    unixMode: unixMode,
    codec: codec,
    cOpts: cOpts,
    buffer: @[],
    streamingDeflate: useStreaming,
    zipCrypto: useZipCrypto,
    aesActive: useAes,
    finished: false
  )
  if useStreaming:
    result.deflater = deflate_codec.initDeflateCompressor(
      clampDeflateLevel(level))
  if useZipCrypto:
    result.cryptoKeys = initZipCryptoKeys(
      w.opts.password.toOpenArrayByte(0, w.opts.password.len - 1))
    var header = urandom(ZipCryptoHeaderSize)
    if header.len != ZipCryptoHeaderSize:
      raise packitIO("Failed to generate ZipCrypto header randomness")
    # Data-descriptor entries verify against the DOS time high byte.
    header[ZipCryptoHeaderSize - 1] = byte((dosTime shr 8) and 0xff'u16)
    let encHeader = result.cryptoKeys.encrypt(header)
    w.stream.writeAllBytes(encHeader)
    result.compressedSize = uint64(encHeader.len)
  when defined(packitAes):
    if useAes:
      result.aesWriter = aesState
  if useAes:
    w.stream.writeAllBytes(aesHeaderSent)
    result.compressedSize = uint64(aesHeaderSent.len)

proc writeEntry*(e: ZipEntryWriter; data: openArray[byte]) =
  ## Append a chunk of uncompressed data to the streaming entry.
  if e.isNil:
    raise packitIO("ZIP entry writer is nil")
  if e.finished:
    raise packitIO("ZIP entry is already finished")
  if data.len == 0:
    return
  e.crcState = crc32Feed(e.crcState, data)
  inc e.uncompressedSize, uint64(data.len)
  if e.methodId == ZipMethodStore:
    if e.aesActive:
      when defined(packitAes):
        let enc = e.aesWriter.writeAesStream(data)
        e.w.stream.writeAllBytes(enc)
        inc e.compressedSize, uint64(enc.len)
      else:
        discard
    elif e.zipCrypto:
      let enc = e.cryptoKeys.encrypt(data)
      e.w.stream.writeAllBytes(enc)
      inc e.compressedSize, uint64(enc.len)
    else:
      e.w.stream.writeAllBytes(data)
      inc e.compressedSize, uint64(data.len)
  elif e.streamingDeflateActive():
    var compressed = e.deflater.compress(data)
    if e.aesActive and compressed.len > 0:
      when defined(packitAes):
        compressed = e.aesWriter.writeAesStream(compressed)
    elif e.zipCrypto and compressed.len > 0:
      compressed = e.cryptoKeys.encrypt(compressed)
    if compressed.len > 0:
      e.w.stream.writeAllBytes(compressed)
    inc e.compressedSize, uint64(compressed.len)
  else:
    # Non-incremental deflate backend (or level 0): buffer until finishEntry.
    e.buffer.add(data)

proc writeEntry*(e: ZipEntryWriter; data: string) =
  ## Append a string chunk to the streaming entry.
  if data.len == 0:
    return
  e.writeEntry(data.toOpenArrayByte(0, data.len - 1))

proc finishEntry*(e: ZipEntryWriter): uint64 =
  ## Finalize the streaming entry (payload + data descriptor + central dir
  ## record). Returns the number of uncompressed bytes written.
  if e.isNil:
    raise packitIO("ZIP entry writer is nil")
  if e.finished:
    raise packitIO("ZIP entry is already finished")

  let crc = crc32Finish(e.crcState)
  if e.methodId != ZipMethodStore:
    if e.streamingDeflateActive():
      var tail = e.deflater.finish()
      if e.aesActive and tail.len > 0:
        when defined(packitAes):
          tail = e.aesWriter.writeAesStream(tail)
      elif e.zipCrypto and tail.len > 0:
        tail = e.cryptoKeys.encrypt(tail)
      if tail.len > 0:
        e.w.stream.writeAllBytes(tail)
      inc e.compressedSize, uint64(tail.len)
    else:
      var compressed = e.codec.compress(e.buffer, e.cOpts)
      if e.aesActive and compressed.len > 0:
        when defined(packitAes):
          compressed = e.aesWriter.writeAesStream(compressed)
      elif e.zipCrypto and compressed.len > 0:
        compressed = e.cryptoKeys.encrypt(compressed)
      if compressed.len > 0:
        e.w.stream.writeAllBytes(compressed)
      inc e.compressedSize, uint64(compressed.len)

  if e.aesActive:
    when defined(packitAes):
      let mac = e.aesWriter.finishAesStream()
      e.w.stream.writeAllBytes(mac.toOpenArray(0, mac.len - 1))
      inc e.compressedSize, uint64(mac.len)

  writeDataDescriptor(e.w.stream, crc, e.compressedSize, e.uncompressedSize)

  var versionNeeded = e.versionNeeded
  var centralExtra: seq[byte] = @[]
  if e.aesActive:
    when defined(packitAes):
      centralExtra.add(e.aesWriter.extra)
  if needsZip64(e.uncompressedSize, e.compressedSize, e.localOffset):
    versionNeeded = ZipVersionZip64
    centralExtra = buildZip64Extra(e.uncompressedSize, e.compressedSize,
                                   e.localOffset, includeOffset = true)

  e.w.entries.add(ZipEntryRecord(
    info: EntryInfo(
      name: e.name,
      kind: ekFile,
      size: e.uncompressedSize,
      compressedSize: e.compressedSize,
      crc32: crc,
      modified: if e.modified.hasValue: e.modified else: noneTime(),
      codec: (when defined(packitAes):
                (if e.aesActive: codecKindFromMethod(e.aesWriter.realMethod())
                 else: codecKindFromMethod(e.methodId))
              else:
                codecKindFromMethod(e.methodId)),
      comment: e.comment,
      unixMode: e.unixMode
    ),
    methodId: (if e.aesActive: ZipMethodAes else: e.methodId),
    flags: e.flags,
    versionNeeded: versionNeeded,
    localHeaderOffset: e.localOffset,
    externalAttrs: (e.unixMode and 0xffff'u32) shl 16,
    extra: centralExtra
  ))

  e.finished = true
  e.w.inEntry = false
  result = e.uncompressedSize

proc abortEntry*(e: ZipEntryWriter) =
  ## Abandon an in-progress entry. The archive is left inconsistent; callers
  ## should stop writing and discard it.
  if e.isNil or e.finished:
    return
  e.finished = true
  e.w.inEntry = false

proc addEntryFromStream*(w: ZipWriter; name: string; src: Stream; size: uint64;
                         modified: OptionTime = noneTime();
                         comment: string = ""; compression: CodecKind = ccStore;
                         level: CompressionLevel = w.opts.level) =
  ## Add an entry by reading exactly `size` bytes from `src`.
  ##
  ## Works on non-seekable output streams thanks to the data descriptor.
  ## Store entries are copied in chunks; pure-Nim deflate entries are
  ## compressed incrementally, other deflate backends buffer internally.
  if src.isNil:
    raise packitIO("Source stream is nil")
  let e = w.startEntry(name, compression = compression, level = level,
                       modified = modified, comment = comment)
  try:
    var remaining = size
    var buf {.noinit.}: array[64 * 1024, byte]
    while remaining > 0'u64:
      let want = int(min(remaining, uint64(buf.len)))
      let got = src.readData(addr buf[0], want)
      if got <= 0:
        raise packitIO("Unexpected end of source stream while adding ZIP entry: " & e.name)
      e.writeEntry(buf.toOpenArray(0, got - 1))
      remaining -= uint64(got)
    discard e.finishEntry()
  except CatchableError:
    e.abortEntry()
    raise
