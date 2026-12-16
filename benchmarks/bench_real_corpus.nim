## Real-corpus compression benchmark with thresholds (Task 0, plan v2).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Then:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_real_corpus.nim
##   ... --gate          (exit 1 if a threshold in section 6 is exceeded)
##   ... --csv:out.csv   (per-file + aggregate rows)
##
## Compares `deflateDynCompress` against direct libdeflate calls in the
## same process (same machine, same options), per file and aggregated,
## at levels 1/6/9, median of 7 runs. Thresholds (section 6):
##   compression level 6/9 <= 1.3x, level 1 <= 1.5x, size <= 1.02x.
## Decompression and CRC are measured by the other benches; synthetic
## cases remain stress tests in tests/, not acceptance criteria.
import std/[strutils, times, os, algorithm, strformat]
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

proc timeMs(reps: int; body: proc() {.closure.}): float =
  var samples: seq[float] = @[]
  for _ in 0 ..< reps:
    let t0 = cpuTime()
    body()
    samples.add((cpuTime() - t0) * 1000.0)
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

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  let gate = hasFlag("gate")
  let csvPath = parseStrArg("csv", "")
  let runs = 7
  var lines = @["file,level,pure_ms,lib_ms,time_ratio,pure_bytes,lib_bytes,size_ratio,pure_dec_ms,lib_dec_ms,dec_ratio"]
  var aggPure = [0.0, 0.0, 0.0]
  var aggLib = [0.0, 0.0, 0.0]
  var aggPureBytes = [0, 0, 0]
  var aggLibBytes = [0, 0, 0]
  var aggPureDec = [0.0, 0.0, 0.0]
  var aggLibDec = [0.0, 0.0, 0.0]
  var failures = 0
  let ldCodec = newLibdeflateCodec()

  for path in files:
    let data = readFileBytes(path)
    if data.len == 0:
      continue
    let name = path.extractFilename()
    for li, lvl in [1, 6, 9]:
      var opts = defaultCodecOptions()
      opts.level = CompressionLevel(lvl)
      var outPure: seq[byte] = @[]
      let pureMs = timeMs(runs, proc() =
        outPure = deflateDynCompress(data, lvl))
      var outLib: seq[byte] = @[]
      let libMs = timeMs(runs, proc() =
        outLib = ldCodec.compress(data, opts))
      # Correctness: our stream must decode with libdeflate.
      doAssert ldCodec.decompress(outPure, opts) == data,
        "roundtrip mismatch: " & name & " L" & $lvl
      # Decompression on libdeflate-compressed bytes (reference stream).
      var outDec: seq[byte] = @[]
      let pureDecMs = timeMs(runs, proc() =
        outDec = inflateConsumed(outLib).output)
      doAssert outDec == data, "decompress mismatch: " & name & " L" & $lvl
      var outDecLib: seq[byte] = @[]
      let libDecMs = timeMs(runs, proc() =
        outDecLib = ldCodec.decompress(outLib, opts))
      let timeRatio = if libMs > 0: pureMs / libMs else: 0.0
      let sizeRatio = if outLib.len > 0: float(outPure.len) / float(outLib.len) else: 0.0
      let decRatio = if libDecMs > 0: pureDecMs / libDecMs else: 0.0
      aggPure[li] += pureMs
      aggLib[li] += libMs
      aggPureBytes[li] += outPure.len
      aggLibBytes[li] += outLib.len
      aggPureDec[li] += pureDecMs
      aggLibDec[li] += libDecMs
      let timeLimit = if lvl == 1: 1.5 else: 1.3
      let over = timeRatio > timeLimit or sizeRatio > 1.02 or decRatio > 1.2
      if over and gate:
        inc failures
      let tag = if over: " OVER" else: ""
      echo fmt"{name:<18} L{lvl} comp={timeRatio:5.2f}x size={sizeRatio:5.3f}x dec={decRatio:5.2f}x ({pureDecMs:7.2f}/{libDecMs:7.2f} ms){tag}"
      lines.add(fmt"{name},{lvl},{pureMs:.4f},{libMs:.4f},{timeRatio:.4f},{outPure.len},{outLib.len},{sizeRatio:.4f},{pureDecMs:.4f},{libDecMs:.4f},{decRatio:.4f}")

  echo "--- aggregate ---"
  for li, lvl in [1, 6, 9]:
    let tr = if aggLib[li] > 0: aggPure[li] / aggLib[li] else: 0.0
    let sr = if aggLibBytes[li] > 0: float(aggPureBytes[li]) / float(aggLibBytes[li]) else: 0.0
    let dr = if aggLibDec[li] > 0: aggPureDec[li] / aggLibDec[li] else: 0.0
    let timeLimit = if lvl == 1: 1.5 else: 1.3
    let over = tr > timeLimit or sr > 1.02 or dr > 1.2
    if over and gate:
      inc failures
    let tag = if over: " OVER" else: ""
    echo fmt"ALL L{lvl} comp={tr:5.2f}x size={sr:5.3f}x dec={dr:5.2f}x ({aggPureDec[li]:7.2f}/{aggLibDec[li]:7.2f} ms){tag}"
    lines.add(fmt"ALL,{lvl},{aggPure[li]:.4f},{aggLib[li]:.4f},{tr:.4f},{aggPureBytes[li]},{aggLibBytes[li]},{sr:.4f},{aggPureDec[li]:.4f},{aggLibDec[li]:.4f},{dr:.4f}")
  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
  if gate:
    if failures > 0:
      echo "GATE FAILED: ", failures, " measurement(s) over threshold"
      quit(1)
    echo "gate: OK"
