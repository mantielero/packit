## Real-corpus raw DEFLATE comparison: packit pure vs libdeflate vs zippy
## vs miniz_oxide (Rust reference helper).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Build the optional reference helper once:
##   cargo build --release --offline \
##     --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
## Run:
##   ZIPPY=$(nimble path zippy | head -n1)
##   nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" \
##     benchmarks/bench_real_codec_compare.nim
## Optional CSV / helper path:
##   ... --csv:real_codec.csv --miniz-bin:/path/to/miniz_oxide_ref
##
## Compression uses the same corpus files and levels (1/6/9) for all four
## codecs; each compression output is round-trip checked before timing is
## trusted. Decompression ratios come from `bench_inflate_fast2.nim` (same
## corpus). CRC32 uses the concatenated real corpus bytes.
import bench_timing
import miniz_ref
import std/[strutils, times, os, algorithm, strformat, math, tables]
import zippy
import packit/io
import packit/types
import packit/codecs/deflate
import packit/codecs/deflate_inflate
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

proc zippyCompress(data: seq[byte]; level: int): seq[byte] =
  if data.len == 0:
    return cast[seq[byte]](zippy.compress("", level = level, dataFormat = dfDeflate))
  cast[seq[byte]](zippy.compress(unsafeAddr data[0], data.len,
                                 level = level, dataFormat = dfDeflate))

proc zippyDecompress(data: seq[byte]): seq[byte] =
  if data.len == 0:
    return cast[seq[byte]](zippy.uncompress("", dataFormat = dfDeflate))
  cast[seq[byte]](zippy.uncompress(unsafeAddr data[0], data.len,
                                   dataFormat = dfDeflate))

type
  Ratios = object
    packitTime: seq[float]
    zippyTime: seq[float]
    minizTime: seq[float]
    packitSize: seq[float]
    zippySize: seq[float]
    minizSize: seq[float]

