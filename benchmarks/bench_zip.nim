## Simple ZIP benchmarks for packit.
##
## Run with:
##   nim c -r --mm:orc -d:release --path:src benchmarks/bench_zip.nim

import std/times
import std/strformat
import std/os
import packit

proc makePayload(size: int; pattern: string): seq[byte] =
  result = newSeq[byte](size)
  if pattern.len == 0:
    return
  for i in 0 ..< size:
    result[i] = byte(pattern[i mod pattern.len])

proc benchOnce(label: string; level: int; payload: seq[byte]; iterations: int) =
  let c = newDeflateCodec()
  var opts = defaultCodecOptions()
  opts.level = CompressionLevel(level)

  let t0 = cpuTime()
  var compressedLen = 0
  for _ in 0 ..< iterations:
    let compressed = c.compress(payload, opts)
    compressedLen = compressed.len
  let t1 = cpuTime()

  var decompressedLen = 0
  let compressed = c.compress(payload, opts)
  let t2 = cpuTime()
  for _ in 0 ..< iterations:
    let outp = c.decompress(compressed)
    decompressedLen = outp.len
  let t3 = cpuTime()

  let compMs = (t1 - t0) * 1000.0 / float(iterations)
  let decompMs = (t3 - t2) * 1000.0 / float(iterations)
  let ratio =
    if compressedLen == 0: 0.0
    else: float(payload.len) / float(compressedLen)
  echo fmt"{label} level={level} size={payload.len} compressed={compressedLen} ratio={ratio:.2f}x comp={compMs:.3f}ms decomp={decompMs:.3f}ms"

when isMainModule:
  let text = makePayload(256 * 1024, "The quick brown fox jumps over the lazy dog. 0123456789\n")
  let binary = block:
    var b = newSeq[byte](256 * 1024)
    for i in 0 ..< b.len:
      b[i] = byte((i * 31 + 7) mod 256)
    b

  echo "packit zip/deflate benchmark"
  for lvl in [0, 1, 6, 9]:
    benchOnce("text   ", lvl, text, 10)
  for lvl in [0, 1, 6, 9]:
    benchOnce("binary ", lvl, binary, 10)

  # Zip container micro-benchmark
  let tmp = getTempDir() / "packit_bench.zip"
  let t0 = cpuTime()
  var w = newZipFileWriter(tmp)
  for i in 0 ..< 200:
    let name = "file_" & $i & ".txt"
    w.addEntry(name, text)
  w.close()
  let t1 = cpuTime()
  let z = openZipFile(tmp)
  var total = 0
  for e in z.getEntries():
    if e.kind == ekFile:
      total += z.readEntryData(e.name).len
  let t2 = cpuTime()
  removeFile(tmp)
  echo fmt"zip container: 200 entries x {text.len}B write={(t1-t0)*1000.0:.2f}ms read={(t2-t1)*1000.0:.2f}ms total={total}"
