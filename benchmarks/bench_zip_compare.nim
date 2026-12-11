## ZIP container benchmark (packit) - comparable to zip2 bench.
## Run: nim c -r -d:release --path:src --mm:orc benchmarks/bench_zip_compare.nim
import std/[times, strformat, os, streams, random]
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0: copyMem(addr result[0], unsafeAddr s[0], s.len)

proc makePayload(size: int): seq[byte] =
  result = newSeq[byte](size)
  let pattern = bytes("The quick brown fox jumps over the lazy dog. Packit ZIP benchmark. ")
  for i in 0 ..< size:
    result[i] = pattern[i mod pattern.len]

proc benchZip(label: string; payload: seq[byte]; entries: int; compression: CodecKind) =
  let tmp = getTempDir() / "packit_bench_cmp.zip"
  defer:
    if fileExists(tmp): removeFile(tmp)

  let t0 = cpuTime()
  var w = newZipFileWriter(tmp, ZipWriteOptions(compression: compression, level: CompressionLevel(6)))
  for i in 0 ..< entries:
    w.addEntry("file_" & $i & ".txt", payload, compression = compression)
  w.close()
  let t1 = cpuTime()

  let archiveSize = getFileSize(tmp)
  let t2 = cpuTime()
  let z = openZipFile(tmp)
  var total = 0
  for e in z.getEntries():
    if e.kind == ekFile:
      total += z.readEntryData(e.name).len
  let t3 = cpuTime()
  doAssert total == payload.len * entries
  echo fmt"packit-zip {label:20} write={(t1-t0)*1000:8.2f} ms  read={(t3-t2)*1000:8.2f} ms  archive={archiveSize:10} bytes  entries={entries}"

when isMainModule:
  let p1 = makePayload(1024)        # 1 KiB
  let p64 = makePayload(64 * 1024)   # 64 KiB
  let p1m = makePayload(1024 * 1024) # 1 MiB
  benchZip("1KiB x 100 deflate", p1, 100, ccDeflate)
  benchZip("64KiB x 20 deflate", p64, 20, ccDeflate)
  benchZip("1MiB x 5 deflate", p1m, 5, ccDeflate)
  benchZip("1MiB x 5 store", p1m, 5, ccStore)
