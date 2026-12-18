## libzstd baseline on the real corpus (the target the own zstd codec is
## measured against). Median of 9, reused contexts, preallocated output.
##
## nim c -r -d:release --mm:orc --path:src --path:tests/helpers \
##   benchmarks/bench_zstd_ref.nim [levels e.g. 1,3,5,9]
## Needs PACKIT_LIBZSTD (or libzstd on the loader path) and the corpus from
## `benchmarks/make_corpus.nim`.

import std/[os, algorithm, strutils]
import bench_timing
import zstd_ref

const Reps = 9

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
  echo "libzstd ", refVersion()
  echo "file,level,in,out,ratio,comp_ms,dec_ms,comp_MBps,dec_MBps"
  for f in walkFiles(dir / "*"):
    let name = f.extractFilename
    if name.endsWith(".gz") and name != "already.gz": continue
    let data = cast[seq[byte]](readFile(f))
    for lvl in levels:
      var buf = newSeq[byte](refCompressBound(data.len))
      var out0 = 0
      var tc, td: seq[float]
      for r in 0 ..< Reps:
        let a = wallSeconds()
        out0 = refCompressInto(buf, data, lvl)
        tc.add (wallSeconds() - a) * 1000.0
      var back = newSeq[byte](data.len)
      for r in 0 ..< Reps:
        let a = wallSeconds()
        let n = refDecompressInto(back, buf.toOpenArray(0, out0 - 1))
        td.add (wallSeconds() - a) * 1000.0
        doAssert n == data.len
      let mc = median(tc)
      let md = median(td)
      let mb = data.len.float / 1e6
      echo name, ",", lvl, ",", data.len, ",", out0, ",",
        formatFloat(out0.float / data.len.float, ffDecimal, 4), ",",
        formatFloat(mc, ffDecimal, 3), ",", formatFloat(md, ffDecimal, 3), ",",
        formatFloat(mb / (mc / 1000.0), ffDecimal, 0), ",",
        formatFloat(mb / (md / 1000.0), ffDecimal, 0)

main()
