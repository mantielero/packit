## Reproducible codec baseline benchmark (median of N runs, CSV output).
##
## Compares packit's deflate codec (selected backend) against direct
## libdeflate C API calls in the same process. This is the Task 0 baseline
## for the "own deflate/CRC32" plan.
##
## Run:
##   nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_codec_baseline.nim
##
## Optional: --runs:5 --csv:benchmarks/baseline_codec_release_orc.csv
##
## Corpus (fixed): text, binary/random, already-compressed, repetitive,
## many small entries, one large entry.
##
## Each side warms up, repeats the call to fill a ~10 ms slot and runs
## alternating paired samples (order flipped each sample) so CPU frequency
## ramp or drift does not bias the packit-vs-direct ratio.

import bench_timing
import std/[os, strutils, algorithm, math, random, strformat]
import packit
import packit/codecs/libdeflate_deflate as ld
import packit/codecs/crc32_fast

when not (defined(packitLibdeflate) or defined(packitLibdeflateSystem)):
  {.error: "bench_codec_baseline compares the libdeflate backend; build with -d:packitLibdeflate or -d:packitLibdeflateSystem".}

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

type
  Case = object
    name: string
    kind: string
    size: int

const
  MinSampleSeconds = 0.010
  MaxInner = 10000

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
  of "compressed":
    # Already-compressed-like high-entropy data (hard to compress).
    var r = initRand(4242)
    for i in 0 ..< size:
      result[i] = byte(r.rand(255))
  of "repetitive":
    let s = "AAAAAAAAAABBBBBBBBBBCCCCCCCCCCDDDDDDDDDD"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  of "small":
    let s = "id=12345 name=packit status=ok\n"
    for i in 0 ..< size:
      result[i] = byte(s[i mod s.len])
  else:
    for i in 0 ..< size:
      result[i] = byte((i * 31 + 7) mod 256)

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: 0.0
  elif n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

proc timeInner(body: proc() {.closure.}; inner: int): float =
  ## Average seconds per call over `inner` calls.
  let t0 = wallSeconds()
  for _ in 0 ..< inner:
    body()
  (wallSeconds() - t0) / float(inner)

proc measurePair(runs: int; packitBody, directBody: proc() {.closure.};
                 ): tuple[packitMs, directMs: float] =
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
  for s in 0 ..< max(1, runs):
    if (s and 1) == 0:
      packitSamples.add(timeInner(packitBody, inner))
      directSamples.add(timeInner(directBody, inner))
    else:
      directSamples.add(timeInner(directBody, inner))
      packitSamples.add(timeInner(packitBody, inner))
  (median(packitSamples) * 1000.0, median(directSamples) * 1000.0)

proc parseIntArg(name, defaultVal: string): int =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return parseInt(p.split(":", 1)[1])
  parseInt(defaultVal)

