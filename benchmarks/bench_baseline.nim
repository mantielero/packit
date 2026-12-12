## Reproducible ZIP baseline benchmark (median of N runs, CSV output).
##
## Run:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim
##
## Optional: --runs:5 --csv:/tmp/packit_bench.csv

import std/[times, strformat, os, strutils, algorithm, math, random]
import packit

type
  BenchCase = object
    name: string
    entries: int
    size: int
    kind: string # text|zeros|random|mixed

proc makePayload(kind: string; size, seed: int): seq[byte] =
  result = newSeq[byte](size)
  case kind
  of "zeros":
    discard
  of "text":
    let s = "The quick brown fox jumps over the lazy dog. Packit ZIP benchmark.\n"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  of "random":
    var r = initRand(seed)
    for i in 0 ..< size:
      result[i] = byte(r.rand(255))
  of "mixed":
    # half text-ish, half binary-ish
    let s = "ABCDabcd0123xyz\n"
    var r = initRand(seed + 1)
    for i in 0 ..< size:
      if (i div 64) mod 2 == 0:
        result[i] = byte(s[i mod s.len])
      else:
        result[i] = byte(r.rand(255))
  else:
    for i in 0 ..< size:
      result[i] = byte((i * 31 + 7) mod 256)

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: return 0.0
  if n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

proc benchOne(c: BenchCase; compression: CodecKind; level: CompressionLevel; runs: int): tuple[writeMs, readMs, openListMs, sizeBytes: float] =
  var writeSamples: seq[float] = @[]
  var readSamples: seq[float] = @[]
  var openSamples: seq[float] = @[]
  var sizeOut = 0.0
  let tmp = getTempDir() / ("packit_bench_" & c.name.replace(" ", "_") & ".zip")
  defer:
    if fileExists(tmp): removeFile(tmp)

  let payload = makePayload(c.kind, c.size, 12345)

  for run in 0 ..< runs:
    if fileExists(tmp): removeFile(tmp)
    let t0 = cpuTime()
    var w = newZipFileWriter(tmp, ZipWriteOptions(compression: compression, level: level))
    for i in 0 ..< c.entries:
      let name =
        if c.entries == 1: "data.bin"
        else: "dir/file_" & $i & ".bin"
      w.addEntry(name, payload)
    w.close()
    let t1 = cpuTime()

    sizeOut = float(getFileSize(tmp))

    let t2 = cpuTime()
    var z = openZipFile(tmp)
    discard z.getEntries().len
    let t3 = cpuTime()

    var total = 0
    for e in z.getEntries():
      if e.kind == ekFile:
        total += z.readEntryData(e.name).len
    let t4 = cpuTime()
    z.close()
    doAssert(total == c.entries * c.size)

    writeSamples.add((t1 - t0) * 1000.0)
    openSamples.add((t3 - t2) * 1000.0)
    readSamples.add((t4 - t3) * 1000.0)

  (median(writeSamples), median(readSamples), median(openSamples), sizeOut)

proc parseIntArg(name, defaultVal: string): int =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return parseInt(p.split(":", 1)[1])
  parseInt(defaultVal)

proc parseStrArg(name, defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

when isMainModule:
  let runs = parseIntArg("runs", "3")
  let csvPath = parseStrArg("csv", "")
  let cases = @[
    BenchCase(name: "text 1MiB x1", entries: 1, size: 1024*1024, kind: "text"),
    BenchCase(name: "zeros 1MiB x1", entries: 1, size: 1024*1024, kind: "zeros"),
    BenchCase(name: "random 256KiB x4", entries: 4, size: 256*1024, kind: "random"),
    BenchCase(name: "mixed 64KiB x20", entries: 20, size: 64*1024, kind: "mixed"),
    BenchCase(name: "small 1KiB x200", entries: 200, size: 1024, kind: "text")
  ]

  var lines: seq[string] = @[]
  let header = "case,codec,level,runs,entries,entry_bytes,archive_bytes,write_ms_median,open_list_ms_median,read_extract_ms_median"
  lines.add(header)
  echo header

  for c in cases:
    for (codecName, codec, level) in [("store", ccStore, noCompressionLevel), ("deflate", ccDeflate, CompressionLevel(6))]:
      let r = benchOne(c, codec, level, runs)
      let line = fmt"{c.name},{codecName},{int(level)},{runs},{c.entries},{c.size},{int(r.sizeBytes)},{r.writeMs:.3f},{r.openListMs:.3f},{r.readMs:.3f}"
      lines.add(line)
      echo line

  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
