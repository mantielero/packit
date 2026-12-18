## Real-corpus compression/decompression benchmark (Task 0, plan v3).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Then:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
##   ... --gate          (exit 1 if a section-7 threshold is exceeded)
##   ... --csv:out.csv   (per-file + per-class rows)
##
## Compares `deflateDynCompress` / `inflate` against direct libdeflate
## calls in the same process, with the SAME conditions for the
## reference: libdeflate decompression uses the known expected size and
## a preallocated output buffer (no size-estimation retries). packit
## decompression uses `inflateInto` with the known expected size and
## preallocated buffer. Per-file and per-class ratios are reported;
## gate is per class and requires time and size thresholds to pass
## together for a level.
import bench_timing
import std/[strutils, times, os, algorithm, strformat, math, tables]
import packit/codecs/deflate_dyn
import packit/codecs/deflate_inflate
import packit/types
import packit/io
import packit/codecs/libdeflate_deflate as ld

const CorpusDir = "benchmarks/corpus"

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: 0.0
  elif n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

proc geoMean(vals: openArray[float]): float =
  if vals.len == 0:
    return 0.0
  var s = 0.0
  for v in vals:
    if v <= 0.0:
      return 0.0
    s += ln(v)
  exp(s / float(vals.len))

proc timeMs(reps: int; body: proc() {.closure.}): float =
  var samples: seq[float] = @[]
  for _ in 0 ..< reps:
    let t0 = wallSeconds()
    body()
    samples.add((wallSeconds() - t0) * 1000.0)
  median(samples)