proc parseStrArg(name, defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

when isMainModule:
  let runs = parseIntArg("runs", "5")
  let csvPath = parseStrArg("csv", "")
  let cases = @[
    Case(name: "text_1mib", kind: "text", size: 1024 * 1024),
    Case(name: "binary_random_1mib", kind: "binary", size: 1024 * 1024),
    Case(name: "already_compressed_1mib", kind: "compressed", size: 1024 * 1024),
    Case(name: "repetitive_1mib", kind: "repetitive", size: 1024 * 1024),
    Case(name: "small_entries_200x1kib", kind: "small", size: 1024), # repeated as many entries below
    Case(name: "large_8mib", kind: "text", size: 8 * 1024 * 1024)
  ]

  let codec = makeCodec(ccDeflate)
  var opts = defaultCodecOptions()
  opts.level = CompressionLevel(6)

  echo "backend=", codec.name
  echo "runs=", runs
  echo fmt"crc32_hw={crc32HardwareAvailable()} " &
    fmt"vpclmul256={crc32VpclmulAvailable()} vpclmul512={crc32Vpclmul512Available()}"
  let header = "case,kind,input_bytes,packit_comp_ms,packit_decomp_ms,packit_out_bytes,direct_comp_ms,direct_decomp_ms,direct_out_bytes,comp_ratio,decomp_ratio,size_ratio"
  echo header
  var lines = @[header]

  for c in cases:
    let payload = makePayload(c.kind, c.size)
    var inputs: seq[seq[byte]] = @[]
    if c.name == "small_entries_200x1kib":
      for i in 0 ..< 200:
        inputs.add(makePayload(c.kind, c.size + (i mod 17)))
    else:
      inputs.add(payload)

    var totalIn = 0
    for inp in inputs: totalIn += inp.len

    let directComp = cAllocCompressor(cint(clamp(int(opts.level), -1, 12)))
    let directDecomp = cAllocDecompressor()
    if directComp == nil or directDecomp == nil:
      quit("failed to allocate libdeflate contexts")

    # packit codec (selected backend)
    var packitOut: seq[byte] = @[]
    var packitCompBytes = 0
    proc packitCompBody() =
      packitCompBytes = 0
      for inp in inputs:
        let cpr = codec.compress(inp, opts)
        packitCompBytes += cpr.len
        packitOut = cpr

    # direct libdeflate C API (fresh output buffer per call)
    var directOut: seq[byte] = @[]
    var directCompBytes = 0
    proc directCompBody() =
      directCompBytes = 0
      for inp in inputs:
        let bound = cDeflateCompressBound(directComp, csize_t(inp.len))
        var dst = newSeq[byte](int(bound))
        let srcPtr = if inp.len == 0: nil else: unsafeAddr inp[0]
        let n = cDeflateCompress(directComp, srcPtr, csize_t(inp.len),
                                 addr dst[0], bound)
        doAssert n != 0
        dst.setLen(int(n))
        directCompBytes += dst.len
        directOut = dst

    # Verify the direct side produces identical bytes before timing.
    packitCompBody()
    directCompBody()
    doAssert packitCompBytes == directCompBytes
    doAssert packitOut == directOut
    let (packitCompMs, directCompMs) =
      measurePair(runs, packitCompBody, directCompBody)

    # Decompression benchmark uses the last compressed payload (representative).
    let lastComp = packitOut
    var decOpts = defaultCodecOptions()
    decOpts.expectedSize = uint64(inputs[^1].len)
    let compPtr = if lastComp.len == 0: nil else: unsafeAddr lastComp[0]

    proc packitDecompBody() =
      discard codec.decompress(lastComp, decOpts)
    proc directDecompBody() =
      var dst = newSeqUninit[byte](inputs[^1].len)
      let dstPtr = if inputs[^1].len == 0: nil else: addr dst[0]
      var actual: csize_t = 0
      let rc = cDeflateDecompress(directDecomp, compPtr, csize_t(lastComp.len),
                                  dstPtr, csize_t(inputs[^1].len), addr actual)
      doAssert rc == 0 and int(actual) == inputs[^1].len

    # Verify both decompression paths match the original payload.
    doAssert codec.decompress(lastComp, decOpts) == inputs[^1]
    block:
      var dst = newSeqUninit[byte](inputs[^1].len)
      let dstPtr = if inputs[^1].len == 0: nil else: addr dst[0]
      var actual: csize_t = 0
      let rc = cDeflateDecompress(directDecomp, compPtr, csize_t(lastComp.len),
                                  dstPtr, csize_t(inputs[^1].len), addr actual)
      doAssert rc == 0 and int(actual) == inputs[^1].len
      doAssert dst == inputs[^1]
    let (packitDecompMs, directDecompMs) =
      measurePair(runs, packitDecompBody, directDecompBody)

    cFreeCompressor(directComp)
    cFreeDecompressor(directDecomp)

    let compRatio = if directCompMs > 0.0: packitCompMs / directCompMs else: 0.0
    let decompRatio = if directDecompMs > 0.0: packitDecompMs / directDecompMs else: 0.0
    let sizeRatio = if directCompBytes > 0: float(packitCompBytes) / float(directCompBytes) else: 0.0
    let line = fmt"{c.name},{c.kind},{totalIn},{packitCompMs:.4f},{packitDecompMs:.4f},{packitCompBytes},{directCompMs:.4f},{directDecompMs:.4f},{directCompBytes},{compRatio:.4f},{decompRatio:.4f},{sizeRatio:.4f}"
    echo line
    lines.add(line)

  # CRC32 baseline (packit crc32 vs direct libdeflate crc32)
  var crcData = makePayload("binary", 16 * 1024 * 1024)
  var crcSink: uint32 = 0
  proc packitCrcBody() =
    crcSink = crc32(crcData)
  proc directCrcBody() =
    crcSink = ld.libdeflateCrc32(0'u32, crcData)
  let (packitCrcMs, directCrcMs) = measurePair(runs, packitCrcBody, directCrcBody)
  doAssert crc32(crcData) == ld.libdeflateCrc32(0'u32, crcData)
  discard crcSink
  let crcRatio = if directCrcMs > 0.0: packitCrcMs / directCrcMs else: 0.0
  let crcLine = fmt"crc32_16mib,binary,{crcData.len},{packitCrcMs:.4f},0.0,0,{directCrcMs:.4f},0.0,0,{crcRatio:.4f},0.0000,0.0000"
  echo crcLine
  lines.add(crcLine)

  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
