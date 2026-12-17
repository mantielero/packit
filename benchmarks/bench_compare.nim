## Quick real-corpus comparison: pure packit deflate vs zippy deflate.
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Run:
##   ZIPPY=$(nimble path zippy | head -n1)
##   nim c -r -d:release --path:src --mm:orc --path:"$ZIPPY" benchmarks/bench_compare.nim
##
## For median-of-9 compression comparison at levels 1/6/9 across packit,
## libdeflate and zippy, see benchmarks/bench_real_codec_compare.nim.

import std/[times, strformat, os, algorithm]
import packit/io
import packit/types
import packit/codecs/deflate
import zippy

const CorpusDir = "benchmarks/corpus"

type
  Case = object
    name: string
    data: seq[byte]

proc makeCases(): seq[Case] =
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  for path in files:
    let data = readFileBytes(path)
    if data.len > 0:
      result.add(Case(name: extractFilename(path), data: data))

proc benchPackit(c: Case) =
  let codec = newDeflateCodec()
  let t0 = cpuTime()
  let compressed = codec.compress(c.data)
  let t1 = cpuTime()
  var opts = defaultCodecOptions()
  opts.expectedSize = uint64(c.data.len)
  let outp = codec.decompress(compressed, opts)
  let t2 = cpuTime()
  doAssert outp == c.data
  let ratio = if c.data.len == 0: 0.0 else: compressed.len.float / c.data.len.float * 100.0
  echo fmt"packit  {c.name:16}  comp={(t1-t0)*1000:8.2f} ms  decomp={(t2-t1)*1000:8.2f} ms  size={compressed.len:8}  ratio={ratio:6.2f}%"

proc benchZippy(c: Case) =
  let t0 = cpuTime()
  let compressed = zippy.compress(c.data, dataFormat = dfDeflate)
  let t1 = cpuTime()
  let outp = zippy.uncompress(compressed, dataFormat = dfDeflate)
  let t2 = cpuTime()
  doAssert outp == c.data
  let ratio = if c.data.len == 0: 0.0 else: compressed.len.float / c.data.len.float * 100.0
  echo fmt"zippy   {c.name:16}  comp={(t1-t0)*1000:8.2f} ms  decomp={(t2-t1)*1000:8.2f} ms  size={compressed.len:8}  ratio={ratio:6.2f}%"

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  echo "Real-corpus deflate benchmark (single run, release recommended)"
  echo "-------------------------------------------------------------"
  for c in makeCases():
    benchPackit(c)
    benchZippy(c)
    echo ""
