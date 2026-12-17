## Simple benchmark comparing packit deflate vs zippy deflate.
## Run: nim c -r -d:release --path:src --mm:orc benchmarks/bench_compare.nim
##
## For zip-rs/zip2 comparison, see benchmarks/bench_zip2.rs (run with cargo script / rustc).

import std/[times, strformat, random]
import packit/types
import packit/codecs/deflate
import zippy

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0: copyMem(addr result[0], unsafeAddr s[0], s.len)

type
  Case = object
    name: string
    data: seq[byte]

proc makeCases(): seq[Case] =
  var r = initRand(12345)
  var text = newSeq[byte](1024 * 1024) # 1 MiB repetitive text-like
  let pattern = bytes("The quick brown fox jumps over the lazy dog. Packit ZIP benchmark. ")
  for i in 0 ..< text.len:
    text[i] = pattern[i mod pattern.len]

  var randomData = newSeq[byte](1024 * 1024)
  for i in 0 ..< randomData.len:
    randomData[i] = byte(r.rand(255))

  var zeros = newSeq[byte](1024 * 1024)
  for i in 0 ..< zeros.len:
    zeros[i] = 0'u8

  result = @[
    Case(name: "text-1MiB", data: text),
    Case(name: "random-1MiB", data: randomData),
    Case(name: "zeros-1MiB", data: zeros),
  ]
proc benchPackit(c: Case) =
  let codec = newDeflateCodec()
  let t0 = cpuTime()
  let compressed = codec.compress(c.data)
  let t1 = cpuTime()
  var opts = defaultCodecOptions()
  opts.expectedSize = uint64(c.data.len)
  let outp = codec.decompress(compressed, opts)
  let t2 = cpuTime()
  doAssert outp.len == c.data.len
  let ratio = if c.data.len == 0: 0.0 else: compressed.len.float / c.data.len.float * 100.0
  echo fmt"packit  {c.name:12}  comp={(t1-t0)*1000:8.2f} ms  decomp={(t2-t1)*1000:8.2f} ms  size={compressed.len:8}  ratio={ratio:6.2f}%"

proc benchZippy(c: Case) =
  let t0 = cpuTime()
  let compressed = zippy.compress(c.data, dataFormat = dfDeflate)
  let t1 = cpuTime()
  let outp = zippy.uncompress(compressed, dataFormat = dfDeflate)
  let t2 = cpuTime()
  doAssert outp.len == c.data.len
  let ratio = if c.data.len == 0: 0.0 else: compressed.len.float / c.data.len.float * 100.0
  echo fmt"zippy   {c.name:12}  comp={(t1-t0)*1000:8.2f} ms  decomp={(t2-t1)*1000:8.2f} ms  size={compressed.len:8}  ratio={ratio:6.2f}%"

when isMainModule:
  echo "Deflate benchmark (release recommended)"
  echo "--------------------------------------"
  for c in makeCases():
    benchPackit(c)
    benchZippy(c)
    echo ""
