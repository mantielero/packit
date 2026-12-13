## CP437 legacy ZIP filename decoding.

import std/unittest
import std/os
import packit

const
  Zip2Dir = currentSourcePath().parentDir() / "data/containers/zip/zip2"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc replaceAll(data: var seq[byte]; old, new: seq[byte]) =
  doAssert old.len == new.len
  var i = 0
  while i + old.len <= data.len:
    var match = true
    for k in 0 ..< old.len:
      if data[i + k] != old[k]:
        match = false
        break
    if match:
      for k in 0 ..< old.len:
        data[i + k] = new[k]
      i += old.len
    else:
      inc i

proc clearUtf8Flag(data: var seq[byte]) =
  ## Clear general-purpose bit 11 in every local/central header.
  var i = 0
  while i + 4 <= data.len:
    let sig = uint32(data[i]) or
              (uint32(data[i + 1]) shl 8) or
              (uint32(data[i + 2]) shl 16) or
              (uint32(data[i + 3]) shl 24)
    if sig == SigLocalHeader:
      # Flags field starts at offset 6; 0x0800 is bit 3 of the high byte.
      data[i + 7] = data[i + 7] and not 0x08'u8
      inc i, 4
    elif sig == SigCentralHeader:
      # Flags field starts at offset 8.
      data[i + 9] = data[i + 9] and not 0x08'u8
      inc i, 4
    else:
      inc i

suite "cp437 legacy names":
  test "decoder maps CP437 high bytes and preserves ASCII":
    check decodeCp437("caf\x82.txt") == "café.txt"
    check decodeCp437("na\x8Bve") == "naïve"
    check decodeCp437("plain/ascii.txt") == "plain/ascii.txt"
    check decodeCp437("\x80") == "Ç"       # U+00C7
    check decodeCp437("\x9E") == "₧"       # U+20A7
    check decodeCp437("\xE1") == "ß"       # U+00DF
    check decodeCp437("\xFB") == "√"       # U+221A

  test "non-UTF8 zip2 fixture is decoded as CP437":
    let z = openZipFile(Zip2Dir / "non_utf8.zip")
    var names: seq[string]
    for e in z.getEntries():
      names.add(e.name)
    check "╓╨╬─" in names   # CP437 decoding of D6 D0 CE C4
    check "ô·ò╢" in names   # CP437 decoding of 93 FA 95 B6
    # Entries remain readable through their decoded names.
    for e in z.getEntries():
      if e.kind == ekFile:
        discard z.readEntryData(e.name)

  test "UTF-8 flagged names pass through unchanged":
    let zipPath = getTempDir() / "packit_cp437_utf8.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    let name = "café/naïve-π.txt"
    var w = newZipFileWriter(zipPath)
    w.addEntry(name, bytes("utf8 payload"))
    w.close()

    var z = openZipFile(zipPath)
    check z.entryCount() == 1
    check z.getEntries()[0].name == name
    check toString(z.readEntryData(name)) == "utf8 payload"
    z.close()

  test "archive with CP437 bytes and no flag decodes and extracts":
    let zipPath = getTempDir() / "packit_cp437_patched.zip"
    let outDir = getTempDir() / "packit_cp437_out"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
      if fileExists(outDir / "café" / "naïve.txt"): removeFile(outDir / "café" / "naïve.txt")
      if dirExists(outDir / "café"): removeDir(outDir / "café")
      if dirExists(outDir): removeDir(outDir)

    let placeholder = "cafX/naYve.txt"
    var w = newZipFileWriter(zipPath)
    w.addEntry(placeholder, bytes("cp437 payload"))
    w.close()

    # Rewrite the stored name as CP437 bytes and clear the UTF-8 flag.
    var data = readFileBytes(zipPath)
    data.replaceAll(bytes(placeholder), bytes("caf\x82/na\x8Bve.txt"))
    data.clearUtf8Flag()
    writeFile(zipPath, toString(data))

    var z = openZipFile(zipPath)
    check z.entryCount() == 1
    check z.getEntries()[0].name == "café/naïve.txt"
    check toString(z.readEntryData("café/naïve.txt")) == "cp437 payload"
    z.extractAll(outDir)
    z.close()
    check readFile(outDir / "café" / "naïve.txt") == "cp437 payload"
