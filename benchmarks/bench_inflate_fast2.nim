## Real-corpus direct decompression benchmark for inflate_fast2 (plan v3.1).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Build the optional miniz_oxide reference helper once:
##   cargo build --release --offline \
##     --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
## Run (zippy is an optional reference; pass its nimble path):
##   ZIPPY=$(nimble path zippy | head -n1)
##   nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" \
##     benchmarks/bench_inflate_fast2.nim
## Optional CSV / helper path:
##   ... --csv:fast2_inflate.csv --miniz-bin:/path/to/miniz_oxide_ref
##
## fast2 and libdeflate use known output size + a preallocated output
## buffer (inflateFast2Into vs decompressInto with expectedSize), median
## of 9, per-file and per-class geometric means. zippy and miniz_oxide
## have no known-size/preallocated one-shot inflate API, so their time
## includes allocating the output; they are references, not gates.
import bench_timing
import miniz_ref
import std/[strutils, times, os, algorithm, strformat, math, tables]
import zippy
import packit/codecs/inflate_fast2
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
  if vals.len == 0: return 0.0
  var s = 0.0
  for v in vals:
    if v <= 0.0: return 0.0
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

proc fileClass(name: string): string =
  case name
  of "binary.bin": "binary"
  of "data.json", "data.csv": "json-csv"
  of "sources.tar": "tar"
  of "already.gz": "compressed"
  else: "text"

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  let runs = 9
  let minizExe = resolveMinizRef(parseStrArg("miniz-bin", ""))
  let ldCodec = newLibdeflateCodec()
  var lines = @["class,file,level,fast_ms,lib_ms,zippy_ms,miniz_ms,dec_ratio,fast_vs_zippy,fast_vs_miniz,zippy_vs_lib,miniz_vs_lib,output_bytes"]
  var classRatios = initTable[string, seq[float]]()
  var classZippyRatios = initTable[string, seq[float]]()
  var classMinizRatios = initTable[string, seq[float]]()
  var levelRatios: array[3, seq[float]]
  var levelZippyRatios: array[3, seq[float]]
  var levelMinizRatios: array[3, seq[float]]
  for i in 0 .. 2:
    levelRatios[i] = @[]
    levelZippyRatios[i] = @[]
    levelMinizRatios[i] = @[]

  for path in files:
    let data = readFileBytes(path)
    if data.len == 0: continue
    let name = path.extractFilename()
    let cls = fileClass(name)
    for li, lvl in [1, 6, 9]:
      var opts = defaultCodecOptions()
      opts.level = CompressionLevel(lvl)
      let comp = ldCodec.compress(data, opts)
      var decOpts = defaultCodecOptions()
      decOpts.expectedSize = uint64(data.len)

      var outFast = newSeq[byte](data.len)
      let fastMs = timeMs(runs, proc() =
        let n = inflateFast2Into(comp, outFast, data.len)
        doAssert n == data.len)
      doAssert outFast == data, "fast2 mismatch: " & name & " L" & $lvl

      var outLib = newSeq[byte](data.len)
      let libMs = timeMs(runs, proc() =
        discard ldCodec.decompressInto(comp, outLib, decOpts))
      doAssert outLib == data, "libdeflate mismatch: " & name & " L" & $lvl

      var outZippy: seq[byte] = @[]
      let zippyMs = timeMs(runs, proc() =
        outZippy = zippy.uncompress(comp, dataFormat = dfDeflate))
      doAssert outZippy == data, "zippy mismatch: " & name & " L" & $lvl

      let minizRes = minizDecompressBytes(minizExe, comp, path, runs)
      let minizMs = minizRes.ms
      doAssert minizRes.outputBytes == data.len,
        "miniz_oxide output size mismatch: " & name & " L" & $lvl

      let ratio = if libMs > 0.0: fastMs / libMs else: 0.0
      let fastZippyRatio = if zippyMs > 0.0: fastMs / zippyMs else: 0.0
      let fastMinizRatio = if minizMs > 0.0: fastMs / minizMs else: 0.0
      let zippyLibRatio = if libMs > 0.0: zippyMs / libMs else: 0.0
      let minizLibRatio = if libMs > 0.0: minizMs / libMs else: 0.0
      let key = cls & ":" & $lvl
      if not classRatios.hasKey(key): classRatios[key] = @[]
      classRatios[key].add(ratio)
      if not classZippyRatios.hasKey(key): classZippyRatios[key] = @[]
      classZippyRatios[key].add(fastZippyRatio)
      if not classMinizRatios.hasKey(key): classMinizRatios[key] = @[]
      classMinizRatios[key].add(fastMinizRatio)
      levelRatios[li].add(ratio)
      levelZippyRatios[li].add(fastZippyRatio)
      levelMinizRatios[li].add(fastMinizRatio)
      echo fmt"{name:<18} L{lvl} fast2={fastMs:7.3f} ms libdeflate={libMs:7.3f} ms zippy={zippyMs:7.3f} ms miniz_oxide={minizMs:7.3f} ms fast2/lib={ratio:5.2f}x fast2/zippy={fastZippyRatio:5.2f}x fast2/miniz={fastMinizRatio:5.2f}x"
      lines.add(fmt"{cls},{name},{lvl},{fastMs:.4f},{libMs:.4f},{zippyMs:.4f},{minizMs:.4f},{ratio:.4f},{fastZippyRatio:.4f},{fastMinizRatio:.4f},{zippyLibRatio:.4f},{minizLibRatio:.4f},{data.len}")

  echo "--- per class (geometric mean) ---"
  let classOrder = ["text", "binary", "json-csv", "tar", "compressed"]
  for cls in classOrder:
    for li, lvl in [1, 6, 9]:
      let key = cls & ":" & $lvl
      if not classRatios.hasKey(key): continue
      let g = geoMean(classRatios[key])
      let gz = geoMean(classZippyRatios[key])
      let gm = geoMean(classMinizRatios[key])
      echo fmt"[{cls:<10}] L{lvl} dec={g:5.2f}x fast2/zippy={gz:5.2f}x fast2/miniz={gm:5.2f}x"
      lines.add(fmt"{cls},ALL,{lvl},,,,,{g:.4f},{gz:.4f},{gm:.4f},,,")
  echo "--- overall (geometric mean of per-file ratios) ---"
  for li, lvl in [1, 6, 9]:
    let g = geoMean(levelRatios[li])
    let gz = geoMean(levelZippyRatios[li])
    let gm = geoMean(levelMinizRatios[li])
    echo fmt"ALL L{lvl} dec={g:5.2f}x fast2/zippy={gz:5.2f}x fast2/miniz={gm:5.2f}x"
    lines.add(fmt"ALL,ALL,{lvl},,,,,{g:.4f},{gz:.4f},{gm:.4f},,,")
  let csvPath = parseStrArg("csv", "")
  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
