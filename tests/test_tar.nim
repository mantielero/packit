## TAR (USTAR) container tests: roundtrips, fixtures, tar.gz, safety.

import std/unittest
import std/os
import std/strutils
import std/streams
import std/times
import std/osproc
import packit

const DataDir = currentSourcePath().parentDir() / "data/tar"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

proc tempPath(name: string): string = getTempDir() / ("packit_tar_" & name)

proc fillBinary(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 37 + 11) mod 256)

proc rangeBytes(): seq[byte] =
  for rep in 0 ..< 4:
    for i in 0 ..< 256:
      result.add(byte(i))

proc leOct(value: uint64; len: int): string =
  result = newString(len)
  var v = value
  for k in countdown(len - 1, 0):
    result[k] = char(ord('0') + int(v and 7'u64))
    v = v shr 3

proc tarChecksum(header: openArray[byte]): uint64 =
  for i in 0 ..< 512:
    if i >= 148 and i < 156:
      result += 32'u64
    else:
      result += uint64(header[i])

proc patchName(archive: seq[byte]; newName: string): seq[byte] =
  ## Patch the first entry's name in a single-entry tar and fix the checksum.
  result = archive
  for i in 0 ..< 100:
    result[i] = 0'u8
  for i in 0 ..< min(newName.len, 100):
    result[i] = byte(newName[i])
  let sum = tarChecksum(result)
  let field = leOct(sum, 6) & "\0 "
  for i in 0 ..< 8:
    result[148 + i] = byte(field[i])

suite "tar container":
  test "roundtrip files, dirs, empty and binary entries":
    let tarPath = tempPath("roundtrip.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)

    let binary = fillBinary(5000)
    let ts = dateTime(2021, mJun, 7, 8, 9, 0, 0, utc()).toTime

    var w = newTarFileWriter(tarPath)
    w.addEntry("hello.txt", bytes("hello tar\n"), modified = someTime(ts))
    w.addDir("sub/", modified = someTime(ts))
    w.addEntry("sub/data.bin", binary, modified = someTime(ts))
    w.addEntry("empty.txt", [])
    w.close()

    var t = openTarFile(tarPath)
    check t.entryCount() == 4
    check asString(t.readEntryData("hello.txt")) == "hello tar\n"
    check t.readEntryData("sub/data.bin") == binary
    check t.readEntryData("empty.txt").len == 0
    check t.getEntry("sub/").kind == ekDirectory

    # Modification time survives at second granularity.
    let info = t.getEntry("hello.txt")
    check info.modified.hasValue
    check abs(info.modified.value.toUnix - ts.toUnix) <= 1
    t.close()

  test "roundtrip long names via ustar prefix":
    let tarPath = tempPath("longname.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
    let longName = repeat("d", 60) & "/" & repeat("f", 80) & ".txt"

    var w = newTarFileWriter(tarPath)
    w.addEntry(longName, bytes("long name payload"))
    w.close()

    var t = openTarFile(tarPath)
    check t.entryCount() == 1
    check t.getEntries()[0].name == longName
    check asString(t.readEntryData(longName)) == "long name payload"
    t.close()

  test "writes pax long names when the name cannot fit ustar":
    let tarPath = tempPath("toolong.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
    var w = newTarFileWriter(tarPath)
    let tooLong = repeat("x", 300)
    w.addEntry(tooLong, bytes("nope"))
    w.close()
    var t = openTarFile(tarPath)
    check t.entryCount() == 1
    check t.entries[0].info.name == tooLong
    check asString(t.readEntryData(tooLong)) == "nope"
    t.close()

  test "reads Python ustar fixture and extracts it":
    let outDir = tempPath("ustar_out")
    defer:
      if fileExists(outDir / "hello.txt"): removeFile(outDir / "hello.txt")
      if fileExists(outDir / "sub" / "data.bin"): removeFile(outDir / "sub" / "data.bin")
      if dirExists(outDir / "sub"): removeDir(outDir / "sub")
      if dirExists(outDir): removeDir(outDir)

    var t = openTarBytes(readFixture("python_ustar.tar"))
    check t.entryCount() == 3
    check asString(t.readEntryData("hello.txt")) == "hello tar\n"
    check t.readEntryData("sub/data.bin") == rangeBytes()

    t.extractAll(outDir)
    check readFile(outDir / "hello.txt") == "hello tar\n"
    check t.getEntry("hello.txt").modified.hasValue
    t.close()

  test "reads GNU long-name fixture":
    let longName = repeat("d", 60) & "/" & repeat("f", 80) & ".txt"
    var t = openTarBytes(readFixture("python_longname.tar"))
    check t.entryCount() == 1
    check t.getEntries()[0].name == longName
    check asString(t.readEntryData(longName)) == "long name payload"
    t.close()

  test "reads pax long-name fixture":
    let longName = repeat("d", 60) & "/" & repeat("f", 80) & ".txt"
    var t = openTarBytes(readFixture("python_pax.tar"))
    check t.entryCount() == 1
    check t.getEntries()[0].name == longName
    check asString(t.readEntryData(longName)) == "long name payload"
    t.close()

  test "reads GNU sparse fixture and expands holes":
    var t = openTarBytes(readFixture("gnu_sparse.tar"))
    check t.entryCount() == 1
    let data = t.readEntryData(0)
    check data.len == 100007
    check asString(data[data.len - 7 ..< data.len]) == "ENDDATA"
    var allZero = true
    for i in 0 ..< 100000:
      if data[i] != 0'u8:
        allZero = false
        break
    check allZero
    t.close()

  test "sparse write roundtrips (aligned segments, GNU magic)":
    let tarPath = tempPath("sparse_write.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
    var data = newSeq[byte](100007)
    for i in 0 ..< 512:
      data[98304 + i] = byte((i mod 251) + 1)
    let tail = bytes("ENDDATA")
    for i in 0 ..< 7:
      data[100000 + i] = tail[i]
    var w = newTarFileWriter(tarPath)
    w.addSparseEntry("aligned.bin", data)
    w.close()
    check getFileSize(tarPath) < 10000'i64
    var t = openTarFile(tarPath)
    check t.entryCount() == 1
    check t.entries[0].typeflag == 'S'
    check t.readEntryData("aligned.bin") == data
    t.close()

  test "sparse write falls back to regular for all-zero or dense data":
    let tarPath = tempPath("sparse_dense.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
    let zeros = newSeq[byte](4096)
    var dense = newSeq[byte](600)
    for i in 0 ..< dense.len:
      dense[i] = byte(i mod 251)
    var w = newTarFileWriter(tarPath)
    w.addSparseEntry("zeros.bin", zeros)
    w.addSparseEntry("dense.bin", dense)
    w.close()

    var t = openTarFile(tarPath)
    check t.readEntryData("zeros.bin") == zeros
    check t.readEntryData("dense.bin") == dense
    t.close()

  test "reads Python tar.gz fixture":
    var t = openTarGzBytes(readFixture("python_ustar.tar.gz"))
    check t.entryCount() == 3
    check asString(t.readEntryData("hello.txt")) == "hello tar\n"
    t.close()

  test "tar.gz writer roundtrip":
    let tarGzPath = tempPath("roundtrip.tar.gz")
    defer:
      if fileExists(tarGzPath): removeFile(tarGzPath)
    let binary = fillBinary(4096)

    var w = newTarGzFileWriter(tarGzPath)
    w.addEntry("a.txt", bytes("alpha"))
    w.addDir("nested/")
    w.addEntry("nested/b.bin", binary)
    w.close()

    # File starts with the gzip magic.
    let raw = readFile(tarGzPath)
    check raw.len > 2
    check raw[0] == '\x1f' and raw[1] == '\x8b'

    var t = openTarGzFile(tarGzPath)
    check t.entryCount() == 3
    check asString(t.readEntryData("a.txt")) == "alpha"
    check t.readEntryData("nested/b.bin") == binary
    t.close()

  test "tar.xz writer roundtrip and CLI interop":
    let tarXzPath = tempPath("roundtrip.tar.xz")
    # xz -d writes the input name without the .xz suffix.
    let outPath = tempPath("roundtrip.tar")
    defer:
      if fileExists(tarXzPath): removeFile(tarXzPath)
      if fileExists(outPath): removeFile(outPath)
    let binary = fillBinary(4096)

    var w = newTarXzFileWriter(tarXzPath, 1)
    w.addEntry("a.txt", bytes("alpha"))
    w.addDir("nested/")
    w.addEntry("nested/b.bin", binary)
    w.close()

    let raw = readFile(tarXzPath)
    check raw.len > 6
    check raw[0] == '\xfd' and raw[1] == '\x37' and raw[2] == '\x7a'

    var t = openTarXzFile(tarXzPath)
    check t.entryCount() == 3
    check asString(t.readEntryData("a.txt")) == "alpha"
    check t.readEntryData("nested/b.bin") == binary
    t.close()

    var tBytes = openTarXzBytes(bytes(raw))
    check tBytes.entryCount() == 3
    check asString(tBytes.readEntryData("a.txt")) == "alpha"
    tBytes.close()

    # Full options overload (SHA-256 check) and extract options overload.
    let tarXzPath2 = tempPath("roundtrip_opts.tar.xz")
    defer:
      if fileExists(tarXzPath2): removeFile(tarXzPath2)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.check = xcSha256
    var w2 = newTarXzFileWriter(tarXzPath2, opts)
    w2.addEntry("only.txt", bytes("options"))
    w2.close()
    var t2 = openTarXzFile(tarXzPath2)
    check asString(t2.readEntryData("only.txt")) == "options"
    t2.close()
    var t3 = openTarXzBytes(readFileBytes(tarXzPath2), defaultExtractOptions())
    check asString(t3.readEntryData("only.txt")) == "options"
    t3.close()

    # Optional xz CLI interop.
    let xzBin = findExe("xz")
    if xzBin.len > 0:
      let res = execCmdEx(quoteShell(xzBin) & " -t " & quoteShell(tarXzPath))
      check res.exitCode == 0
      let dec = execCmdEx(quoteShell(xzBin) & " -d -k -f " &
        quoteShell(tarXzPath))
      check dec.exitCode == 0
      var tCli = openTarBytes(readFileBytes(outPath))
      check asString(tCli.readEntryData("a.txt")) == "alpha"
      check tCli.readEntryData("nested/b.bin") == binary
      tCli.close()

  test "tar.xz writer streams incrementally to the output file":
    let tarXzPath = tempPath("streaming.tar.xz")
    let refPath = tempPath("streaming_ref.tar")
    defer:
      if fileExists(tarXzPath): removeFile(tarXzPath)
      if fileExists(refPath): removeFile(refPath)

    let ts = dateTime(2022, mJan, 2, 3, 4, 5, 0, utc()).toTime
    let payload = fillBinary(300_000)
    var w = newTarXzFileWriter(tarXzPath, 1)
    # Header is written when the writer is created and data is compressed as
    # entries are added, before close().
    w.stream.flush()
    check getFileSize(tarXzPath) == 12
    w.addEntryFromStream("big.bin", newStringStream(asString(payload)),
                         uint64(payload.len), modified = someTime(ts))
    w.stream.flush()
    check getFileSize(tarXzPath) > 12
    w.addEntry("tail.txt", bytes("tail\n"), modified = someTime(ts))
    w.close()

    var rw = newTarFileWriter(refPath)
    rw.addEntry("big.bin", payload, modified = someTime(ts))
    rw.addEntry("tail.txt", bytes("tail\n"), modified = someTime(ts))
    rw.close()
    let expectedTar = readFileBytes(refPath)
    let gotTar = xzDecompress(readFileBytes(tarXzPath))
    check gotTar == expectedTar

    var t = openTarXzFile(tarXzPath)
    check t.entryCount() == 2
    check t.readEntryData("big.bin") == payload
    check asString(t.readEntryData("tail.txt")) == "tail\n"
    t.close()

    let xzBin = findExe("xz")
    if xzBin.len > 0:
      let res = execCmdEx(quoteShell(xzBin) & " -t " & quoteShell(tarXzPath))
      check res.exitCode == 0

  test "tar.xz writer rejects invalid options and removes partial file":
    let tarXzPath = tempPath("invalid_opts.tar.xz")
    defer:
      if fileExists(tarXzPath): removeFile(tarXzPath)
    expect PackitFormatError:
      discard newTarXzFileWriter(tarXzPath, 99)
    check not fileExists(tarXzPath)

  test "detects corrupt header checksum":
    var data = readFixture("python_ustar.tar")
    data[0] = data[0] xor 0xff'u8
    var raised = false
    try:
      discard openTarBytes(data)
    except PackitChecksumError:
      raised = true
    check raised

  test "rejects path traversal on extraction":
    let tarPath = tempPath("traversal.tar")
    let outDir = tempPath("traversal_out")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
      if fileExists(outDir / "evil.txt"): removeFile(outDir / "evil.txt")
      if dirExists(outDir): removeDir(outDir)

    var w = newTarFileWriter(tarPath)
    w.addEntry("safe.txt", bytes("safe"))
    w.close()
    var crafted = readFileBytes(tarPath)
    crafted = patchName(crafted, "../evil.txt")

    var t = openTarBytes(crafted)
    check t.entryCount() == 1
    var raised = false
    try:
      t.extractAll(outDir)
    except PackitFormatError:
      raised = true
    check raised
    check not fileExists(outDir / "evil.txt")
    t.close()

  test "addFile uses archive name override":
    let srcPath = tempPath("source.txt")
    let tarPath = tempPath("addfile.tar")
    defer:
      if fileExists(srcPath): removeFile(srcPath)
      if fileExists(tarPath): removeFile(tarPath)
    writeFile(srcPath, "from disk")

    var w = newTarFileWriter(tarPath)
    w.addFile(srcPath, "renamed/inside.txt")
    w.close()

    var t = openTarFile(tarPath)
    check asString(t.readEntryData("renamed/inside.txt")) == "from disk"
    t.close()

  test "addEntryFromStream streams payload":
    let tarPath = tempPath("stream.tar")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
    let payload = "streamed tar payload\n"
    let ss = newStringStream(payload)

    var w = newTarFileWriter(tarPath)
    w.addEntryFromStream("dir/file.txt", ss, uint64(payload.len))
    w.close()

    var t = openTarFile(tarPath)
    check asString(t.readEntryData("dir/file.txt")) == payload
    t.close()
