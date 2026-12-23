## Regression benchmark: packit (libdeflate backend)
## vs libdeflate called directly, same process/machine/corpus.
##
##   nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_regression.nim
##
## Reports per-case ratios (packit_time / direct_time) and checks that
## packit produces the same bytes/CRC as libdeflate. Acceptance thresholds
## from the roadmap review: compress/decompress <= 1.1x direct libdeflate
## at equal size; CRC32 <= 1.2x. Exits non-zero if a threshold is exceeded
## so CI can gate on it.
##
## The direct side calls the libdeflate C API directly (no packit codec
## wrapper) with the same fresh-buffer semantics as packit, so the ratio
## measures packit overhead rather than codec-vs-codec noise. Timings
## warm up both sides, run interleaved alternating samples, repeat each
## call enough to fill a ~10 ms slot and compare the medians.

import bench_timing
import std/[algorithm, math, random, strformat]
import packit
import packit/codecs/libdeflate_deflate as ld
import packit/codecs/crc32_fast

when not (defined(packitLibdeflate) or defined(packitLibdeflateSystem)):
  {.error: "bench_regression compares the libdeflate backend; build with -d:packitLibdeflate or -d:packitLibdeflateSystem".}

when defined(windows):
  {.passL: "libdeflate.lib".}
else:
  {.passL: "-ldeflate".}

type
  CDeflateCompressor {.importc: "struct libdeflate_compressor",
                       incompleteStruct, header: "libdeflate.h".} = object
  CDeflateDecompressor {.importc: "struct libdeflate_decompressor",
                         incompleteStruct, header: "libdeflate.h".} = object

proc cAllocCompressor(level: cint): ptr CDeflateCompressor
  {.cdecl, importc: "libdeflate_alloc_compressor", header: "libdeflate.h".}
proc cFreeCompressor(c: ptr CDeflateCompressor)
  {.cdecl, importc: "libdeflate_free_compressor", header: "libdeflate.h".}
proc cDeflateCompress(c: ptr CDeflateCompressor; inl: ptr byte; inLen: csize_t;
                      outl: ptr byte; outCap: csize_t): csize_t
  {.cdecl, importc: "libdeflate_deflate_compress", header: "libdeflate.h".}
proc cDeflateCompressBound(c: ptr CDeflateCompressor; inLen: csize_t): csize_t
  {.cdecl, importc: "libdeflate_deflate_compress_bound", header: "libdeflate.h".}
proc cAllocDecompressor(): ptr CDeflateDecompressor
  {.cdecl, importc: "libdeflate_alloc_decompressor", header: "libdeflate.h".}
proc cFreeDecompressor(d: ptr CDeflateDecompressor)
  {.cdecl, importc: "libdeflate_free_decompressor", header: "libdeflate.h".}
proc cDeflateDecompress(d: ptr CDeflateDecompressor; inl: ptr byte; inLen: csize_t;
                        outl: ptr byte; outCap: csize_t; actualOut: ptr csize_t): cint
  {.cdecl, importc: "libdeflate_deflate_decompress", header: "libdeflate.h".}

const
  MinSampleSeconds = 0.010
  SampleCount = 9
  MaxInner = 10000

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

proc timeInner(body: proc() {.closure.}; inner: int): float =
  ## Average seconds per call over `inner` calls.
  let t0 = wallSeconds()
  for _ in 0 ..< inner:
    body()
  (wallSeconds() - t0) / float(inner)

proc measurePair(packitBody, directBody: proc() {.closure.};
                 kind: string): tuple[packitMs, directMs: float] =
  # Warm both paths, then pick an inner repetition count so each timed
  # slot lasts at least MinSampleSeconds.
  discard timeInner(packitBody, 1)
  discard timeInner(directBody, 1)
  var inner = 1
  while true:
    let p = timeInner(packitBody, inner)
    let d = timeInner(directBody, inner)
    let slow = max(p, d)
    if slow * float(inner) >= MinSampleSeconds or inner >= MaxInner:
      break
    let target = int(ceil(MinSampleSeconds / max(slow, 1.0e-6)))
    inner = min(MaxInner, max(inner * 2, target))

  var packitSamples: seq[float] = @[]
  var directSamples: seq[float] = @[]
  for s in 0 ..< SampleCount:
    # Alternate order each sample to cancel drift/frequency-ramp bias.
    if (s and 1) == 0:
      packitSamples.add(timeInner(packitBody, inner))
      directSamples.add(timeInner(directBody, inner))
    else:
      directSamples.add(timeInner(directBody, inner))
      packitSamples.add(timeInner(packitBody, inner))
  let pMed = median(packitSamples) * 1000.0
  let dMed = median(directSamples) * 1000.0
  if kind.len > 0:
    echo fmt"{kind}: packit={pMed:.3f}ms direct={dMed:.3f}ms " &
      fmt"ratio={(if dMed > 0: pMed / dMed else: 0.0):.3f} inner={inner}"
  (pMed, dMed)

var failures = 0

