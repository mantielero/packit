## Streaming compression benchmark over the real corpus (Task C).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Run (release/ORC, median 9):
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_stream_compress.nim
##
## Measures the bounded-memory incremental gzip path
## (`gzipCompressToStream` -> streaming `DeflateCompressor`, fixed
## Huffman + hash chains) against the whole-buffer one-shot gzip path
## (`gzipCompress` -> `deflateDynCompress`, exact stored/fixed/dynamic
## choice) and a direct libdeflate one-shot reference. Every streaming
## output is round-trip verified. This is the committed before/after
## instrument for the streaming matcher work and for the future
## dynamic-block streaming port (C-stream-2).
import std/[os, times, algorithm, strformat, streams]
import packit
import packit/codecs/libdeflate_deflate as ld

const CorpusDir = "benchmarks/corpus"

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

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  let ldCodec = newLibdeflateCodec()
  let runs = 9
  echo "file                 stream_ms  oneshot_ms  libdeflate_ms  s/one  s/ld   stream_B  oneshot_B  size_ratio"
  for path in files:
    let dataStr = readFile(path)
    if dataStr.len == 0:
      continue
    let data = cast[seq[byte]](dataStr)
    let name = splitFile(path).name & splitFile(path).ext

    # One-shot whole-buffer gzip (dynamic engine).
    var oneGz: seq[byte] = @[]
    let oneMs = timeMs(runs, proc() =
      oneGz = gzipCompress(data, CompressionLevel(6)))
    doAssert gzipDecompress(oneGz) == data, "oneshot gzip roundtrip: " & name

    # Incremental bounded-memory streaming gzip (DeflateCompressor).
    var streamGzStr = ""
    let streamMs = timeMs(runs, proc() =
      let inp = newStringStream(dataStr)
      let outp = newStringStream()
      discard gzipCompressToStream(inp, outp, CompressionLevel(6))
      streamGzStr = outp.data)
    let streamGz = cast[seq[byte]](streamGzStr)
    doAssert gzipDecompress(streamGz) == data, "stream gzip roundtrip: " & name

    # libdeflate one-shot raw deflate reference (time + approximate size).
    var decOpts = defaultCodecOptions()
    decOpts.level = CompressionLevel(6)
    var ldRaw: seq[byte] = @[]
    let ldMs = timeMs(runs, proc() =
      ldRaw = ldCodec.compress(data, decOpts))

    let sOne = if oneMs > 0.0: streamMs / oneMs else: 0.0
    let sLd = if ldMs > 0.0: streamMs / ldMs else: 0.0
    let sizeRatio = if oneGz.len > 0: float(streamGz.len) / float(oneGz.len) else: 0.0
    echo fmt"{name:<20} {streamMs:8.2f}  {oneMs:9.2f}  {ldMs:13.2f}  {sOne:5.2f}  {sLd:5.2f}  {streamGz.len:8}  {oneGz.len:9}  {sizeRatio:9.3f}"
  echo "STREAM_COMPRESS_DONE"
