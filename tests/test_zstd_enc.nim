## Own Zstandard encoder: every frame must decode to the exact input with the
## own decoder and (when available) with libzstd, across levels, sizes and data
## shapes. Compressed sizes are compared against libzstd with a loose bound.
##
## The libzstd checks are skipped (not failed) when the library cannot be
## loaded; set PACKIT_LIBZSTD to enable them.

import std/[unittest, random]
import packit/errors
import packit/codecs/zstd_enc
import packit/codecs/zstd_dec
import helpers/zstd_ref

proc matchy(n: int; maxBack: int; seed = 7): seq[byte] =
  ## Text-like bytes with back-references up to `maxBack` bytes away.
  var r = initRand(seed)
  result = newSeq[byte](n)
  var i = 0
  while i < n:
    if i > 64 and r.rand(3) != 0:
      let len = min(r.rand(120) + 4, n - i)
      let back = r.rand(min(i - 1, maxBack)) + 1
      for k in 0 ..< len:
        result[i + k] = result[i + k - back]
      i += len
    else:
      let len = min(r.rand(30) + 1, n - i)
      for k in 0 ..< len:
        result[i + k] = byte(65 + r.rand(25))
      i += len

proc noise(n: int; seed = 11): seq[byte] =
  var r = initRand(seed)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(r.rand(255))

proc skewed(n: int; seed = 5): seq[byte] =
  ## Few frequent symbols plus a long tail: exercises Huffman literals.
  var r = initRand(seed)
  result = newSeq[byte](n)
  for i in 0 ..< n:
    let x = r.rand(99)
    result[i] =
      if x < 50: byte('e')
      elif x < 75: byte('t')
      elif x < 90: byte(97 + r.rand(7))
      else: byte(r.rand(255))

proc rlePhases(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i div 3000) mod 7)

proc roundtrip(data: seq[byte]; level: int; checksum = true) =
  let z = zstdCompress(data, level, checksum)
  check z.len <= compressBound(data.len)
  check zstdDecompress(z) == data
  if refAvailable():
    check refDecompress(z, data.len + 16) == data

suite "zstd encoder: roundtrip":
  test "tiny inputs, all levels":
    let base = matchy(400, 100)
    for n in [0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 63, 64, 65, 127, 128, 129,
              255, 256, 257, 300, 400]:
      for lv in 1 .. 9:
        roundtrip(base[0 ..< n], lv)
        roundtrip(base[0 ..< n], lv, false)

  test "small and mid-size inputs (windows around the row/chain switch)":
    let base = matchy(70000, 9000, 3)
    for n in [500, 1000, 4096, 8191, 12000, 16383, 16384, 16385, 20000, 40000, 70000]:
      for lv in 1 .. 9:
        roundtrip(base[0 ..< n], lv)

  test "runs and RLE blocks":
    for n in [2, 3, 100, 4096, 130000, 300000]:
      let z = newSeq[byte](n)
      for lv in [1, 3, 5, 9]:
        roundtrip(z, lv)
    var oneByte = newSeq[byte](50000)
    for i in 0 ..< oneByte.len:
      oneByte[i] = 0xAB
    roundtrip(oneByte, 3)
    roundtrip(rlePhases(200000), 1)
    roundtrip(rlePhases(200000), 6)

  test "all levels on text-like data":
    let d = matchy(300000, 50000)
    for lv in 1 .. 9:
      roundtrip(d, lv)

  test "incompressible data falls back to raw blocks":
    let d = noise(260000)
    for lv in [1, 4, 9]:
      let z = zstdCompress(d, lv)
      check z.len <= d.len + 64
      check zstdDecompress(z) == d
      if refAvailable():
        check refDecompress(z, d.len + 16) == d

  test "skewed literals (Huffman) and treeless reuse across blocks":
    let d = skewed(700000)
    for lv in [1, 3, 6, 9]:
      roundtrip(d, lv)

  test "multi-block frames with data larger than the window":
    # Level 1 uses a 512 KiB window for large inputs; 2.5 MiB forces
    # window-bounded matches, repeated offsets and table reuse.
    let d = matchy(2_500_000, 400_000)
    for lv in [1, 3, 5, 9]:
      roundtrip(d, lv)

  test "mixed content in one frame":
    let a = matchy(150000, 30000, 1)
    let b = noise(90000, 2)
    let c = skewed(120000, 3)
    let d = newSeq[byte](60000)
    roundtrip(a & b & c & d & a, 3)
    roundtrip(a & b & c & d & a, 7)

  test "levels outside 1..9 are clamped":
    let d = matchy(20000, 5000)
    for lv in [-5, 0, 10, 22, 1000]:
      roundtrip(d, lv)

  test "deterministic output":
    let d = matchy(100000, 20000)
    check zstdCompress(d, 5) == zstdCompress(d, 5)

  test "checksum flag":
    let d = matchy(5000, 1000)
    check zstdCompress(d, 3, true).len == zstdCompress(d, 3, false).len + 4

  test "corrupted checksum is rejected by the decoder":
    let d = matchy(5000, 1000)
    var z = zstdCompress(d, 3, true)
    z[z.len - 1] = z[z.len - 1] xor 0xFF'u8
    expect PackitError:
      discard zstdDecompress(z)

suite "zstd encoder: size against libzstd":
  test "within 3% of libzstd on structured data":
    if not refAvailable():
      skip()
    else:
      let d = matchy(500000, 20000)
      for lv in [1, 3, 5, 9]:
        let own = zstdCompress(d, lv, false).len
        let theirs = refCompress(d, lv).len
        check own.float <= theirs.float * 1.03

  test "both decoders agree with the encoder on skewed data":
    if not refAvailable():
      skip()
    else:
      let d = skewed(300000)
      for lv in [2, 4, 8]:
        let z = zstdCompress(d, lv)
        check refDecompress(z, d.len + 16) == d
        check zstdDecompress(z) == d
