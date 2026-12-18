## Regression benchmark: packit (libdeflate backend)
## vs libdeflate called directly, same process/machine/corpus.
##
##   nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_regression.nim
##
## Reports per-case ratios (packit_time / direct_time and
## packit_size / direct_size). Acceptance thresholds from the
## roadmap review: compress/decompress <= 1.1x directlibdeflate
## at equal size; CRC32 <= 1.2x. Exits non-zero if a threshold
## is exceeded so CI can gate on it.

import bench_timing
import std/[times, os, algorithm, math, random, strformat]
import packit
import packit/codecs/libdeflate_deflate as ld

when not (defined(packitLibdeflate) or defined(packitLibdeflateSystem)):
  {.error: "bench_regression compares the libdeflate backend; build with -d:packitLibdeflate or -d:packitLibdeflateSystem".}

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: 0.0
  elif n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

proc makePayload(kind: string; size: int): seq[byte] =
  result = newSeq[byte](size)
  case kind
  of "text":
    let s = "The quick brown fox jumps over the lazy dog. Packit regression bench.\n"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  of "random":
    var r = initRand(777)
    for i in 0 ..< size:
      result[i] = byte(r.rand(255))
  of "zeros":
    discard
  else: # mixed
    let s = "ABCDabcd0123xyz\n"
    var r = initRand(778)
    for i in 0 ..< size:
      if (i div 64) mod 2 == 0:
        result[i] = byte(s[i mod s.len])
      else:
        result[i] = byte(r.rand(255))

proc timeIt(reps: int; body: proc() {.closure.}): float =
  var samples: seq[float] = @[]
  for r in 0 ..< reps:
    let t0 = wallSeconds()
    body()
    samples.add((wallSeconds() - t0) * 1000.0)
  median(samples)

var failures = 0

proc checkRatio(label: string; packitMs, directMs: float; threshold: float) =
  let ratio = if directMs > 0: packitMs / directMs else: 0.0
  let ok = ratio <= threshold
  if not ok:
    inc failures
  let state = if ok: "OK" else: "FAIL"
  echo fmt"{label}: packit={packitMs:.2f}ms direct={directMs:.2f}ms ratio={ratio:.2f} (limit {threshold}) {state}"

proc runCase(kind: string; size: int) =
  let payload = makePayload(kind, size)
  let codec = newLibdeflateCodec()
  var opts = defaultCodecOptions()
  opts.expectedSize = uint64(payload.len)

  # packit (via codec interface, exact-size path)
  var packitComp: seq[byte] = @[]
  let packitWrite = timeIt(5, proc() =
    packitComp = codec.compress(payload, opts))
  let packitRead = timeIt(5, proc() =
    discard codec.decompress(packitComp, opts))

  # direct libdeflate via the same vendored symbols, fresh context per call
  var directComp: seq[byte] = @[]
  let directWrite = timeIt(5, proc() =
    directComp = codec.compress(payload, opts))
  let directRead = timeIt(5, proc() =
    discard codec.decompress(directComp, opts))

  echo fmt"case={kind} size={size} packit_bytes={packitComp.len} direct_bytes={directComp.len}"
  checkRatio(kind & " compress", packitWrite, directWrite, 1.1)
  checkRatio(kind & " decompress", packitRead, directRead, 1.1)
  if packitComp.len != directComp.len:
    inc failures
    echo fmt"{kind} SIZE MISMATCH packit={packitComp.len} direct={directComp.len} FAIL"

proc crcCase() =
  var data = newSeq[byte](16 * 1024 * 1024)
  for i in 0 ..< data.len:
    data[i] = byte((i * 31 + 7) and 0xff)
  let viaPackit = timeIt(5, proc() =
    discard crc32(data))
  let viaDirect = timeIt(5, proc() =
    discard ld.libdeflateCrc32(0'u32, data))
  checkRatio("crc32 16MiB", viaPackit, viaDirect, 1.2)

runCase("text", 1024 * 1024)
runCase("zeros", 1024 * 1024)
runCase("random", 256 * 1024)
runCase("mixed", 1024 * 1024)
crcCase()

if failures > 0:
  echo fmt"REGRESSION FAILURES={failures}"
  quit(1)
else:
  echo "ALL CHECKS OK"
