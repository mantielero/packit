## Differential and robustness tests for the own DEFLATE encoder
## (`deflate_dyn`/`deflate_mf`/`deflate_enc`/`deflate_huff`).
##
## The encoder follows libdeflate's algorithms, so with the system
## libdeflate backend enabled the compressed bytes must be identical at every level.
## Always: the output must roundtrip through the reference decoder and
## the output bound (`compressBound`) must hold. The hot paths run with
## runtime checks disabled, so inputs stress block boundaries, the
## 32 KiB window slide, tiny inputs, skewed alphabets and long runs.
import std/[unittest, random]
import packit
import packit/codecs/deflate_dyn
import packit/codecs/deflate_enc
import packit/codecs/deflate_inflate
import packit/codecs/inflate_fast
when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
  import packit/codecs/libdeflate_deflate

proc textData(n: int; seed: int64): seq[byte] =
  const words = ["the ", "quick ", "brown ", "fox ", "jumps ", "over ", "lazy ",
                 "dog ", "packit ", "codec ", "deflate\n", "stream ", "block "]
  var r = initRand(seed)
  result = newSeqOfCap[byte](n)
  while result.len < n:
    for ch in words[r.rand(words.high)]:
      if result.len < n: result.add byte(ch)

proc randomData(n: int; seed: int64): seq[byte] =
  var r = initRand(seed)
  result = newSeq[byte](n)
  for i in 0 ..< n: result[i] = byte(r.rand(255))

proc smallAlphabet(n: int; seed: int64; k: int): seq[byte] =
  var r = initRand(seed)
  result = newSeq[byte](n)
  for i in 0 ..< n: result[i] = byte(r.rand(k - 1))

proc runs(n: int; seed: int64): seq[byte] =
  var r = initRand(seed)
  result = newSeqOfCap[byte](n)
  while result.len < n:
    let b = byte(r.rand(255))
    for _ in 0 ..< r.rand(1 .. 600):
      if result.len < n: result.add b

proc farRepeats(n: int; seed: int64): seq[byte] =
  ## Random chunk repeated at distances around the window size.
  let chunk = randomData(70, seed)
  var r = initRand(seed + 1)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(r.rand(255))
  var pos = 0
  while pos + 70 < n:
    for k in 0 ..< 70: result[pos + k] = chunk[k]
    pos += 32768 + r.rand(-3 .. 3)

proc blockSwitch(n: int; seed: int64): seq[byte] =
  ## Alternates distributions so the block splitter triggers.
  let a = textData(n, seed)
  let b = randomData(n, seed + 1)
  let c = smallAlphabet(n, seed + 2, 4)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = case (i div 20000) mod 3
      of 0: a[i]
      of 1: b[i]
      else: c[i]

proc makeCase(kind, n: int; seed: int64): seq[byte] =
  case kind
  of 0: textData(n, seed)
  of 1: randomData(n, seed)
  of 2: smallAlphabet(n, seed, 2)
  of 3: smallAlphabet(n, seed, 20)
  of 4: runs(n, seed)
  of 5: farRepeats(n, seed)
  of 6: blockSwitch(n, seed)
  else: newSeq[byte](n)

proc verify(data: seq[byte]; level: int): bool =
  let comp = deflateDynCompress(data, level)
  if comp.len > compressBound(data.len) + 2: return false
  if inflateFast(comp) != data: return false
  if inflateConsumedRef(comp).output != data: return false
  when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
    var opts = defaultCodecOptions()
    opts.level = CompressionLevel(level)
    if newLibdeflateCodec().compress(data, opts) != comp: return false
  true

suite "own DEFLATE encoder: differential":
  test "tiny inputs, every length 1..80, all levels":
    for n in 1 .. 80:
      for level in 1 .. 9:
        for kind in [0, 1, 2, 4, 7]:
          check verify(makeCase(kind, n, int64(n * 31 + level)), level)

  test "block-size boundaries":
    for n in [4095, 4096, 4097, 5000, 9999, 10000, 10001, 32767, 32768,
              32769, 65534, 65535, 65536, 65537, 131072]:
      for level in [1, 3, 5, 7, 9]:
        for kind in [0, 3, 4, 5]:
          check verify(makeCase(kind, n, int64(n + kind)), level)

  test "all kinds, all levels, medium and large inputs":
    for n in [20000, 150000, 400000]:
      for level in 1 .. 9:
        for kind in 0 .. 7:
          check verify(makeCase(kind, n, int64(n + 7 * kind)), level)

  test "random sizes and kinds":
    var r = initRand(2026)
    for iter in 0 ..< 150:
      let n = r.rand(1 .. 90000)
      let level = r.rand(1 .. 9)
      let kind = r.rand(0 .. 7)
      check verify(makeCase(kind, n, int64(iter)), level)

  test "levels outside 1..9 are clamped":
    let data = textData(30000, 5)
    check deflateDynCompress(data, 0) == deflateDynCompress(data, 1)
    check deflateDynCompress(data, -5) == deflateDynCompress(data, 1)
    check deflateDynCompress(data, 12) == deflateDynCompress(data, 9)

  test "compressBound is an upper bound for incompressible data":
    for n in [1, 5, 4999, 5000, 5001, 70000, 300001]:
      for level in [1, 9]:
        let comp = deflateDynCompress(randomData(n, int64(n)), level)
        check comp.len <= compressBound(n)
