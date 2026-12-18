## Own Zstandard encoder vs libzstd (oracle) on the real corpus.
## Median of 9 timed runs after warm-up, same level on both sides; reports
## time and compressed-size ratios (own / libzstd) per file and in geo mean.
##
## nim c -r -d:release --mm:orc --path:src --path:tests/helpers \
##   benchmarks/bench_zstd_enc.nim [levels]

import std/[os, algorithm, strutils, math]
import bench_timing
import zstd_ref
import packit/codecs/zstd_enc
import packit/codecs/zstd_dec

const
  Reps = 9
  Warmup = 3

proc median(xs: var seq[float]): float =
  xs.sort()
  xs[xs.len div 2]

proc main() =
  if not refAvailable():
    echo "libzstd not found (set PACKIT_LIBZSTD)"
    quit(2)
  var levels = @[1, 3, 5, 9]
  if paramCount() >= 1:
    levels = @[]
    for p in paramStr(1).split(','):
      levels.add parseInt(p)
  let dir = currentSourcePath().parentDir() / "corpus"
  echo "file,level,in,own_zst,ref_zst,size_ratio,own_ms,libzstd_ms,time_ratio"
  var logT, logS = 0.0
  var cnt = 0
  for f in walkFiles(dir / "*"):
    let name = f.extractFilename
    let data = cast[seq[byte]](readFile(f))
    for lvl in levels:
      var rb = newSeq[byte](refCompressBound(data.len))
      let own0 = zstdCompress(data, lvl, false)
      doAssert zstdDecompress(own0) == data
      doAssert refDecompress(own0, data.len + 16) == data
      let refLen = refCompressInto(rb, data, lvl)
      var to, tr: seq[float]
      for r in 0 ..< Warmup:
        discard zstdCompress(data, lvl, false)
        discard refCompressInto(rb, data, lvl)
      for r in 0 ..< Reps:
        var t = wallSeconds()
        discard zstdCompress(data, lvl, false)
        to.add (wallSeconds() - t) * 1000.0
        t = wallSeconds()
        discard refCompressInto(rb, data, lvl)
        tr.add (wallSeconds() - t) * 1000.0
      let mo = median(to)
      let mr = median(tr)
      let sr = own0.len / refLen
      logT += ln(mo / mr)
      logS += ln(sr)
      inc cnt
      echo name, ",", lvl, ",", data.len, ",", own0.len, ",", refLen, ",",
        formatFloat(sr, ffDecimal, 3), ",",
        formatFloat(mo, ffDecimal, 2), ",", formatFloat(mr, ffDecimal, 2), ",",
        formatFloat(mo / mr, ffDecimal, 2)
  echo "geo mean: time ratio ", formatFloat(exp(logT / cnt.float), ffDecimal, 3),
    ", size ratio ", formatFloat(exp(logS / cnt.float), ffDecimal, 4)

main()
