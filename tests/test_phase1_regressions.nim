import std/unittest
import std/os
import std/sequtils
import std/streams
import std/times
import packit
import packit/containers/zip_reader
import packit/containers/zip_writer

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc le16(v: uint16): seq[byte] = @[byte(v and 0xff), byte((v shr 8) and 0xff)]
proc le32(v: uint32): seq[byte] =
  @[byte(v and 0xff), byte((v shr 8) and 0xff), byte((v shr 16) and 0xff), byte((v shr 24) and 0xff)]

proc addBytes(s: var seq[byte]; b: openArray[byte]) =
  for x in b: s.add(x)

proc makeZipWithUnsupportedSecondEntry(): seq[byte] =
  ## Entry 1: store "ok.txt" -> "hello"
  ## Entry 2: method 12 (bzip2, unsupported) "bad.bin" with fake compressed payload
  let name1 = "ok.txt"
  let data1 = bytes("hello")
  let crc1 = crc32(data1)
  let comp1 = data1
  let name2 = "bad.bin"
  let comp2 = @[byte(1), 2, 3, 4] # bogus payload
  let uncomp2Len = 10'u32
  let crc2 = 0'u32

  var outp: seq[byte] = @[]
  let off1 = outp.len.uint32
  # local header 1
  outp.addBytes(le32(0x04034b50'u32))
  outp.addBytes(le16(20'u16)) # ver needed
  outp.addBytes(le16(0'u16))  # flags
  outp.addBytes(le16(0'u16))  # method store
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16)) # time/date
  outp.addBytes(le32(crc1))
  outp.addBytes(le32(uint32(comp1.len)))
  outp.addBytes(le32(uint32(data1.len)))
  outp.addBytes(le16(uint16(name1.len)))
  outp.addBytes(le16(0'u16))
  outp.addBytes(bytes(name1))
  outp.addBytes(comp1)

  let off2 = outp.len.uint32
  # local header 2 (unsupported method 12)
  outp.addBytes(le32(0x04034b50'u32))
  outp.addBytes(le16(20'u16))
  outp.addBytes(le16(0'u16))
  outp.addBytes(le16(12'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le32(crc2))
  outp.addBytes(le32(uint32(comp2.len)))
  outp.addBytes(le32(uncomp2Len))
  outp.addBytes(le16(uint16(name2.len)))
  outp.addBytes(le16(0'u16))
  outp.addBytes(bytes(name2))
  outp.addBytes(comp2)

  let cdOff = outp.len.uint32
  # central dir 1
  outp.addBytes(le32(0x02014b50'u32))
  outp.addBytes(le16(20'u16)); outp.addBytes(le16(20'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le32(crc1))
  outp.addBytes(le32(uint32(comp1.len))); outp.addBytes(le32(uint32(data1.len)))
  outp.addBytes(le16(uint16(name1.len))); outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le32(0'u32)); outp.addBytes(le32(off1))
  outp.addBytes(bytes(name1))
  # central dir 2
  outp.addBytes(le32(0x02014b50'u32))
  outp.addBytes(le16(20'u16)); outp.addBytes(le16(20'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(12'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le32(crc2))
  outp.addBytes(le32(uint32(comp2.len))); outp.addBytes(le32(uncomp2Len))
  outp.addBytes(le16(uint16(name2.len))); outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le32(0'u32)); outp.addBytes(le32(off2))
  outp.addBytes(bytes(name2))

  let cdSize = uint32(outp.len) - cdOff
  # EOCD
  outp.addBytes(le32(0x06054b50'u32))
  outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
  outp.addBytes(le16(2'u16)); outp.addBytes(le16(2'u16))
  outp.addBytes(le32(cdSize)); outp.addBytes(le32(cdOff))
  outp.addBytes(le16(0'u16))
  outp

suite "phase 1 regressions":
  test "duplicate entry names are rejected on write":
    let tmp = getTempDir() / "packit_dup.zip"
    defer: removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addEntry("a.txt", bytes("one"))
    expect PackitError:
      w.addEntry("a.txt", bytes("two"))
    w.close()

  test "duplicate dir names are rejected on write":
    let tmp = getTempDir() / "packit_dup_dir.zip"
    defer: removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addDir("docs/")
    expect PackitError:
      w.addDir("docs")
    w.close()

  test "unsupported method does not block listing; extraction fails for that entry only":
    let z = openZipBytes(makeZipWithUnsupportedSecondEntry())
    let entries = z.getEntries()
    check entries.len == 2
    check entries[0].name == "ok.txt"
    check entries[1].name == "bad.bin"
    check asString(z.readEntryData("ok.txt")) == "hello"
    var raised = false
    try:
      discard z.readEntryData("bad.bin")
    except PackitUnsupportedError:
      raised = true
    check raised

  test "local/central compressed size mismatch is rejected (no data descriptor)":
    # Build a store entry where local header comp size differs from central dir.
    let name1 = "a.txt"
    let data1 = bytes("hello")
    let crc1 = crc32(data1)
    var outp: seq[byte] = @[]
    let off1 = outp.len.uint32
    # local header with WRONG comp/uncomp sizes (4 instead of 5)
    outp.addBytes(le32(0x04034b50'u32))
    outp.addBytes(le16(20'u16)) # ver
    outp.addBytes(le16(0'u16))  # flags (no data descriptor)
    outp.addBytes(le16(0'u16))  # store
    outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le32(crc1))
    outp.addBytes(le32(4'u32)) # wrong comp size
    outp.addBytes(le32(4'u32)) # wrong uncomp size
    outp.addBytes(le16(uint16(name1.len)))
    outp.addBytes(le16(0'u16))
    outp.addBytes(bytes(name1))
    outp.addBytes(data1) # actual 5 bytes present
    let cdOff = outp.len.uint32
    # central dir with correct sizes
    outp.addBytes(le32(0x02014b50'u32))
    outp.addBytes(le16(20'u16)); outp.addBytes(le16(20'u16))
    outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le32(crc1))
    outp.addBytes(le32(5'u32)); outp.addBytes(le32(5'u32))
    outp.addBytes(le16(uint16(name1.len))); outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le32(0'u32)); outp.addBytes(le32(off1))
    outp.addBytes(bytes(name1))
    let cdSize = uint32(outp.len) - cdOff
    outp.addBytes(le32(0x06054b50'u32))
    outp.addBytes(le16(0'u16)); outp.addBytes(le16(0'u16))
    outp.addBytes(le16(1'u16)); outp.addBytes(le16(1'u16))
    outp.addBytes(le32(cdSize)); outp.addBytes(le32(cdOff))
    outp.addBytes(le16(0'u16))

    let z = openZipBytes(outp)
    var raised = false
    try:
      discard z.readEntryData("a.txt")
    except PackitFormatError:
      raised = true
    check raised

  test "extended timestamp (0x5455) preserves odd-second mtimes":
    let tmp = getTempDir() / "packit_ut.zip"
    defer:
      if fileExists(tmp): removeFile(tmp)
    let oddSec = fromUnix(1714644627'i64)
    var w = newZipFileWriter(tmp)
    w.addEntry("a.txt", bytes("hi"), compression = ccStore, modified = someTime(oddSec))
    w.close()
    var z = openZipFile(tmp)
    let m = z.getEntry("a.txt").modified
    check m.hasValue
    check m.value.toUnix == oddSec.toUnix
    z.close()

  test "ZIP64 write/read works for >65535 entries":
    let tmp = getTempDir() / "packit_zip64_many.zip"
    defer:
      if fileExists(tmp): removeFile(tmp)
    var w = newZipFileWriter(tmp)
    for i in 0 ..< 65540:
      w.addEntry("e" & $i & ".txt", bytes("x"))
    w.close()
    var z = openZipFile(tmp)
    check z.entryCount() == 65540
    check asString(z.readEntryData("e0.txt")) == "x"
    check asString(z.readEntryData("e65539.txt")) == "x"
    z.close()

  when defined(packitZip64BigTest):
    test "ZIP64 streaming write/read works above 4 GiB (heavy, opt-in)":
      let zipPath = getCurrentDir() / "packit_zip64big_test.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      const Total = 4_400_000_000'u64 # > 4 GiB
      var chunk = newSeq[byte](1024 * 1024)
      var w = newZipFileWriter(zipPath,
        ZipWriteOptions(compression: ccStore, level: CompressionLevel(0), comment: ""))
      let e = w.startEntry("big.bin", compression = ccStore)
      var remaining = Total
      while remaining > 0'u64:
        let n = int(min(remaining, uint64(chunk.len)))
        e.writeEntry(chunk.toOpenArray(0, n - 1))
        remaining -= uint64(n)
      check e.finishEntry() == Total
      check e.compressedSize == Total
      w.close()

      var ropts = defaultZipReadOptions()
      ropts.maxEntryDecompressed = 0 # default 1 GiB cap is intentional; lift explicitly here
      var z = openZipFile(zipPath, ropts)
      check z.entryCount() == 1
      check z.getEntry("big.bin").size == Total
      check z.getEntry("big.bin").compressedSize == Total
      check z.getEntry("big.bin").codec == ccStore
      # Verify the payload by counting bytes through a discarding
      # stream (readEntryTo still CRC-verifies against the CD).
      type CountingStream = ref object of Stream
        n: int
      proc writeDataImpl(s: Stream; buffer: pointer; size: int) =
        cast[CountingStream](s).n += size
      let counting = CountingStream()
      counting.writeDataImpl = writeDataImpl
      check z.readEntryTo("big.bin", counting) == Total
      check uint64(counting.n) == Total
      z.close()

  test "addEntryFromStream store roundtrips without buffering whole payload in API":
    let srcPath = getTempDir() / "packit_stream_src.bin"
    let zipPath = getTempDir() / "packit_stream.zip"
    defer:
      if fileExists(srcPath): removeFile(srcPath)
      if fileExists(zipPath): removeFile(zipPath)
    var payload: seq[byte] = @[]
    for i in 0 ..< 20000:
      payload.add(byte(i mod 251))
    writeFile(srcPath, cast[string](payload))

    var w = newZipFileWriter(zipPath, ZipWriteOptions(compression: ccStore))
    let ss = newFileStream(srcPath, fmRead)
    check not ss.isNil
    w.addEntryFromStream("big.bin", ss, uint64(payload.len), compression = ccStore)
    ss.close()
    w.close()

    var z = openZipFile(zipPath)
    let outp = z.readEntryData("big.bin")
    check outp.len == payload.len
    check outp[0] == payload[0]
    check outp[^1] == payload[^1]
    z.close()

  test "readEntryTo streams stored and deflated entries to a stream":
    let zipPath = getTempDir() / "packit_stream_read.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var payload: seq[byte] = @[]
    for i in 0 ..< 70000:
      payload.add(byte((i * 7) mod 256))

    var w = newZipFileWriter(zipPath)
    w.addEntry("stored.bin", payload, compression = ccStore)
    w.addEntry("deflated.bin", payload, compression = ccDeflate)
    w.close()

    var z = openZipFile(zipPath)
    for name in ["stored.bin", "deflated.bin"]:
      let outStream = newStringStream()
      let written = z.readEntryTo(name, outStream)
      check written == uint64(payload.len)
      check asString(bytes(outStream.data)) == asString(payload)
    z.close()

  test "extractEntryTo writes a single entry and refuses overwrite":
    let zipPath = getTempDir() / "packit_extract_one.zip"
    let outDir = getTempDir() / "packit_extract_one_out"
    let outPath = outDir / "nested" / "file.bin"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
      if fileExists(outPath): removeFile(outPath)
      if dirExists(outDir): removeDir(outDir)
    let payload = bytes("hello streaming extraction")

    var w = newZipFileWriter(zipPath)
    w.addEntry("nested/file.bin", payload)
    w.close()

    var z = openZipFile(zipPath)
    let written = z.extractEntryTo("nested/file.bin", outPath)
    check written == uint64(payload.len)
    check bytes(readFile(outPath)) == payload
    var raised = false
    try:
      discard z.extractEntryTo("nested/file.bin", outPath)
    except PackitIOError:
      raised = true
    check raised
    z.close()

  test "startEntry/writeEntry/finishEntry streams store and deflate entries":
    let zipPath = getTempDir() / "packit_stream_entry_api.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var payload: seq[byte] = @[]
    for i in 0 ..< 40000:
      payload.add(byte((i * 13) mod 256))

    var w = newZipFileWriter(zipPath)
    let storeEntry = w.startEntry("streamed-store.bin", compression = ccStore)
    storeEntry.writeEntry(payload.toOpenArray(0, 999))
    storeEntry.writeEntry(payload.toOpenArray(1000, payload.len - 1))
    check storeEntry.finishEntry() == uint64(payload.len)

    let deflateEntry = w.startEntry("streamed-deflate.bin", compression = ccDeflate)
    var off = 0
    while off < payload.len:
      let n = min(4096, payload.len - off)
      deflateEntry.writeEntry(payload.toOpenArray(off, off + n - 1))
      inc off, n
    check deflateEntry.finishEntry() == uint64(payload.len)

    # A writer with an open streaming entry cannot be closed.
    let stillOpen = w.startEntry("open.bin")
    var closeRaised = false
    try:
      w.close()
    except PackitIOError:
      closeRaised = true
    check closeRaised
    discard stillOpen.finishEntry()

    w.close()

    var z = openZipFile(zipPath)
    check asString(z.readEntryData("streamed-store.bin")) == asString(payload)
    check asString(z.readEntryData("streamed-deflate.bin")) == asString(payload)
    z.close()

  test "incremental deflate streaming handles tiny chunks and >32KiB payloads":
    let zipPath = getTempDir() / "packit_stream_deflate_incr.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)

    # Repetitive payload: matches must be found across chunk boundaries
    # and after the 32 KiB window wraps.
    var payload: seq[byte] = @[]
    for i in 0 ..< 200_000:
      payload.add(byte((i * 31 + i div 997) and 0xff))

    var w = newZipFileWriter(zipPath)
    let e = w.startEntry("incr.bin", compression = ccDeflate)
    var off = 0
    while off < payload.len:
      let n = min(37, payload.len - off)
      e.writeEntry(payload.toOpenArray(off, off + n - 1))
      inc off, n
    check e.finishEntry() == uint64(payload.len)
    check e.compressedSize > 0'u64
    check e.compressedSize < e.uncompressedSize

    let emptyEntry = w.startEntry("empty.bin", compression = ccDeflate)
    check emptyEntry.finishEntry() == 0'u64
    w.close()

    var z = openZipFile(zipPath)
    check z.readEntryData("incr.bin") == payload
    check z.readEntryData("empty.bin").len == 0
    z.close()

  test "incremental compressor handles single chunks larger than the window":
    # Regression: staging a >32 KiB chunk wholesale overwrote live
    # hash-chain candidates in the circular window and corrupted
    # matches. Segment staging (<= MaxWindow) must round-trip at
    # every size, including one giant compress() call.
    let codec = newDeflateCodec()
    for n in [40000, 70000, 200000]:
      var payload = newSeq[byte](n)
      for i in 0 ..< n:
        payload[i] = byte("abc123-"[i mod 7])
      var comp = initDeflateCompressor(6)
      var compressed: seq[byte] = @[]
      compressed.add(comp.compress(payload))
      compressed.add(comp.finish())
      check inflate(compressed) == payload
      check codec.decompress(compressed) == payload

  test "decompressToSink matches decompress":
    let codec = newDeflateCodec()
    for n in [0, 1, 100, 1000, 70000]:
      var payload = newSeq[byte](n)
      for i in 0 ..< n:
        payload[i] = byte((i * 31 + 7) mod 256)
      let compressed = codec.compress(payload)
      var collected: seq[byte] = @[]
      let sink: DataSink = proc(chunk: openArray[byte]) =
        collected.add(chunk)
      let total = codec.decompressToSink(compressed, sink)
      check total == uint64(payload.len)
      check collected == payload

  test "readEntryTo enforces the per-entry limit for deflate entries":
    let zipPath = getTempDir() / "packit_stream_limit.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var payload = newSeq[byte](200_000)
    var w = newZipFileWriter(zipPath)
    w.addEntry("zeros.bin", payload, compression = ccDeflate)
    w.close()

    var opts = defaultZipReadOptions()
    opts.maxEntryDecompressed = 1000'u64
    var z = openZipFile(zipPath, opts)
    let outStream = newStringStream()
    var raised = false
    try:
      discard z.readEntryTo("zeros.bin", outStream)
    except PackitLimitError:
      raised = true
    check raised
    z.close()

  test "extractAll restores modification times":
    let zipPath = getTempDir() / "packit_mtime.zip"
    let outDir = getTempDir() / "packit_mtime_out"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
      if fileExists(outDir / "t.txt"): removeFile(outDir / "t.txt")
      if dirExists(outDir): removeDir(outDir)
    let ts = dateTime(2020, mMay, 4, 3, 2, 10, 0, utc()).toTime

    var w = newZipFileWriter(zipPath)
    w.addEntry("t.txt", bytes("timestamped"), modified = someTime(ts))
    w.close()

    var z = openZipFile(zipPath)
    z.extractAll(outDir)
    z.close()

    let got = getLastModificationTime(outDir / "t.txt")
    check abs(got.toUnix - ts.toUnix) <= 2

  test "raw-copy preserves compressed payload and metadata":
    let srcZip = getTempDir() / "packit_raw_src.zip"
    let dstZip = getTempDir() / "packit_raw_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    let payload = bytes("raw copy payload\n")
    var w = newZipFileWriter(srcZip, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6), comment: ""))
    w.addEntry("a.txt", payload, compression = ccDeflate)
    w.close()

    var src = openZipFile(srcZip)
    let raw = src.readEntryRaw("a.txt")
    let info = src.getEntry("a.txt")
    check raw.len > 0
    check uint64(raw.len) == info.compressedSize

    var outW = newZipFileWriter(dstZip)
    outW.addRawEntry("copied.txt", raw, ZipMethodDeflate, info.size, info.crc32,
                     modified = info.modified, unixMode = info.unixMode)
    outW.close()
    src.close()

    var dst = openZipFile(dstZip)
    check asString(dst.readEntryData("copied.txt")) == "raw copy payload\n"
    check dst.getEntry("copied.txt").codec == ccDeflate
    check dst.getEntry("copied.txt").crc32 == info.crc32
    dst.close()

  test "copyEntriesTo raw-copies selected entries":
    let srcZip = getTempDir() / "packit_copy_src.zip"
    let dstZip = getTempDir() / "packit_copy_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    let payload = bytes("copy me")
    var w = newZipFileWriter(srcZip, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6), comment: ""))
    w.addEntry("keep.txt", payload, compression = ccDeflate)
    w.addEntry("skip.txt", bytes("nope"), compression = ccStore)
    w.close()

    var src = openZipFile(srcZip)
    var outW = newZipFileWriter(dstZip)
    src.copyEntriesTo(outW, ["keep.txt"])
    outW.close()
    src.close()

    var dst = openZipFile(dstZip)
    check dst.entryCount() == 1
    check asString(dst.readEntryData("keep.txt")) == "copy me"
    check dst.getEntry("keep.txt").codec == ccDeflate
    dst.close()

  test "readEntryRawTo and addRawEntry(stream) copy payloads":
    let srcZip = getTempDir() / "packit_rawstream_src.zip"
    let dstZip = getTempDir() / "packit_rawstream_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    let payload = bytes("streamed raw copy")
    var w = newZipFileWriter(srcZip, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6), comment: ""))
    w.addEntry("a.txt", payload, compression = ccDeflate)
    w.close()

    var src = openZipFile(srcZip)
    let info = src.getEntry("a.txt")
    let rawBuf = newStringStream()
    let n = src.readEntryRawTo("a.txt", rawBuf)
    check n == info.compressedSize
    rawBuf.setPosition(0)

    var outW = newZipFileWriter(dstZip)
    outW.addRawEntry("b.txt", rawBuf, info.compressedSize, ZipMethodDeflate,
                     info.size, info.crc32, modified = info.modified)
    outW.close()
    src.close()

    var dst = openZipFile(dstZip)
    check asString(dst.readEntryData("b.txt")) == "streamed raw copy"
    dst.close()

  test "rewrite writer appends by copying existing entries":
    let srcZip = getTempDir() / "packit_rewrite_src.zip"
    let dstZip = getTempDir() / "packit_rewrite_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    var w = newZipFileWriter(srcZip, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6), comment: ""))
    w.addEntry("old.txt", bytes("old"), compression = ccDeflate)
    w.close()

    var src = openZipFile(srcZip)
    var rw = newZipRewriteWriter(src, dstZip)
    rw.addEntry("new.txt", bytes("new"), compression = ccStore)
    rw.close()
    src.close()

    var dst = openZipFile(dstZip)
    check dst.entryCount() == 2
    check asString(dst.readEntryData("old.txt")) == "old"
    check asString(dst.readEntryData("new.txt")) == "new"
    check dst.getEntry("old.txt").codec == ccDeflate
    dst.close()

  test "openZipRewriteWriter copies and appends":
    let srcZip = getTempDir() / "packit_rewrite2_src.zip"
    let dstZip = getTempDir() / "packit_rewrite2_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    var w = newZipFileWriter(srcZip)
    w.addEntry("a.txt", bytes("A"))
    w.close()

    var rw = openZipRewriteWriter(srcZip, dstZip)
    rw.addEntry("b.txt", bytes("B"))
    rw.close()

    var z = openZipFile(dstZip)
    check z.entryCount() == 2
    check asString(z.readEntryData("a.txt")) == "A"
    check asString(z.readEntryData("b.txt")) == "B"
    z.close()

  test "appendToZipFile rewrites without touching source":
    let srcZip = getTempDir() / "packit_append_src.zip"
    let dstZip = getTempDir() / "packit_append_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)

    var w = newZipFileWriter(srcZip)
    w.addEntry("a.txt", bytes("A"))
    w.close()

    appendToZipFile(srcZip, dstZip, proc(x: ZipWriter) =
      x.addEntry("b.txt", bytes("B"))
    )

    var src = openZipFile(srcZip)
    check src.entryCount() == 1
    src.close()

    var dst = openZipFile(dstZip)
    check dst.entryCount() == 2
    check asString(dst.readEntryData("a.txt")) == "A"
    check asString(dst.readEntryData("b.txt")) == "B"
    dst.close()

  test "appendZipFile rewrites file in place safely":
    let zipPath = getTempDir() / "packit_append_inplace.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)

    var w = newZipFileWriter(zipPath)
    w.addEntry("a.txt", bytes("A"))
    w.close()

    appendZipFile(zipPath, proc(x: ZipWriter) =
      x.addEntry("b.txt", bytes("B"))
    )

    var z = openZipFile(zipPath)
    check z.entryCount() == 2
    check asString(z.readEntryData("a.txt")) == "A"
    check asString(z.readEntryData("b.txt")) == "B"
    z.close()

  test "in-place append splices without rewriting existing entries":
    let zipPath = getTempDir() / "packit_splice.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)

    var w = newZipFileWriter(zipPath,
      ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6), comment: "keep me"))
    w.addEntry("a.txt", bytes("hello splice"), compression = ccDeflate)
    w.addDir("docs/")
    w.addEntry("docs/b.txt", bytes("second"), compression = ccStore)
    w.close()

    let origBytes = readFileBytes(zipPath)
    var probe = openZipFile(zipPath)
    let cdOff = probe.cdOffset
    let oldInfo = probe.getEntry("a.txt")
    probe.close()

    var aw = openZipAppendWriter(zipPath)
    check aw.entries.len == 3
    aw.addEntry("c.txt", bytes("appended entry"), compression = ccDeflate)
    let streamed = aw.startEntry("streamed.txt", compression = ccDeflate)
    streamed.writeEntry(bytes("chunk1-"))
    streamed.writeEntry(bytes("chunk2"))
    discard streamed.finishEntry()
    aw.close()

    let newBytes = readFileBytes(zipPath)
    check newBytes.len > origBytes.len
    # Existing local data (everything before the old CD) is preserved
    # byte-for-byte: the splice never rewrites it.
    check newBytes[0 ..< int(cdOff)] == origBytes[0 ..< int(cdOff)]

    var z = openZipFile(zipPath)
    check z.entryCount() == 5
    check z.comment == "keep me"
    check z.getEntry("a.txt") == oldInfo
    check asString(z.readEntryData("a.txt")) == "hello splice"
    check asString(z.readEntryData("docs/b.txt")) == "second"
    check asString(z.readEntryData("c.txt")) == "appended entry"
    check asString(z.readEntryData("streamed.txt")) == "chunk1-chunk2"
    z.close()

  test "appendInPlace appends via callback":
    let zipPath = getTempDir() / "packit_splice_cb.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)

    var w = newZipFileWriter(zipPath)
    w.addEntry("one.txt", bytes("1"))
    w.close()

    appendInPlace(zipPath, proc(x: ZipWriter) =
      x.addEntry("two.txt", bytes("2"))
    )

    var z = openZipFile(zipPath)
    check z.entryCount() == 2
    check asString(z.readEntryData("one.txt")) == "1"
    check asString(z.readEntryData("two.txt")) == "2"
    z.close()

  test "in-place append rejects archives with junk between locals and CD":
    let zipPath = getTempDir() / "packit_splice_junk.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)

    var w = newZipFileWriter(zipPath)
    w.addEntry("a.txt", bytes("A"))
    w.close()

    # Insert junk bytes between the last local entry and the CD, then
    # fix the EOCD cdOffset so the archive still parses. The splice
    # must refuse because cdOffset no longer follows the local data.
    let orig = readFileBytes(zipPath)
    var junked: seq[byte] = @[]
    var probe = openZipFile(zipPath)
    let cdOff = int(probe.cdOffset)
    probe.close()
    junked.add(orig[0 ..< cdOff])
    junked.add(bytes("JUNKJUNK"))
    junked.add(orig[cdOff ..< orig.len])
    # Patch EOCD cdOffset (+8) and, if present, ZIP64 locator/record offsets.
    var eocdPos = junked.len - 22 - 15 # "archive comment" absent; EOCD is last 22 bytes here
    if junked.len >= 22:
      eocdPos = junked.len - 22
      let newOff = uint32(cdOff + 8)
      junked[eocdPos + 16] = byte(newOff and 0xff)
      junked[eocdPos + 17] = byte((newOff shr 8) and 0xff)
      junked[eocdPos + 18] = byte((newOff shr 16) and 0xff)
      junked[eocdPos + 19] = byte((newOff shr 24) and 0xff)
    writeFile(zipPath, cast[string](junked))

    var raised = false
    try:
      discard openZipAppendWriter(zipPath)
    except PackitFormatError:
      raised = true
    check raised
