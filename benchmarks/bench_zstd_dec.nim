## Own Zstandard decoder vs libzstd (oracle) on the real corpus.
## Frames are produced by libzstd at each level; both sides decode into a
## preallocated buffer. Median of 9, release/ORC.
##
## nim c -r -d:release --mm:orc --path:src --path:tests/helpers \
##   benchmarks/bench_zstd_dec.nim [levels]

import std/[os, algorithm, strutils, math]
import bench_timing
import zstd_ref
import packit/codecs/zstd_dec

const
  Reps = 9
  Warmup = 20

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
  echo "file,level,in,zst,own_ms,libzstd_ms,ratio"
  var logSum = 0.0
  var cnt = 0
  for f in walkFiles(dir / "*"):
    let name = f.extractFilename
    let data = cast[seq[byte]](readFile(f))
    for lvl in levels:
      let z = refCompress(data, lvl)
      var a = newSeq[byte](data.len + 64)
      var b = newSeq[byte](data.len)
      doAssert zstdDecompressInto(z, a) == data.len
      doAssert a[0 ..< data.len] == data
      var to, tr: seq[float]
      for r in 0 ..< Warmup:
        discard zstdDecompressInto(z, a)
        discard refDecompressInto(b, z)
      for r in 0 ..< Reps:
        var t = wallSeconds()
        discard zstdDecompressInto(z, a)
        to.add (wallSeconds() - t) * 1000.0
        t = wallSeconds()
        discard refDecompressInto(b, z)
        tr.add (wallSeconds() - t) * 1000.0
      let mo = median(to)
      let mr = median(tr)
      logSum += ln(mo / mr)
      inc cnt
      echo name, ",", lvl, ",", data.len, ",", z.len, ",",
        formatFloat(mo, ffDecimal, 3), ",", formatFloat(mr, ffDecimal, 3), ",",
        formatFloat(mo / mr, ffDecimal, 2)
  echo "geo mean ratio (own/libzstd) = ", formatFloat(exp(logSum / cnt.float), ffDecimal, 3)

main()
