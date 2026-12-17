## Direct decompression reference benchmark (plan v3, Task 0 / Annex A).
##
## Measures packit inflate against a DIRECT libdeflate call with known
## output size and preallocated buffer (no size-estimation retries).
## This is the reference measurement; bench_real_corpus.nim uses the
## same conditions for its gate.
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Run:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_direct.nim
import std/[os, monotimes, times, algorithm, strformat]
import packit/codecs/deflate_inflate
import packit/codecs/libdeflate_deflate as ld
import packit/types

proc median(vals: var seq[float]): float =
  sort(vals)
  let n = vals.len
  if n == 0: 0.0
  elif n mod 2 == 1: vals[n div 2]
  else: (vals[n div 2 - 1] + vals[n div 2]) / 2.0

template timeMedMs(body: untyped): float =
  var ts: seq[float] = @[]
  for _ in 0 ..< 9:
    let t0 = getMonoTime()
    body
    ts.add(float((getMonoTime() - t0).inMicroseconds) / 1000.0)
  median(ts)

when isMainModule:
  let files = ["text.nim.md", "binary.bin", "data.json", "sources.tar"]
  let ldCodec = newLibdeflateCodec()
  for name in files:
    let path = "benchmarks/corpus/" & name
    if not fileExists(path):
      quit("missing corpus file: " & path & " (run benchmarks/make_corpus.nim)")
    let data = cast[seq[byte]](readFile(path))
    var compOpts = defaultCodecOptions()
    compOpts.level = CompressionLevel(6)
    let compressed = ldCodec.compress(data, compOpts)

    var decOpts = defaultCodecOptions()
    decOpts.expectedSize = uint64(data.len)

    var outPackit = newSeq[byte](data.len)
    let packitMs = timeMedMs:
      let n = inflateInto(compressed, outPackit, uint64(data.len))
      doAssert n == data.len
    doAssert outPackit == data

    var outLd = newSeq[byte](data.len)
    let ldMs = timeMedMs:
      discard ldCodec.decompressInto(compressed, outLd, decOpts)
    doAssert outLd == data

    let ratio = if ldMs > 0: packitMs / ldMs else: 0.0
    echo fmt"{name:<16} packit={packitMs:7.2f} ms  libdeflate={ldMs:7.2f} ms  ratio={ratio:5.2f}x"