proc checkRatio(label: string; packitMs, directMs: float; threshold: float) =
  let ratio = if directMs > 0: packitMs / directMs else: 0.0
  let ok = ratio <= threshold
  if not ok:
    inc failures
  let state = if ok: "OK" else: "FAIL"
  echo fmt"{label}: packit={packitMs:.3f}ms direct={directMs:.3f}ms ratio={ratio:.3f} (limit {threshold}) {state}"

proc fail(label: string) =
  inc failures
  echo label & " FAIL"

proc runCase(kind: string; size: int) =
  let payload = makePayload(kind, size)
  let codec = newLibdeflateCodec()
  var compOpts = defaultCodecOptions()
  var decOpts = defaultCodecOptions()
  decOpts.expectedSize = uint64(payload.len)

  let directComp = cAllocCompressor(cint(clamp(int(compOpts.level), -1, 12)))
  let directDecomp = cAllocDecompressor()
  if directComp == nil or directDecomp == nil:
    quit("failed to allocate libdeflate contexts")
  defer:
    cFreeCompressor(directComp)
    cFreeDecompressor(directDecomp)

  let bound = int(cDeflateCompressBound(directComp, csize_t(payload.len)))
  let srcPtr = if payload.len == 0: nil else: unsafeAddr payload[0]
  var packitComp: seq[byte] = @[]
  var directCompBuf: seq[byte] = @[]

  proc packitCompress() =
    packitComp = codec.compress(payload, compOpts)
  proc directCompress() =
    directCompBuf = newSeq[byte](bound)
    let n = cDeflateCompress(directComp, srcPtr, csize_t(payload.len),
                             addr directCompBuf[0], csize_t(bound))
    doAssert n != 0
    directCompBuf.setLen(int(n))

  # Verify identical compressed size and bytes before timing.
  packitCompress()
  directCompress()
  echo fmt"case={kind} size={size} packit_bytes={packitComp.len} direct_bytes={directCompBuf.len}"
  if packitComp.len != directCompBuf.len:
    fail(fmt"{kind} SIZE MISMATCH packit={packitComp.len} direct={directCompBuf.len}")
  elif packitComp.len > 0 and
      not equalMem(addr packitComp[0], addr directCompBuf[0], packitComp.len):
    fail(fmt"{kind} CONTENT MISMATCH")

  # Decompression uses a stable copy of the compressed stream.
  let stream = @packitComp
  let streamPtr = if stream.len == 0: nil else: unsafeAddr stream[0]

  proc packitDecompress() =
    discard codec.decompress(stream, decOpts)
  proc directDecompress() =
    var dst = newSeqUninit[byte](payload.len)
    var actual: csize_t = 0
    let dstPtr = if payload.len == 0: nil else: addr dst[0]
    let rc = cDeflateDecompress(directDecomp, streamPtr, csize_t(stream.len),
                                dstPtr, csize_t(payload.len), addr actual)
    doAssert rc == 0 and int(actual) == payload.len

  # Verify both decompression paths return the original payload.
  if codec.decompress(stream, decOpts) != payload:
    fail(fmt"{kind} PACKIT DECOMPRESS MISMATCH")
  block:
    var dst = newSeqUninit[byte](payload.len)
    var actual: csize_t = 0
    let dstPtr = if payload.len == 0: nil else: addr dst[0]
    let rc = cDeflateDecompress(directDecomp, streamPtr, csize_t(stream.len),
                                dstPtr, csize_t(payload.len), addr actual)
    if rc != 0 or int(actual) != payload.len or dst != payload:
      fail(fmt"{kind} DIRECT DECOMPRESS MISMATCH")

  let compTimes = measurePair(packitCompress, directCompress, "")
  checkRatio(kind & " compress", compTimes.packitMs, compTimes.directMs, 1.1)
  let decompTimes = measurePair(packitDecompress, directDecompress, "")
  checkRatio(kind & " decompress", decompTimes.packitMs, decompTimes.directMs, 1.1)

proc crcCase() =
  var data = newSeq[byte](16 * 1024 * 1024)
  for i in 0 ..< data.len:
    data[i] = byte((i * 31 + 7) and 0xff)
  let packitCrc = crc32(data)
  let directCrc = ld.libdeflateCrc32(0'u32, data)
  var sink: uint32
  if packitCrc != directCrc:
    fail(fmt"crc32 16MiB VALUE MISMATCH packit={packitCrc:#x} direct={directCrc:#x}")
  proc packitCrcBody() =
    sink = crc32(data)
  proc directCrcBody() =
    sink = ld.libdeflateCrc32(0'u32, data)
  let crcTimes = measurePair(packitCrcBody, directCrcBody, "")
  discard sink
  checkRatio("crc32 16MiB", crcTimes.packitMs, crcTimes.directMs, 1.2)

echo fmt"crc32_hw={crc32HardwareAvailable()} " &
  fmt"vpclmul256={crc32VpclmulAvailable()} vpclmul512={crc32Vpclmul512Available()}"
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
