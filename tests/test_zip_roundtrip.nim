import std/unittest
import std/os
import std/streams
import std/sequtils
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

suite "zip roundtrip":
  test "store roundtrip single file":
    let tmp = getTempDir() / "packit_rt_store.zip"
    defer:
      removeFile(tmp)
    var w = newZipFileWriter(tmp, ZipWriteOptions(compression: ccStore, level: noCompressionLevel))
    w.addEntry("hello.txt", bytes("Hello, packit!"))
    w.close()

    var z = openZipFile(tmp)
    defer: z.close()
    check z.entryCount() == 1
    let e = z.getEntries()[0]
    check e.name == "hello.txt"
    check e.kind == ekFile
    check e.codec == ccStore
    check e.size == 14
    let data = z.readEntryData("hello.txt")
    check asString(data) == "Hello, packit!"

  test "deflate roundtrip single file":
    let tmp = getTempDir() / "packit_rt_deflate.zip"
    defer:
      removeFile(tmp)
    var w = newZipFileWriter(tmp, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6)))
    let payload = "The quick brown fox jumps over the lazy dog. " & "compress me compress me compress me"
    w.addEntry("data.txt", bytes(payload))
    w.close()

    var z = openZipFile(tmp)
    defer: z.close()
    check z.entryCount() == 1
    let e = z.getEntries()[0]
    check e.name == "data.txt"
    check e.codec == ccDeflate
    check e.size == uint64(payload.len)
    check e.compressedSize > 0
    let data = z.readEntryData("data.txt")
    check asString(data) == payload

  test "roundtrip multiple entries and directories":
    let tmp = getTempDir() / "packit_rt_multi.zip"
    defer:
      removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addDir("docs/")
    w.addEntry("docs/a.txt", bytes("alpha"))
    w.addEntry("docs/b.txt", bytes("bravo"))
    w.addEntry("empty.txt", bytes(""))
    w.close()

    var z = openZipFile(tmp)
    defer: z.close()
    check z.entryCount() == 4
    let names = z.getEntries().mapIt(it.name)
    check "docs/" in names
    check "docs/a.txt" in names
    check "docs/b.txt" in names
    check "empty.txt" in names

    check asString(z.readEntryData("docs/a.txt")) == "alpha"
    check asString(z.readEntryData("docs/b.txt")) == "bravo"
    check z.readEntryData("empty.txt").len == 0
    check z.readEntryData("docs/").len == 0

  test "roundtrip binary data":
    let tmp = getTempDir() / "packit_rt_bin.zip"
    defer:
      removeFile(tmp)
    var payload = newSeq[byte](1024)
    for i in 0 ..< payload.len:
      payload[i] = byte(i mod 256)
    var w = newZipFileWriter(tmp)
    w.addEntry("bin.dat", payload, compression = ccDeflate, level = CompressionLevel(9))
    w.close()

    var z = openZipFile(tmp)
    defer: z.close()
    let got = z.readEntryData("bin.dat")
    check got == payload

  test "open from bytes":
    let tmp = getTempDir() / "packit_rt_bytes.zip"
    defer:
      removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addEntry("hello.txt", bytes("hi"))
    w.close()

    let s = newFileStream(tmp, fmRead)
    check not s.isNil
    let data = readAllBytes(s)
    s.close()

    let z = openZipBytes(data)
    check asString(z.readEntryData("hello.txt")) == "hi"

  test "extractAll":
    let tmpZip = getTempDir() / "packit_rt_extract.zip"
    let outDir = getTempDir() / "packit_rt_extract_out"
    defer:
      removeFile(tmpZip)
      removeDir(outDir)
    createDir(outDir)
    var w = newZipFileWriter(tmpZip)
    w.addDir("sub/")
    w.addEntry("sub/hello.txt", bytes("hello"))
    w.addEntry("root.txt", bytes("root"))
    w.close()

    var z = openZipFile(tmpZip)
    defer: z.close()
    z.extractAll(outDir)
    check fileExists(outDir / "sub/hello.txt")
    check readFile(outDir / "sub/hello.txt") == "hello"
    check readFile(outDir / "root.txt") == "root"

  test "closing an archive releases the file (rewrite/delete afterwards)":
    let tmp = getTempDir() / "packit_rt_release.zip"
    defer:
      if fileExists(tmp): removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addEntry("a.txt", bytes("A"))
    w.close()
    var z = openZipFile(tmp)
    check z.entryCount() == 1
    z.close()
    # A leaked mapping/handle makes this fail on Windows.
    writeFile(tmp, "overwritten")
    check readFile(tmp) == "overwritten"
