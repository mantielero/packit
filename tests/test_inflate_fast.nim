## Differential tests for the fast table inflate (Task A).
##
## Compares `inflateFast`/`inflateFastToSink` against the reference
## bit-by-bit decoder and against libdeflate (when available) over a
## fixed corpus, plus hostile/truncated inputs that must raise a
## packit error (never crash).
import std/[unittest, random, strutils]
import packit
import packit/codecs/deflate_inflate
import packit/codecs/inflate_fast
import packit/codecs/deflate

proc textPayload(n: int): seq[byte] =
  let s = "The quick brown fox jumps over the lazy dog. 0123456789 packit.\n"
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(s[i mod s.len])

proc randPayload(n: int; seed: int32): seq[byte] =
  result = newSeq[byte](n)
  var r = initRand(int64(seed))
  for i in 0 ..< n:
    result[i] = byte(r.rand(255))

proc runPayload(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(ord('A') + (i mod 4))

proc overlapsPayload(n: int): seq[byte] =
  # Longest legal repeats force overlapping back-references.
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 7 + 3) mod 251)

proc stridePayload(n: int): seq[byte] =
  # Regression corpus: yields lit lengths 9/10 (+1-bit EOB-length
  # symbol) that exercise two-symbol secondary tables (Task A bug).
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 37 + 11) mod 256)

proc compressWith(kind: string; data: seq[byte]; level: int): seq[byte] =
  case kind
  of "libdeflate":
    var opts = defaultCodecOptions()
    opts.level = CompressionLevel(level)
    makeCodec(ccDeflate).compress(data, opts)
  else:
    deflateCompress(data, level)

suite "inflateFast differential":
  const sizes = [0, 1, 2, 3, 17, 100, 511, 512, 513, 1024, 4096, 65535, 65536, 200001]

  test "matches reference decoder on compressor outputs":
    for kind in ["libdeflate", "nim"]:
      for level in [0, 1, 6, 9]:
        for n in sizes:
          for maker in [textPayload, runPayload, overlapsPayload, stridePayload]:
            let data = maker(n)
            let comp = compressWith(kind, data, level)
            if comp.len == 0:
              check inflateFast(comp) == data
              continue
            let fastR = inflateFastConsumed(comp)
            let refR = inflateConsumed(comp)
            check fastR.output == data
            check fastR.output == refR.output
            check fastR.consumed == refR.consumed
            # sink variant agrees and reports the same consumed count
            var sunk: seq[byte] = @[]
            let sinkR = inflateFastToSinkConsumed(comp, proc(c: openArray[byte]) =
              sunk.add(c))
            check sunk == data
            check sinkR.written == uint64(data.len)
            check sinkR.consumed == refR.consumed

  test "random data roundtrips and consumed matches":
    for n in [1, 100, 4096, 70000]:
      let data = randPayload(n, 42)
      let comp = compressWith("libdeflate", data, 6)
      check inflateFast(comp) == data
      check inflateFastConsumed(comp).consumed ==
        inflateConsumed(comp).consumed

  test "output limit enforced on both variants":
    let data = textPayload(100000)
    let comp = compressWith("libdeflate", data, 6)
    expect PackitLimitError:
      discard inflateFast(comp, 1000)
    expect PackitLimitError:
      discard inflateFastToSink(comp, proc(c: openArray[byte]) =
        discard, 1000)

  test "truncated streams raise codec errors":
    let data = textPayload(4096)
    let comp = compressWith("libdeflate", data, 6)
    for cut in [1, 2, 3, 5, comp.len div 2, comp.len - 1]:
      if cut < comp.len:
        expect PackitCodecError:
          discard inflateFast(comp[0 ..< cut])

  test "hostile inputs raise packit errors, never crash":
    var r = initRand(7)
    for trial in 0 ..< 300:
      let n = r.rand(64) + 1
      var junk = newSeq[byte](n)
      for i in 0 ..< n:
        junk[i] = byte(r.rand(255))
      try:
        let outFast = inflateFast(junk, 1_000_000)
        # If it decodes, the reference decoder must agree byte-exact.
        check outFast == inflate(junk, 1_000_000)
      except PackitError:
        discard
    # Mutated valid streams: accept only if both decoders agree.
    let base = compressWith("libdeflate", textPayload(8192), 6)
    for trial in 0 ..< 300:
      var mut = base
      let pos = r.rand(0 ..< mut.len)
      mut[pos] = byte(r.rand(255))
      try:
        let outFast = inflateFast(mut, 1_000_000)
        check outFast == inflate(mut, 1_000_000)
      except PackitError:
        discard

  test "empty and stored-heavy streams":
    check inflateFast(newSeq[byte](0)) == newSeq[byte](0)
    let zeros = newSeq[byte](100000)
    let comp0 = compressWith("libdeflate", zeros, 0)
    check inflateFast(comp0) == zeros
    check inflateFastConsumed(comp0).consumed == inflateConsumed(comp0).consumed
    var sunk: seq[byte] = @[]
    discard inflateFastToSink(comp0, proc(c: openArray[byte]) =
      sunk.add(c))
    check sunk == zeros
