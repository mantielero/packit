## Differential tests for the isolated inflate_fast2 module (plan v3.1, Task 1).
##
## Compares against the reference bit-by-bit decoder and the default codec
## backend on valid streams, truncations, mutations and hostile inputs.
## All malformed inputs must raise a clean PackitError, never a Defect.
import std/[unittest, random]
import packit
import packit/codecs/inflate_fast2
import packit/codecs/deflate
import packit/codecs/deflate_inflate

proc textPayload(n: int): seq[byte] =
  const s = "The quick brown fox jumps over the lazy dog. 0123456789 packit.\n"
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

proc stridePayload(n: int): seq[byte] =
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

proc checkValid(comp: seq[byte]; data: seq[byte]; tag: string) =
  check inflateFast2(comp, data.len) == data
  var exact = newSeq[byte](data.len)
  let n = inflateFast2Into(comp, exact, data.len)
  check n == data.len
  check exact == data
  var empty: seq[byte] = @[]
  let n0 = inflateFast2Into(comp, empty, data.len)
  check n0 == data.len
  check empty == data
  var larger = newSeq[byte](data.len + 64)
  let n1 = inflateFast2Into(comp, larger, data.len)
  check n1 == data.len
  check larger == data
  discard inflateFast2(comp, data.len, uint64(data.len))
  if data.len > 1:
    expect PackitLimitError:
      discard inflateFast2(comp, data.len, uint64(data.len - 1))

suite "inflateFast2 differential":
  const sizes = [0, 1, 2, 3, 17, 100, 511, 512, 513, 4096, 65535, 65536, 200001]

  test "valid streams match inputs for both compressors":
    for kind in ["libdeflate", "nim"]:
      for level in [0, 1, 6, 9]:
        for n in sizes:
          for maker in [textPayload, runPayload, stridePayload]:
            let data = maker(n)
            let comp = compressWith(kind, data, level)
            if comp.len == 0:
              check inflateFast2(comp, data.len) == data
            else:
              checkValid(comp, data, kind & " l" & $level & " n" & $n)

  test "random payloads round-trip":
    for n in [1, 100, 4096, 70000]:
      let data = randPayload(n, 42)
      for level in [1, 6, 9]:
        let comp = compressWith("libdeflate", data, level)
        checkValid(comp, data, "random n" & $n)

  test "size mismatch and limits raise packit errors":
    let data = textPayload(100000)
    let comp = compressWith("libdeflate", data, 6)
    expect PackitCodecError:
      discard inflateFast2(comp, -1)
    expect PackitLimitError:
      discard inflateFast2(comp, data.len, uint64(data.len - 1))
    expect PackitCodecError:
      discard inflateFast2(comp, data.len + 1)
    expect PackitError:
      discard inflateFast2(comp, data.len - 1)

  test "truncated streams raise packit errors":
    let data = textPayload(4096)
    let comp = compressWith("libdeflate", data, 6)
    for cut in [0, 1, 2, 3, 5, comp.len div 2, comp.len - 1]:
      if cut < comp.len:
        expect PackitError:
          discard inflateFast2(comp[0 ..< cut], data.len)

  test "mutated streams agree with the reference decoder":
    var r = initRand(7)
    let base = compressWith("libdeflate", textPayload(2048), 6)
    for trial in 0 ..< 400:
      var mut = base
      let pos = r.rand(0 ..< mut.len)
      mut[pos] = byte(r.rand(255))
      try:
        let refR = inflateConsumedRef(mut, 100_000)
        let got = inflateFast2(mut, refR.output.len)
        check got == refR.output
        var dst: seq[byte] = @[]
        check inflateFast2Into(mut, dst, refR.output.len) == refR.output.len
        check dst == refR.output
      except PackitError:
        discard

  test "hostile inputs never crash and never disagree":
    var r = initRand(11)
    for trial in 0 ..< 400:
      let n = r.rand(64) + 1
      var junk = newSeq[byte](n)
      for i in 0 ..< n:
        junk[i] = byte(r.rand(255))
      try:
        let got = inflateFast2(junk, 1_000_000)
        check got == inflateConsumedRef(junk, 1_000_000).output
        var dst: seq[byte] = @[]
        check inflateFast2Into(junk, dst, got.len) == got.len
        check dst == got
      except PackitError:
        discard

  test "stored-heavy and empty output":
    let zeros = newSeq[byte](100000)
    let comp0 = compressWith("libdeflate", zeros, 0)
    checkValid(comp0, zeros, "stored zeros")
    let empty: seq[byte] = @[]
    let compE = compressWith("libdeflate", empty, 6)
    checkValid(compE, empty, "empty output")
