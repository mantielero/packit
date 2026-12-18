## Task B tests: size-aware dynamic/fixed/stored compressor.
##
## Verifies that `deflateDynCompress` output roundtrips through the
## reference decoder, the fast decoder, and libdeflate (when the
## vendored backend is linked), at levels 1/6/9, and records the
## size ratios from `benchmarks/bench_codec_baseline.nim` corpus.
import std/[unittest, random]
import packit
import packit/codecs/deflate_dyn
import packit/codecs/deflate_inflate
import packit/codecs/inflate_fast
when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
  import packit/codecs/libdeflate_deflate

proc textPayload(n: int): seq[byte] =
  let s = "The quick brown fox jumps over the lazy dog. Packit codec baseline.\n"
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
  let s = "AAAAAAAAAABBBBBBBBBBCCCCCCCCCCDDDDDDDDDD"
  for i in 0 ..< n:
    result[i] = byte(s[i mod s.len])

proc stridePayload(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 37 + 11) mod 256)

proc mixedPayload(n: int): seq[byte] =
  result = newSeq[byte](n)
  let s = "ABCDabcd0123xyz\n"
  var r = initRand(778)
  for i in 0 ..< n:
    result[i] = if (i div 64) mod 2 == 0: byte(s[i mod s.len])
                else: byte(r.rand(255))

suite "deflateDynCompress (Task B)":
  const sizes = [0, 1, 2, 3, 17, 100, 511, 512, 513, 1024, 4096,
                 65535, 65536, 100000, 200001, 1024 * 1024]

  test "roundtrips via reference + fast decoders at levels 1/6/9":
    for level in [1, 6, 9]:
      for n in sizes:
        for maker in [textPayload, runPayload, stridePayload, mixedPayload]:
          let data = maker(n)
          let comp = deflateDynCompress(data, level)
          check inflateFast(comp) == data
          check inflateConsumedRef(comp).output == data
          when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
            var opts = defaultCodecOptions()
            opts.level = CompressionLevel(level)
            check newLibdeflateCodec().decompress(comp, opts) == data

  test "random data roundtrips (stored blocks win)":
    for n in [1, 100, 4096, 70000, 262144]:
      let data = randPayload(n, 42)
      for level in [1, 6, 9]:
        let comp = deflateDynCompress(data, level)
        check inflateFast(comp) == data
        # Incompressible data must not expand beyond stored overhead:
        # stored sub-blocks of <=65535 plus one header per 16 KiB
        # decision segment (stored header is 5 bytes).
        check comp.len <= n + 5 * (n div 65535 + 1) + 5 * (n div 16384 + 1)

  test "codec facade (pure) uses dynamic path":
    let data = textPayload(100000)
    let codec = newDeflateCodec()
    var opts = defaultCodecOptions()
    opts.level = CompressionLevel(6)
    let comp = codec.compress(data, opts)
    check codec.decompress(comp, opts) == data
    # Dynamic output must beat the fixed-only size on this corpus.
    check comp.len < deflateCompress(data, 6).len

  test "empty and single-byte inputs":
    check inflateFast(deflateDynCompress(newSeq[byte](0), 6)) ==
      newSeq[byte](0)
    check inflateFast(deflateDynCompress(@[42'u8], 1)) == @[42'u8]