proc add(a: var Ratios; pt, zt, mt, ps, zs, ms: float) =
  a.packitTime.add(pt)
  a.zippyTime.add(zt)
  a.minizTime.add(mt)
  a.packitSize.add(ps)
  a.zippySize.add(zs)
  a.minizSize.add(ms)

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()

  let runs = 9
  let minizExe = resolveMinizRef(parseStrArg("miniz-bin", ""))
  let packitCodec = newDeflateCodec()
  let ldCodec = newLibdeflateCodec()
  var lines = @["class,file,level,packit_comp_ms,lib_comp_ms,zippy_comp_ms,miniz_comp_ms,packit_over_lib_time,zippy_over_lib_time,miniz_over_lib_time,packit_bytes,lib_bytes,zippy_bytes,miniz_bytes,packit_over_lib_size,zippy_over_lib_size,miniz_over_lib_size"]
  var classRatios = initTable[string, Ratios]()
  var levelRatios: array[3, Ratios]
  var concatCorpus: seq[byte] = @[]

  for path in files:
    let data = readFileBytes(path)
    if data.len == 0: continue
    concatCorpus.add(data)
    let name = path.extractFilename()
    let cls = fileClass(name)
    for li, lvl in [1, 6, 9]:
      var opts = defaultCodecOptions()
      opts.level = CompressionLevel(lvl)
      var decOpts = defaultCodecOptions()
      decOpts.expectedSize = uint64(data.len)

      var packitOut, libOut, zippyOut: seq[byte]
      let packitMs = timeMs(runs, proc() =
        packitOut = packitCodec.compress(data, opts))
      let libMs = timeMs(runs, proc() =
        libOut = ldCodec.compress(data, opts))
      let zippyMs = timeMs(runs, proc() =
        zippyOut = zippyCompress(data, lvl))
      let minizRes = minizCompress(minizExe, path, lvl, runs)
      let minizMs = minizRes.ms
      let minizOutLen = minizRes.outputBytes

      # Correctness: all outputs must round-trip to the original.
      var checkBuf = newSeqUninit[byte](data.len)
      doAssert inflateInto(packitOut, checkBuf, uint64 data.len, uint64 data.len) == data.len
      doAssert checkBuf == data
      doAssert ldCodec.decompressInto(libOut, checkBuf, decOpts) == data.len
      doAssert checkBuf == data
      doAssert zippyDecompress(zippyOut) == data

      let pt = if libMs > 0.0: packitMs / libMs else: 0.0
      let zt = if libMs > 0.0: zippyMs / libMs else: 0.0
      let mt = if libMs > 0.0: minizMs / libMs else: 0.0
      let ps = if libOut.len > 0: float(packitOut.len) / float(libOut.len) else: 0.0
      let zs = if libOut.len > 0: float(zippyOut.len) / float(libOut.len) else: 0.0
      let ms = if libOut.len > 0: float(minizOutLen) / float(libOut.len) else: 0.0
      let key = cls & ":" & $lvl
      if not classRatios.hasKey(key): classRatios[key] = Ratios()
      classRatios[key].add(pt, zt, mt, ps, zs, ms)
      levelRatios[li].add(pt, zt, mt, ps, zs, ms)
      echo fmt"{name:<18} L{lvl} packit={packitMs:7.3f} ms libdeflate={libMs:7.3f} ms zippy={zippyMs:7.3f} ms miniz_oxide={minizMs:7.3f} ms  packit/lib={pt:5.2f}x zippy/lib={zt:5.2f}x miniz/lib={mt:5.2f}x  size packit/lib={ps:5.3f}x zippy/lib={zs:5.3f}x miniz/lib={ms:5.3f}x"
      lines.add(fmt"{cls},{name},{lvl},{packitMs:.4f},{libMs:.4f},{zippyMs:.4f},{minizMs:.4f},{pt:.4f},{zt:.4f},{mt:.4f},{packitOut.len},{libOut.len},{zippyOut.len},{minizOutLen},{ps:.4f},{zs:.4f},{ms:.4f}")

  echo "--- compression per class (geometric mean vs libdeflate) ---"
  let classOrder = ["text", "binary", "json-csv", "tar", "compressed"]
  for cls in classOrder:
    for li, lvl in [1, 6, 9]:
      let key = cls & ":" & $lvl
      if not classRatios.hasKey(key): continue
      let a = classRatios[key]
      let pT = geoMean(a.packitTime)
      let zT = geoMean(a.zippyTime)
      let mT = geoMean(a.minizTime)
      let pS = geoMean(a.packitSize)
      let zS = geoMean(a.zippySize)
      let mS = geoMean(a.minizSize)
      echo fmt"[{cls:<10}] L{lvl} time packit/lib={pT:5.2f}x zippy/lib={zT:5.2f}x miniz/lib={mT:5.2f}x  size packit/lib={pS:5.3f}x zippy/lib={zS:5.3f}x miniz/lib={mS:5.3f}x"
      lines.add(fmt"{cls},ALL,{lvl},,,,,{pT:.4f},{zT:.4f},{mT:.4f},,,,,{pS:.4f},{zS:.4f},{mS:.4f}")
  echo "--- compression overall (geometric mean of per-file ratios) ---"
  for li, lvl in [1, 6, 9]:
    let a = levelRatios[li]
    echo fmt"ALL L{lvl} time packit/lib={geoMean(a.packitTime):5.2f}x zippy/lib={geoMean(a.zippyTime):5.2f}x miniz/lib={geoMean(a.minizTime):5.2f}x  size packit/lib={geoMean(a.packitSize):5.3f}x zippy/lib={geoMean(a.zippySize):5.3f}x miniz/lib={geoMean(a.minizSize):5.3f}x"
    lines.add(fmt"ALL,ALL,{lvl},,,,,{geoMean(a.packitTime):.4f},{geoMean(a.zippyTime):.4f},{geoMean(a.minizTime):.4f},,,,,{geoMean(a.packitSize):.4f},{geoMean(a.zippySize):.4f},{geoMean(a.minizSize):.4f}")

  # CRC32 over the concatenated real corpus.
  var sinkA, sinkB: uint32
  let packitCrcMs = timeMs(runs, proc() = sinkA = crc32(concatCorpus))
  let libCrcMs = timeMs(runs, proc() = sinkB = ld.libdeflateCrc32(0'u32, concatCorpus))
  doAssert sinkA == sinkB
  let crcRatio = if libCrcMs > 0.0: packitCrcMs / libCrcMs else: 0.0
  echo fmt"CRC32 real corpus ({concatCorpus.len} bytes): packit={packitCrcMs:.3f} ms libdeflate={libCrcMs:.3f} ms ratio={crcRatio:.2f}x"
  lines.add(@["CRC32", "ALL", "0", fmt"{packitCrcMs:.4f}",
             fmt"{libCrcMs:.4f}", "", "", fmt"{crcRatio:.4f}", "", "", "",
             "", "", "", "", "", ""].join(","))

  let csvPath = parseStrArg("csv", "")
  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
