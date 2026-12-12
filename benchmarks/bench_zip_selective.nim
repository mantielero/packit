## Selective ZIP read benchmark (measures lazy open/list/extract-one).
## Run: nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_selective.nim
import std/[times, strformat, os]
import packit

proc makePayload(size: int): seq[byte] =
  result = newSeq[byte](size)
  for i in 0 ..< size:
    result[i] = byte((i * 31 + 7) mod 256)

proc main() =
  let tmp = getTempDir() / "packit_selective_bench.zip"
  let payload = makePayload(64 * 1024)
  let entries = 1000
  defer:
    if fileExists(tmp): removeFile(tmp)

  # Build archive
  let t0 = cpuTime()
  var w = newZipFileWriter(tmp, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(6)))
  for i in 0 ..< entries:
    w.addEntry("dir/file_" & $i & ".bin", payload)
  w.close()
  let t1 = cpuTime()

  let archiveSize = getFileSize(tmp)
  echo fmt"built archive: entries={entries} payload={payload.len} archive={archiveSize} bytes build={(t1-t0)*1000:.2f}ms"

  # Open + list only
  let t2 = cpuTime()
  var z = openZipFile(tmp)
  let names = z.getEntries().len
  let t3 = cpuTime()
  echo fmt"open+list: entries={names} time={(t3-t2)*1000:.2f}ms"

  # Extract one entry
  let t4 = cpuTime()
  let data = z.readEntryData("dir/file_500.bin")
  let t5 = cpuTime()
  echo fmt"extract one: bytes={data.len} time={(t5-t4)*1000:.2f}ms"

  # Extract all
  let t6 = cpuTime()
  var total = 0
  for e in z.getEntries():
    if e.kind == ekFile:
      total += z.readEntryData(e.name).len
  let t7 = cpuTime()
  echo fmt"extract all: total={total} time={(t7-t6)*1000:.2f}ms"
  z.close()

when isMainModule:
  main()
