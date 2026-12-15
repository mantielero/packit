## Benchmark: inflateFast vs reference inflate vs libdeflate (Task A).
##
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_fast.nim
##   nim c -r -d:danger  --mm:orc --path:src benchmarks/bench_inflate_fast.nim  # reference only
##
## Fixed corpus (same payloads as bench_codec_baseline), median of 5.
## This program does not gate CI; it reports ratios for STATUS/PERFORMANCE.

import std/[times, algorithm, random, strformat]
import packit
import packit/codecs/deflate_inflate
import packit/codecs/inflate_fast
import packit/codecs/libdeflate_deflate as ld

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

proc makePayload(kind: string; size: int): seq[byte] =
  result = newSeq[byte](size)
  case kind
  of "text":
    let s = "The quick brown fox jumps over the lazy dog. Packit codec baseline.\n"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  of "binary":
    var r = initRand(1337)
    for i in 0 ..< size:
      result[i] = byte(r.rand(255))
  of "repetitive":
    let s = "AAAAAAAAAABBBBBBBBBBCCCCCCCCCCDDDDDDDDDD"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  else:
    for i in 0 ..< size:
      result[i] = byte((i * 31 + 7) mod 256)

when isMainModule:
  let cases = @[("text 1MiB", "text", 1024 * 1024),
                ("repetitive 1MiB", "repetitive", 1024 * 1024),
                ("binary 1MiB", "binary", 1024 * 1024),
                ("text 8MiB", "text", 8 * 1024 * 1024)]
  let ldCodec = newLibdeflateCodec()
  var opts = defaultCodecOptions()
  opts.level = CompressionLevel(6)
  echo "case,input_bytes,ref_out_bytes,fast_ms,ref_ms,libdeflate_ms,fast_vs_libdeflate,fast_vs_ref"
  for (name, kind, size) in cases:
    let plain = makePayload(kind, size)
    let comp = ldCodec.compress(plain, opts)
    var checkOut: seq[byte] = @[]
    let fastMs = timeMs(5, proc() =
      checkOut = inflateFast(comp))
    doAssert checkOut == plain
    let refMs = timeMs(5, proc() =
      checkOut = inflateConsumedRef(comp).output)
    doAssert checkOut == plain
    let ldMs = timeMs(5, proc() =
      checkOut = ldCodec.decompress(comp, opts))
    doAssert checkOut == plain
    let vLib = if ldMs > 0: fastMs / ldMs else: 0.0
    let vRef = if refMs > 0: fastMs / refMs else: 0.0
    echo fmt"{name},{size},{comp.len},{fastMs:.3f},{refMs:.3f},{ldMs:.3f},{vLib:.3f},{vRef:.3f}"
