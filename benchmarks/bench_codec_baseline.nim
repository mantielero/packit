## Reproducible codec baseline benchmark (median of N runs, CSV output).
##
## Compares packit's deflate codec (selected backend) against direct
## libdeflate calls in the same process. This is the Task 0 baseline for
## the "own deflate/CRC32" plan.
##
## Run:
##   nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_codec_baseline.nim
##
## Optional: --runs:5 --csv:benchmarks/baseline_codec_release_orc.csv
##
## Corpus (fixed): text, binary/random, already-compressed, repetitive,
## many small entries, one large entry.

import bench_timing
import std/[times, os, strutils, algorithm, math, random, strformat]
import packit
import packit/codecs/libdeflate_deflate as ld

when not (defined(packitLibdeflate) or defined(packitLibdeflateSystem)):
  {.error: "bench_codec_baseline compares the libdeflate backend; build with -d:packitLibdeflate or -d:packitLibdeflateSystem".}

type
  Case = object
    name: string
    kind: string
    size: int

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

proc timeMs(reps: int; body: proc() {.closure.}): float =
  var samples: seq[float] = @[]
  for _ in 0 ..< reps:
    let t0 = wallSeconds()
    body()
    samples.add((wallSeconds() - t0) * 1000.0)
  median(samples)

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

    # packit codec (selected backend)
    var packitOut: seq[byte] = @[]
    var packitCompBytes = 0
    let packitCompMs = timeMs(runs, proc() =
      packitCompBytes = 0
      for inp in inputs:
        let cpr = codec.compress(inp, opts)
        packitCompBytes += cpr.len
        packitOut = cpr
    )
    # decompress benchmark uses last compressed payload (representative)
    var lastComp = codec.compress(inputs[^1], opts)
    var decOpts = defaultCodecOptions()
    decOpts.expectedSize = uint64(inputs[^1].len)
    let packitDecompMs = timeMs(runs, proc() =
      discard codec.decompress(lastComp, decOpts)
    )

    # direct libdeflate
    let direct = newLibdeflateCodec()
    var directOut: seq[byte] = @[]
    var directCompBytes = 0
    let directCompMs = timeMs(runs, proc() =
      directCompBytes = 0
      for inp in inputs:
        let cpr = direct.compress(inp, opts)
        directCompBytes += cpr.len
        directOut = cpr
    )
    var lastDirect = direct.compress(inputs[^1], opts)
    let directDecompMs = timeMs(runs, proc() =
      discard direct.decompress(lastDirect, decOpts)
    )

    let compRatio = if directCompMs > 0.0: packitCompMs / directCompMs else: 0.0
    let decompRatio = if directDecompMs > 0.0: packitDecompMs / directDecompMs else: 0.0
    let sizeRatio = if directCompBytes > 0: float(packitCompBytes) / float(directCompBytes) else: 0.0
    let line = fmt"{c.name},{c.kind},{totalIn},{packitCompMs:.4f},{packitDecompMs:.4f},{packitCompBytes},{directCompMs:.4f},{directDecompMs:.4f},{directCompBytes},{compRatio:.4f},{decompRatio:.4f},{sizeRatio:.4f}"
    echo line
    lines.add(line)

  # CRC32 baseline (packit crc32 vs direct libdeflate crc32)
  var crcData = makePayload("binary", 16 * 1024 * 1024)
  var crcSink: uint32 = 0
  let packitCrcMs = timeMs(runs, proc() =
    crcSink = crc32(crcData)
  )
  var crcSink2: uint32 = 0
  let directCrcMs = timeMs(runs, proc() =
    crcSink2 = ld.libdeflateCrc32(0'u32, crcData)
  )
  doAssert crcSink == crcSink2
  let crcRatio = if directCrcMs > 0.0: packitCrcMs / directCrcMs else: 0.0
  let crcLine = fmt"crc32_16mib,binary,{crcData.len},{packitCrcMs:.4f},0.0,0,{directCrcMs:.4f},0.0,0,{crcRatio:.4f},0.0000,0.0000"
  echo crcLine
  lines.add(crcLine)

  if csvPath.len > 0:
    writeFile(csvPath, lines.join("\n") & "\n")
    echo "csv_written=", csvPath
