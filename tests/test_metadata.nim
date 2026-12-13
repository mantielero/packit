## Metadata tests: Unix permission restoration and symlink extraction.
##
## Symlink creation and Unix permission checks are only exercised on POSIX
## hosts: Windows may require elevated privileges for symlinks and does not
## expose Unix mode bits in the same way.

import std/unittest
import std/os
import std/streams
import std/times
import std/strutils
import packit

const
  ZipDir = currentSourcePath().parentDir() / "data/zip_meta"
  TarDir = currentSourcePath().parentDir() / "data/tar"

template unixOnly(body: untyped) =
  when not defined(windows):
    body
  else:
    check true

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc tempDir(name: string): string = getTempDir() / ("packit_meta_" & name)

proc cleanDir(dir: string) =
  if dirExists(dir):
    for kind, path in walkDir(dir):
      case kind
      of pcFile, pcLinkToFile: removeFile(path)
      of pcDir: cleanDir(path); removeDir(path)
      of pcLinkToDir: removeFile(path)
    removeDir(dir)

suite "metadata: permissions and symlinks":
  test "ZIP fixture exposes unix modes and rejects symlinks by default":
    var z = openZipBytes(bytes(readFile(ZipDir / "python_meta.zip")))
    check unixModeIsSymlink(z.getEntry("link.txt").unixMode)
    check not unixModeIsSymlink(z.getEntry("target.txt").unixMode)
    let outDir = tempDir("zip_reject")
    defer: cleanDir(outDir)
    var raised = false
    try:
      z.extractAll(outDir)
    except PackitUnsupportedError:
      raised = true
    check raised
    z.close()

  test "ZIP symlink creation and permission restoration":
    unixOnly:
      let outDir = tempDir("zip_create")
      defer: cleanDir(outDir)
      var z = openZipBytes(bytes(readFile(ZipDir / "python_meta.zip")))
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      opts.preservePermissions = true
      z.extractAll(outDir, opts)
      z.close()

      check readFile(outDir / "target.txt") == "zip target\n"
      check readFile(outDir / "script.sh") == "#!/bin/sh\necho hi\n"
      check symlinkExists(outDir / "link.txt")
      check expandSymlink(outDir / "link.txt") == "target.txt"
      check getFilePermissions(outDir / "target.txt") == unixModePermissions(0o640)
      check getFilePermissions(outDir / "script.sh") == unixModePermissions(0o755)

  test "ZIP symlink escaping the destination is rejected":
    unixOnly:
      let outDir = tempDir("zip_escape")
      defer: cleanDir(outDir)
      var z = openZipBytes(bytes(readFile(ZipDir / "python_escape.zip")))
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      var raised = false
      try:
        z.extractAll(outDir, opts)
      except PackitFormatError:
        raised = true
      check raised
      check not symlinkExists(outDir / "escape.txt")
      z.close()

  test "ZIP symlinks can be skipped":
    let outDir = tempDir("zip_skip")
    defer: cleanDir(outDir)
    var z = openZipBytes(bytes(readFile(ZipDir / "python_meta.zip")))
    var opts = defaultExtractOptions()
    opts.symlinkPolicy = spSkip
    z.extractAll(outDir, opts)
    z.close()
    check fileExists(outDir / "target.txt")
    check not symlinkExists(outDir / "link.txt")

  test "TAR fixture exposes link targets and rejects symlinks by default":
    var t = openTarBytes(bytes(readFile(TarDir / "python_meta.tar")))
    check t.getEntry("link.txt").linkTarget == "target.txt"
    check unixModeIsSymlink(t.getEntry("link.txt").unixMode)
    let outDir = tempDir("tar_reject")
    defer: cleanDir(outDir)
    var raised = false
    try:
      t.extractAll(outDir)
    except PackitUnsupportedError:
      raised = true
    check raised
    t.close()

  test "TAR symlink creation and permission restoration":
    unixOnly:
      let outDir = tempDir("tar_create")
      defer: cleanDir(outDir)
      var t = openTarBytes(bytes(readFile(TarDir / "python_meta.tar")))
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      opts.preservePermissions = true
      t.extractAll(outDir, opts)
      t.close()

      check readFile(outDir / "target.txt") == "tar target\n"
      check symlinkExists(outDir / "link.txt")
      check expandSymlink(outDir / "link.txt") == "target.txt"
      check getFilePermissions(outDir / "target.txt") == unixModePermissions(0o640)
      check getFilePermissions(outDir / "script.sh") == unixModePermissions(0o755)

  test "TAR symlink escaping the destination is rejected":
    unixOnly:
      let outDir = tempDir("tar_escape")
      defer: cleanDir(outDir)
      var t = openTarBytes(bytes(readFile(TarDir / "python_escape.tar")))
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      var raised = false
      try:
        t.extractAll(outDir, opts)
      except PackitFormatError:
        raised = true
      check raised
      check not symlinkExists(outDir / "escape.txt")
      t.close()

  test "writers can emit symlinks that read back":
    let zipPath = tempDir("writer.zip")
    let outDir = tempDir("writer_out")
    defer:
      if fileExists(zipPath): removeFile(zipPath)
      cleanDir(outDir)
    let ts = dateTime(2020, mMay, 4, 3, 2, 10, 0, utc()).toTime

    var w = newZipFileWriter(zipPath)
    w.addEntry("target.txt", bytes("linked"), modified = someTime(ts),
               unixMode = 0o100644)
    w.addSymlink("link.txt", "target.txt", modified = someTime(ts))
    w.close()

    var z = openZipFile(zipPath)
    check unixModeIsSymlink(z.getEntry("link.txt").unixMode)
    check z.readEntryData("link.txt") == bytes("target.txt")
    unixOnly:
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      z.extractAll(outDir, opts)
      check readFile(outDir / "target.txt") == "linked"
      check expandSymlink(outDir / "link.txt") == "target.txt"
    z.close()

  test "TAR writer emits symlinks that read back":
    let tarPath = tempDir("writer.tar")
    let outDir = tempDir("writer_tar_out")
    defer:
      if fileExists(tarPath): removeFile(tarPath)
      cleanDir(outDir)

    var w = newTarFileWriter(tarPath)
    w.addEntry("target.txt", bytes("linked"))
    w.addSymlink("link.txt", "target.txt")
    w.close()

    var t = openTarFile(tarPath)
    check t.getEntry("link.txt").linkTarget == "target.txt"
    unixOnly:
      var opts = defaultExtractOptions()
      opts.symlinkPolicy = spCreate
      t.extractAll(outDir, opts)
      check readFile(outDir / "target.txt") == "linked"
      check expandSymlink(outDir / "link.txt") == "target.txt"
    t.close()
