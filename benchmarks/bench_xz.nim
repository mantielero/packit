## Reproducible pure-Nim XZ benchmark (median wall time, deterministic data).
##
## Uses a fixed mixed text/binary/random dataset generated in memory so the
## numbers are reproducible without external tools or corpus files.
##
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz.nim
##   ... --runs:5 --levels:0,1,3,6,9 --size:4194304

import std/[algorithm, os, strutils]
import bench_timing
import packit

const
  DefaultSize = 4 * 1024 * 1024
  DefaultRuns = 5

proc median(values: var seq[float]): float =
  values.sort()
  values[values.len div 2]

proc makeData(size: int): seq[byte] =
  result = newSeqOfCap[byte](size)
  var rng = 0x9E3779B9'u32
  proc next(): uint32 =
    rng = rng xor (rng shl 13)
    rng = rng xor (rng shr 17)
    rng = rng xor (rng shl 5)
    rng
  var record = 0
  var ramp = 0'u8
  while result.len < size:
    case record mod 5
    of 0, 1:
      let line = "record " & $record & ": packit pure-Nim xz benchmark line; " &
                 "the quick brown fox jumps over the lazy dog\n"
      let n = min(line.len, size - result.len)
      for i in 0 ..< n:
        result.add(byte(line[i]))
    of 2:
      let n = min(96, size - result.len)
      for i in 0 ..< n:
        result.add(byte((int(ramp) + i * 3 + record) and 0xFF))
      ramp = byte((int(ramp) + 7) and 0xFF)
    of 3:
      # Short repeats exercise matches across LZMA2 chunks.
      let chunk = "abc123abc123abc123XYZ"
      let n = min(chunk.len * 4, size - result.len)
      for i in 0 ..< n:
        result.add(byte(chunk[i mod chunk.len]))
    else:
      let n = min(64, size - result.len)
      for _ in 0 ..< n:
        result.add(byte(next() and 0xFF'u32))
    inc record

proc parseArg(name: string; defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

when isMainModule:
  let size = max(4096, parseInt(parseArg("size", $DefaultSize)))
  let runs = max(1, parseInt(parseArg("runs", $DefaultRuns)))
  var levels: seq[int] = @[]
  for part in parseArg("levels", "0,1,3,6,9").split(','):
    levels.add parseInt(part)

  let data = makeData(size)
  let decOpts = defaultXzDecodeOptions()
  echo "level,input_bytes,compressed_bytes,ratio,compress_ms," &
       "decompress_ms,compress_mbps,decompress_mbps"
  for level in levels:
    var opts = defaultXzOptions()
    opts.level = level
    let compressed = xzCompress(data, opts)
    doAssert xzDecompress(compressed, decOpts) == data
    discard xzCompress(data, opts) # warm-up
    discard xzDecompress(compressed, decOpts)

    var cTimes: seq[float] = @[]
    var dTimes: seq[float] = @[]
    for _ in 0 ..< runs:
      var t0 = wallSeconds()
      let c = xzCompress(data, opts)
      cTimes.add((wallSeconds() - t0) * 1000.0)
      t0 = wallSeconds()
      let d = xzDecompress(c, decOpts)
      dTimes.add((wallSeconds() - t0) * 1000.0)
      doAssert d == data
    let cMed = median(cTimes)
    let dMed = median(dTimes)
    let ratio = compressed.len.float / data.len.float
    let cMbps = data.len.float / (cMed / 1000.0) / (1024.0 * 1024.0)
    let dMbps = data.len.float / (dMed / 1000.0) / (1024.0 * 1024.0)
    echo level, ",", data.len, ",", compressed.len, ",",
      formatFloat(ratio, ffDecimal, 4), ",",
      formatFloat(cMed, ffDecimal, 2), ",",
      formatFloat(dMed, ffDecimal, 2), ",",
      formatFloat(cMbps, ffDecimal, 2), ",",
      formatFloat(dMbps, ffDecimal, 2)