proc parseStrArg(name, defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

proc hasFlag(name: string): bool =
  for i in 1 .. paramCount():
    if paramStr(i) == "--" & name:
      return true
  false

proc fileClass(name: string): string =
  ## Section 7: evaluate per file class (text, binary, JSON/CSV, tar, already compressed).
  case name
  of "binary.bin":
    "binary"
  of "data.json", "data.csv":
    "json-csv"
  of "sources.tar":
    "tar"
  of "already.gz":
    "compressed"
  else:
    # text.nim.md, source.c, source.h, README.md
    "text"

type
  ClassAgg = object
    compRatios: seq[float]
    decRatios: seq[float]
    sizeRatios: seq[float]
    pureMs: float
    libMs: float
    pureDecMs: float
    libDecMs: float
    pureBytes: int
    libBytes: int

proc add(agg: var ClassAgg; compRatio, decRatio, sizeRatio, pureMs, libMs,
         pureDecMs, libDecMs: float; pureBytes, libBytes: int) =
  agg.compRatios.add(compRatio)
  agg.decRatios.add(decRatio)
  agg.sizeRatios.add(sizeRatio)
  agg.pureMs += pureMs
  agg.libMs += libMs
  agg.pureDecMs += pureDecMs
  agg.libDecMs += libDecMs
  agg.pureBytes += pureBytes
  agg.libBytes += libBytes

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  let gate = hasFlag("gate")
  let csvPath = parseStrArg("csv", "")
  let runs = 9
  var lines = @["class,file,level,pure_ms,lib_ms,comp_ratio,pure_bytes,lib_bytes,size_ratio,pure_dec_ms,lib_dec_ms,dec_ratio"]
  var failures = 0
  let ldCodec = newLibdeflateCodec()
  var aggs = initTable[string, ClassAgg]()
  var allComp: array[3, seq[float]]
  var allDec: array[3, seq[float]]
  var allSize: array[3, seq[float]]
  for i in 0..2:
    allComp[i] = @[]; allDec[i] = @[]; allSize[i] = @[]

  for path in files:
    let data = readFileBytes(path)
    if data.len == 0:
      continue
    let name = path.extractFilename()
    let cls = fileClass(name)
    for li, lvl in [1, 6, 9]:
      var opts = defaultCodecOptions()
      opts.level = CompressionLevel(lvl)
      # expectedSize makes libdeflate use the exact-size fast path
      # (single call, preallocated output) and matches packit conditions.
      var decOpts = defaultCodecOptions()
      decOpts.expectedSize = uint64(data.len)

      var outPure: seq[byte] = @[]
      let pureMs = timeMs(runs, proc() =
        outPure = deflateDynCompress(data, lvl))
      var outLib: seq[byte] = @[]
      let libMs = timeMs(runs, proc() =
        outLib = ldCodec.compress(data, opts))

      # Correctness: both directions against libdeflate (exact-size path).
      var libDecCheck = newSeq[byte](data.len)
      discard ldCodec.decompressInto(outPure, libDecCheck, decOpts)
      doAssert libDecCheck == data,
        "roundtrip mismatch (libdeflate dec): " & name & " L" & $lvl

      # Decompression of libdeflate-compressed bytes (reference stream).
      # Both sides use known size + preallocated output (same conditions).
      var outDec: seq[byte] = newSeq[byte](data.len)
      let pureDecMs = timeMs(runs, proc() =
        let n = inflateInto(outLib, outDec, uint64(data.len), uint64(data.len))
        doAssert n == data.len)
      doAssert outDec == data, "decompress mismatch (packit): " & name & " L" & $lvl
      var outDecLib: seq[byte] = newSeq[byte](data.len)
      let libDecMs = timeMs(runs, proc() =
        discard ldCodec.decompressInto(outLib, outDecLib, decOpts))
      doAssert outDecLib == data, "decompress mismatch (libdeflate): " & name & " L" & $lvl

      let timeRatio = if libMs > 0: pureMs / libMs else: 0.0
      let sizeRatio = if outLib.len > 0: float(outPure.len) / float(outLib.len) else: 0.0
      let decRatio = if libDecMs > 0: pureDecMs / libDecMs else: 0.0
      let key = cls & ":" & $lvl
      if not aggs.hasKey(key):
        aggs[key] = ClassAgg(compRatios: @[], decRatios: @[], sizeRatios: @[])
      aggs[key].add(timeRatio, decRatio, sizeRatio, pureMs, libMs, pureDecMs, libDecMs,
                    outPure.len, outLib.len)
      allComp[li].add(timeRatio)
      allDec[li].add(decRatio)
      allSize[li].add(sizeRatio)

      echo fmt"{name:<18} L{lvl} comp={timeRatio:5.2f}x size={sizeRatio:5.3f}x dec={decRatio:5.2f}x ({pureDecMs:7.2f}/{libDecMs:7.2f} ms)"
      lines.add(fmt"{cls},{name},{lvl},{pureMs:.4f},{libMs:.4f},{timeRatio:.4f},{outPure.len},{outLib.len},{sizeRatio:.4f},{pureDecMs:.4f},{libDecMs:.4f},{decRatio:.4f}")

  echo "--- per class (geometric mean of ratios) ---"
  let classOrder = ["text", "binary", "json-csv", "tar", "compressed"]
  for cls in classOrder:
    for li, lvl in [1, 6, 9]:
      let key = cls & ":" & $lvl
      if not aggs.hasKey(key):
        continue
      let a = aggs[key]
      let gComp = geoMean(a.compRatios)
      let gSize = geoMean(a.sizeRatios)
      let gDec = geoMean(a.decRatios)
      let timeLimit = if lvl == 1: 1.5 else: 1.3
      # Gate is joint per class: time AND size must pass for the level.
      let compPass = gComp <= timeLimit and gSize <= 1.02
      let decPass = gDec <= 1.2
      let over = (not compPass) or (not decPass)
      if over and gate:
        inc failures
      let tag = if over: " OVER" else: " OK"
      echo fmt"[{cls:<10}] L{lvl} comp={gComp:5.2f}x size={gSize:5.3f}x dec={gDec:5.2f}x{tag}"
      lines.add(fmt"{cls},ALL,{lvl},{a.pureMs:.4f},{a.libMs:.4f},{gComp:.4f},{a.pureBytes},{a.libBytes},{gSize:.4f},{a.pureDecMs:.4f},{a.libDecMs:.4f},{gDec:.4f}")

  echo "--- overall (geometric mean of per-file ratios) ---"
  for li, lvl in [1, 6, 9]:
    let gComp = geoMean(allComp[li])
    let gSize = geoMean(allSize[li])
    let gDec = geoMean(allDec[li])
    echo fmt"ALL L{lvl} comp={gComp:5.2f}x size={gSize:5.3f}x dec={gDec:5.2f}x (geo mean)"
    lines.add(fmt"ALL,ALL,{lvl},,,,,{gComp:.4f},,,,{gDec:.4f}")

  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
  if gate:
    if failures > 0:
      echo "GATE FAILED: ", failures, " class/level threshold(s) over limit"
      quit(1)
    echo "gate: OK"
