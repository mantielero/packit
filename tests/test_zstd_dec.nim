## Own Zstandard decoder: differential tests against libzstd (when available),
## committed fixtures, hand-built frames, limits and mutation fuzzing.
##
## The libzstd checks are skipped (not failed) when the library cannot be
## loaded; set PACKIT_LIBZSTD to enable them. The fixtures under
## tests/data/zstd/ run everywhere.

import std/[unittest, os, random, strutils, sequtils]
import packit/errors
import packit/codecs/zstd_dec
import helpers/zstd_ref

const FixDir = currentSourcePath().parentDir() / "data/zstd"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc rawBlockFrame(payload: string; last = true; checksum = false): seq[byte] =
  ## Magic + single-segment header (1-byte content size) + one raw block.
  doAssert payload.len < 256
  result = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0x20, byte(payload.len)]
  let bh = (payload.len shl 3) or (if last: 1 else: 0)
  result.add [byte(bh and 0xFF), byte((bh shr 8) and 0xFF), byte(bh shr 16)]
  result.add bytes(payload)

proc patternData(n: int; seed = 7): seq[byte] =
  var r = initRand(seed)
  result = newSeq[byte](n)
  var i = 0
  while i < n:
    if i > 64 and r.rand(3) != 0:
      let len = min(r.rand(120) + 4, n - i)
      let back = r.rand(min(i - 1, 20000)) + 1
      for k in 0 ..< len:
        result[i + k] = result[i + k - back]
      i += len
    else:
      let len = min(r.rand(30) + 1, n - i)
      for k in 0 ..< len:
        result[i + k] = byte(65 + r.rand(25))
      i += len

suite "zstd decoder: hand-built frames":
  test "raw block frame":
    check zstdDecompress(rawBlockFrame("hello zstd")) == bytes("hello zstd")

  test "empty frame and skippable frames":
    let empty = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0x20, 0x00, 0x01, 0x00, 0x00]
    check zstdDecompress(empty).len == 0
    let skip = @[0x50'u8, 0x2A, 0x4D, 0x18, 0x03, 0, 0, 0, 1, 2, 3]
    check zstdDecompress(skip).len == 0
    check zstdDecompress(skip & rawBlockFrame("ab") & skip) == bytes("ab")

  test "concatenated frames":
    check zstdDecompress(rawBlockFrame("abc") & rawBlockFrame("def")) == bytes("abcdef")

  test "RLE block":
    # single segment, content size 200, RLE block of 200 x 'z'
    var f = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0x20, 200]
    let bh = (200 shl 3) or (1 shl 1) or 1
    f.add [byte(bh and 0xFF), byte((bh shr 8) and 0xFF), byte(bh shr 16), byte('z')]
    let o = zstdDecompress(f)
    check o.len == 200
    check o == newSeq[byte](200).mapIt(byte('z'))

  test "errors: bad magic, truncation, size mismatch, reserved block type":
    expect PackitCodecError:
      discard zstdDecompress(@[1'u8, 2, 3, 4, 5, 6, 7, 8])
    expect PackitCodecError:
      discard zstdDecompress(@[0x28'u8, 0xB5, 0x2F])
    expect PackitCodecError:
      discard zstdDecompress(newSeq[byte](0))
    var f = rawBlockFrame("hello")
    expect PackitCodecError:
      discard zstdDecompress(f[0 ..< f.len - 1])
    f[5] = 9 # declared content size no longer matches
    expect PackitCodecError:
      discard zstdDecompress(f)
    var g = rawBlockFrame("hello")
    g[6] = g[6] or 0x06 # block type 3 (reserved)
    expect PackitCodecError:
      discard zstdDecompress(g)

  test "dictionary id is unsupported":
    let f = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0x21, 0x07, 0x05, 0x01, 0x00, 0x00]
    expect PackitUnsupportedError:
      discard zstdDecompress(f)

  test "output limit is enforced before allocating a forged size":
    # content size 2^32 declared in a 14-byte frame: impossible expansion
    let f = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0xA0, 0, 0, 0, 0, 1, 0, 0, 0, 0]
    expect PackitCodecError:
      discard zstdDecompress(f)
    var lim = defaultZstdLimits()
    lim.maxOutput = 10
    let big = rawBlockFrame("0123456789ABCDEF")
    expect PackitLimitError:
      discard zstdDecompress(big, lim)

suite "zstd decoder: committed fixtures":
  test "all fixtures decode to their .raw companion":
    var n = 0
    for f in walkFiles(FixDir / "*.zst"):
      let raw = FixDir / (f.extractFilename.split(".")[0] & ".raw")
      doAssert fileExists(raw), raw
      check zstdDecompress(cast[seq[byte]](readFile(f))) == cast[seq[byte]](readFile(raw))
      inc n
    check n > 0

suite "zstd decoder: libzstd oracle":
  test "decodes libzstd output at many levels and sizes":
    if not refAvailable():
      skip()
    else:
      for size in [0, 1, 5, 100, 1000, 70_000, 300_000, 1_500_000]:
        let data = patternData(size, size + 1)
        for lvl in [-5, 1, 3, 5, 9, 15, 19]:
          let z = refCompress(data, lvl)
          check zstdDecompress(z) == data

  test "random-ish and constant data":
    if not refAvailable():
      skip()
    else:
      var r = initRand(99)
      var noise = newSeq[byte](200_000)
      for i in 0 ..< noise.len: noise[i] = byte(r.rand(255))
      for data in [noise, newSeq[byte](500_000), patternData(10_000, 3)]:
        for lvl in [1, 3, 19]:
          check zstdDecompress(refCompress(data, lvl)) == data

  test "mutated frames: only packit errors, and agree with libzstd when it accepts":
    if not refAvailable():
      skip()
    else:
      var r = initRand(4242)
      let data = patternData(60_000, 11)
      var accepted = 0
      var rejected = 0
      for lvl in [1, 3, 9]:
        let base = refCompress(data, lvl)
        for it in 0 ..< 1500:
          var m = base
          case it mod 4
          of 0: m[r.rand(m.high)] = byte(r.rand(255))
          of 1: m.setLen(r.rand(m.len))
          of 2:
            let p = r.rand(min(m.high, 80))
            m[p] = m[p] xor byte(1 shl r.rand(7))
          else:
            for _ in 0 ..< 10: m[r.rand(m.high)] = byte(r.rand(255))
          var mine: seq[byte]
          var ok = true
          try:
            mine = zstdDecompress(m)
          except PackitError:
            ok = false
          if ok:
            inc accepted
            # libzstd must accept it too and produce the same bytes
            var theirs: seq[byte]
            var theirsOk = true
            try:
              theirs = refDecompress(m)
            except ValueError:
              theirsOk = false
            check theirsOk
            if theirsOk:
              check mine == theirs
          else:
            inc rejected
      check accepted + rejected == 4500
