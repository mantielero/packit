## Incremental InflateStream benchmark over the real corpus (plan v3, Task 0).
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Run:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_inflate_stream_corpus.nim
##
## Measures InflateStream (chunked input) against direct libdeflate
## decompression with known output size and preallocated buffer.
import bench_timing
import std/[os, times, algorithm, strformat]
import packit/codecs/deflate_stream
import packit/codecs/libdeflate_deflate as ld
import packit/types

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
    let t0 = wallSeconds()
    body()
    samples.add((wallSeconds() - t0) * 1000.0)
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
  for path in files:
    let data = cast[seq[byte]](readFile(path))
    if data.len == 0: continue
    let name = splitFile(path).name & splitFile(path).ext
    var compOpts = defaultCodecOptions()
    compOpts.level = CompressionLevel(6)
    let compressed = ldCodec.compress(data, compOpts)
    var decOpts = defaultCodecOptions()
    decOpts.expectedSize = uint64(data.len)

    var outStream: seq[byte] = @[]
    let streamMs = timeMs(runs, proc() =
      outStream = @[]
      var st = initInflateStream(proc(chunk: openArray[byte]) =
        let start = outStream.len
        outStream.setLen(start + chunk.len)
        if chunk.len > 0:
          copyMem(addr outStream[start], unsafeAddr chunk[0], chunk.len),
        uint64(data.len))
      # Feed in 64 KiB chunks to exercise incremental path.
      var off = 0
      while off < compressed.len:
        let n = min(64 * 1024, compressed.len - off)
        discard st.write(compressed.toOpenArray(off, off + n - 1))
        off += n
      discard st.finish()
    )
    doAssert outStream == data

    var outLd = newSeq[byte](data.len)
    let ldMs = timeMs(runs, proc() =
      discard ldCodec.decompressInto(compressed, outLd, decOpts))
    doAssert outLd == data

    let ratio = if ldMs > 0: streamMs / ldMs else: 0.0
    echo fmt"{name:<18} stream={streamMs:7.2f} ms  libdeflate={ldMs:7.2f} ms  ratio={ratio:5.2f}x"
