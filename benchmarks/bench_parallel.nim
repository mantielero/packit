## Parallel per-entry scaling benchmark (deterministic, in-repo).
##
## Reproduces the numbers quoted in PERFORMANCE_HISTORY.md:
##   nim c -r -d:release --mm:orc --threads:on --path:src benchmarks/bench_parallel.nim
##   nim c -r -d:release --mm:orc --threads:on -d:packitLibdeflate --path:src benchmarks/bench_parallel.nim
##   (the second command requires system libdeflate; default is pure Nim)
##
## Cases: mixed/text/random multi-entry archives, sequential vs
## workers=8, median of 5. Also checks linear scaling of the
## parallel reader (1k vs 4k entries, file- and memory-backed).

import std/[times, os, algorithm, math, random, strformat]
import packit

proc makePayload(kind: string; size: int): seq[byte] =
  result = newSeq[byte](size)
  case kind
  of "text":
    let s = "The quick brown fox jumps over the lazy dog. Packit ZIP benchmark.\n"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  of "random":
    var r = initRand(12345)
    for i in 0 ..< size:
      result[i] = byte(r.rand(255))
  else: # mixed
    let s = "ABCDabcd0123xyz\n"
    var r = initRand(12346)
    for i in 0 ..< size:
      if (i div 64) mod 2 == 0:
        result[i] = byte(s[i mod s.len])
      else:
        result[i] = byte(r.rand(255))

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: 0.0
  elif n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

proc runCase(name, kind: string; entries, size: int; workers: int) =
  let pay = makePayload(kind, size)
  let tmp = getTempDir() / "packit_benchpar.zip"
  defer:
    if fileExists(tmp): removeFile(tmp)
  var wms: seq[float] = @[]
  var rms: seq[float] = @[]
  for run in 0 ..< 5:
    if fileExists(tmp): removeFile(tmp)
    var wo = defaultZipWriteOptions()
    wo.workers = workers
    let t0 = cpuTime()
    var w = newZipFileWriter(tmp, wo)
    if workers > 1:
      var ents: seq[ZipEntryData] = @[]
      for i in 0 ..< entries:
        ents.add(newZipEntryData("dir/file_" & $i & ".bin", pay,
                                 compression = ccDeflate))
      w.addEntriesParallel(ents)
    else:
      for i in 0 ..< entries:
        w.addEntry("dir/file_" & $i & ".bin", pay, compression = ccDeflate)
    w.close()
    let t1 = cpuTime()
    var ro = defaultZipReadOptions()
    ro.workers = workers
    var z = openZipFile(tmp, ro)
    var total = 0
    if workers > 1:
      let all = z.readAllEntriesParallel()
      for a in all: total += a.len
    else:
      for i in 0 ..< z.entryCount():
        total += z.readEntryData(i).len
    z.close()
    let t2 = cpuTime()
    doAssert total == entries * size
    wms.add((t1 - t0) * 1000)
    rms.add((t2 - t1) * 1000)
  echo fmt"{name} workers={workers} write={median(wms):.2f}ms read={median(rms):.2f}ms"

proc linearCase(n: int) =
  let path = getTempDir() / ("packit_lin_" & $n & ".zip")
  defer:
    if fileExists(path): removeFile(path)
  var payload = newSeq[byte](4096)
  var r = initRand(42)
  for i in 0 ..< payload.len:
    payload[i] = byte(r.rand(255))
  var w = newZipFileWriter(path)
  for i in 0 ..< n:
    w.addEntry("e" & $i & ".bin", payload, compression = ccDeflate)
  w.close()
  let data = cast[seq[byte]](readFile(path))
  for (label, fromBytes) in [("file", false), ("mem", true)]:
    for workers in [4]:
      var ts: seq[float] = @[]
      for rep in 0 ..< 3:
        var ro = defaultZipReadOptions()
        ro.workers = workers
        let t0 = cpuTime()
        var total = 0
        if fromBytes:
          var z = openZipBytes(data, ro)
          let all = z.readAllEntriesParallel()
          for a in all: total += a.len
        else:
          var z = openZipFile(path, ro)
          let all = z.readAllEntriesParallel()
          for a in all: total += a.len
        ts.add((cpuTime() - t0) * 1000)
        discard total
      echo fmt"linear n={n} {label} workers={workers} {median(ts):.2f}ms"

for (name, kind, entries, size) in [("mixed64k", "mixed", 40, 65536),
                                    ("random256k", "random", 16, 262144),
                                    ("text1m", "text", 8, 1048576)]:
  runCase(name, kind, entries, size, 1)
  runCase(name, kind, entries, size, 8)
linearCase(1000)
linearCase(4000)
