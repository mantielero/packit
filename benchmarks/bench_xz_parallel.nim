## Reproducible XZ block-parallelism benchmark (warm median, deterministic
## data). Compares sequential (workers=1) with parallel block encoding and
## memory decoding, verifies byte-for-byte identical output and roundtrip.
## Run with release/ORC and --threads:on:
##   nim c -r -d:release --mm:orc --threads:on --path:src \
##     benchmarks/bench_xz_parallel.nim --blocks:2MiB --workers:4 --level:1

import std/[algorithm, os, strutils]
import bench_timing
import packit

proc parseArg(name: string; defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

proc parseSize(s: string): int =
  var v = s.strip().toLowerAscii()
  var mult = 1
  if v.endsWith("kib") or v.endsWith("kb"):
    mult = 1024
    v = v[0 ..< v.len - (if v.endsWith("kib"): 3 else: 2)]
  elif v.endsWith("mib") or v.endsWith("mb"):
    mult = 1024 * 1024
    v = v[0 ..< v.len - (if v.endsWith("mib"): 3 else: 2)]
  parseInt(v) * mult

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
      let line = "record " & $record & ": packit pure-Nim xz parallel line; " &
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
      let chunk = "abc123abc123abc123XYZ"
      let n = min(chunk.len * 4, size - result.len)
      for i in 0 ..< n:
        result.add(byte(chunk[i mod chunk.len]))
    else:
      let n = min(64, size - result.len)
      for _ in 0 ..< n:
        result.add(byte(next() and 0xFF'u32))
    inc record

when isMainModule:
  let size = parseSize(parseArg("size", "16MiB"))
  let blockSize = uint64(parseSize(parseArg("blocks", "2MiB")))
  let levels = block:
    var res: seq[int] = @[]
    for part in parseArg("level", "6").split(','):
      res.add parseInt(part)
    res
  let workerList = block:
    var res: seq[int] = @[1]
    for part in parseArg("workers", "1,2,4").split(','):
      let w = parseInt(part)
      if w notin res:
        res.add w
    res
  let runs = max(1, parseInt(parseArg("runs", "5")))
  let dictArg = parseSize(parseArg("dict", "0"))
  let data = makeData(size)
  echo "level,workers,input_bytes,block_bytes,compressed_bytes," &
       "compress_ms,decompress_ms,compress_speedup,decompress_speedup"

  for level in levels:
    var baseOpts = defaultXzOptions()
    baseOpts.level = level
    baseOpts.blockSize = blockSize
    if dictArg > 0:
      baseOpts.dictionarySize = uint32(dictArg)
    baseOpts.workers = 1
    let baselineComp = xzCompress(data, baseOpts)
    doAssert xzDecompress(baselineComp) == data

    # Validate every configuration once before timing.
    for workers in workerList:
      var opts = baseOpts
      opts.workers = workers
      let comp = xzCompress(data, opts)
      doAssert comp == baselineComp,
        "parallel compression output differs from sequential"
      var decOpts = defaultXzDecodeOptions()
      decOpts.workers = workers
      doAssert xzDecompress(comp, decOpts) == data

    let nCfg = workerList.len
    var cTimes = newSeq[seq[float]](nCfg)
    var dTimes = newSeq[seq[float]](nCfg)
    # Warm up every configuration.
    for ci in 0 ..< nCfg:
      var opts = baseOpts
      opts.workers = workerList[ci]
      var decOpts = defaultXzDecodeOptions()
      decOpts.workers = workerList[ci]
      discard xzCompress(data, opts)
      discard xzDecompress(baselineComp, decOpts)
    # Interleave configurations per run so host drift affects all of them
    # similarly; the workers=1 median is the speedup reference.
    for _ in 0 ..< runs:
      for ci in 0 ..< nCfg:
        var opts = baseOpts
        opts.workers = workerList[ci]
        var decOpts = defaultXzDecodeOptions()
        decOpts.workers = workerList[ci]
        var t0 = wallSeconds()
        discard xzCompress(data, opts)
        cTimes[ci].add((wallSeconds() - t0) * 1000.0)
        t0 = wallSeconds()
        discard xzDecompress(baselineComp, decOpts)
        dTimes[ci].add((wallSeconds() - t0) * 1000.0)

    var baseC = 0.0
    var baseD = 0.0
    for ci in 0 ..< nCfg:
      if workerList[ci] == 1:
        baseC = median(cTimes[ci])
        baseD = median(dTimes[ci])
    for ci in 0 ..< nCfg:
      let cMs = median(cTimes[ci])
      let dMs = median(dTimes[ci])
      echo level, ",", workerList[ci], ",", data.len, ",", blockSize, ",",
        baselineComp.len, ",", formatFloat(cMs, ffDecimal, 3), ",",
        formatFloat(dMs, ffDecimal, 3), ",",
        formatFloat(baseC / max(cMs, 0.001), ffDecimal, 3), ",",
        formatFloat(baseD / max(dMs, 0.001), ffDecimal, 3)
