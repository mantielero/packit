## Parallel per-entry ZIP batch tests.
##
## The batch APIs (`addEntriesParallel`, `readAllEntriesParallel`)
## always work; with `--threads:on` and `workers > 1` they use
## threads, otherwise they fall back to sequential with identical
## results. These tests assert correctness in both modes.

import std/unittest
import std/os
import packit
import ./helpers/zip_test_utils

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc makeEntries(n: int): seq[ZipEntryData] =
  result = @[]
  for i in 0 ..< n:
    var payload = bytes("entry " & $i & " payload ")
    for k in 0 ..< 500:
      payload.add(bytes("abc-"))
    result.add(newZipEntryData("dir/e" & $i & ".txt", payload,
                               compression = ccDeflate))

suite "parallel ZIP batches":
  test "resolvedWorkers clamps sanely":
    check resolvedWorkers(0, 10) == 1
    check resolvedWorkers(1, 10) == 1
    check resolvedWorkers(8, 0) == 1
    check resolvedWorkers(8, 1) == 1
    when compileOption("threads"):
      # Never require >= 2 workers: CI may run on a single core.
      check resolvedWorkers(8, 24) >= 1
      check resolvedWorkers(8, 24) <= 8
      check resolvedWorkers(2, 24) >= 1
    else:
      check resolvedWorkers(8, 24) == 1

  test "parallel write/read preserves order and content":
    let zipPath = getTempDir() / "packit_parallel.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    let entries = makeEntries(24)
    var wopts = defaultZipWriteOptions()
    wopts.workers = 8
    var w = newZipFileWriter(zipPath, wopts)
    w.addEntriesParallel(entries)
    w.close()

    var ropts = defaultZipReadOptions()
    ropts.workers = 8
    var z = openZipFile(zipPath, ropts)
    check z.entryCount() == 24
    let all = z.readAllEntriesParallel()
    check all.len == 24
    for i in 0 ..< 24:
      check all[i] == entries[i].data
      check z.getEntries()[i].name == "dir/e" & $i & ".txt"
    z.close()

  test "sequential fallback (workers=0) gives identical results":
    let zipPath = getTempDir() / "packit_parallel_seq.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    let entries = makeEntries(6)
    var w = newZipFileWriter(zipPath)
    w.addEntriesParallel(entries)
    w.close()
    var z = openZipFile(zipPath)
    let all = z.readAllEntriesParallel()
    for i in 0 ..< 6:
      check all[i] == entries[i].data
    z.close()

  test "duplicate names in batch are rejected before writing":
    let zipPath = getTempDir() / "packit_parallel_dup.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var w = newZipFileWriter(zipPath)
    var raised = false
    try:
      w.addEntriesParallel([
        newZipEntryData("same.txt", bytes("a")),
        newZipEntryData("same.txt", bytes("b")),
      ])
    except PackitFormatError:
      raised = true
    check raised
    w.close()

  test "empty batch is a no-op":
    let zipPath = getTempDir() / "packit_parallel_empty.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var w = newZipFileWriter(zipPath)
    w.addEntriesParallel([])
    w.addEntry("only.txt", bytes("x"))
    w.close()
    var z = openZipFile(zipPath)
    check z.entryCount() == 1
    z.close()

  test "parallel read rejects forged huge declared size":
    var bad = makeSimpleZipBytes("dir/b.bin", "0123456789abcdefghijk", ccDeflate)
    patchCentralEntryUncompressedSize(bad, "dir/b.bin", 2_500_000_000'u32)
    var opts = defaultZipReadOptions()
    opts.maxEntryDecompressed = 1_000_000'u64
    opts.workers = 8
    var z = openZipBytes(bad, opts)
    expect PackitError:
      discard z.readAllEntriesParallel()
    z.close()
