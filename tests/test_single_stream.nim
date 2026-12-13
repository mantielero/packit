## Gzip/zlib single-stream wrapper tests.

import std/unittest
import std/os
import packit

const DataDir = currentSourcePath().parentDir() / "data/single_stream"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

suite "single-stream wrappers":
  test "adler32 known vector":
    check adler32(bytes("Wikipedia")) == 0x11E60398'u32

  test "decompress Python-generated gzip/zlib fixtures":
    var expected: seq[byte] = @[]
    for _ in 0 ..< 3:
      expected.add(bytes("Hello single-stream containers!\n"))
    check gzipDecompress(readFixture("hello.txt.gz")) == expected
    check zlibDecompress(readFixture("hello.txt.zlib")) == expected
    check gzipDecompress(readFixture("flags.gz")) == expected

  test "gzip roundtrip":
    for n in [0, 1, 100, 10_000, 100_000]:
      var payload = newSeq[byte](n)
      for i in 0 ..< n:
        payload[i] = byte((i * 37 + 11) mod 256)
      let compressed = gzipCompress(payload)
      check compressed.len >= 18
      check compressed[0] == 0x1f'u8
      check compressed[1] == 0x8b'u8
      check gzipDecompress(compressed) == payload

  test "zlib roundtrip":
    for n in [0, 1, 100, 10_000, 100_000]:
      var payload = newSeq[byte](n)
      for i in 0 ..< n:
        payload[i] = byte((i * 41 + 3) mod 256)
      let compressed = zlibCompress(payload)
      check compressed.len >= 6
      check zlibDecompress(compressed) == payload

  test "gzip/zlib detect checksum corruption":
    let payload = bytes("checksum me")
    var gz = gzipCompress(payload)
    gz[^5] = gz[^5] xor 0xff'u8 # corrupt CRC32
    var gzRaised = false
    try:
      discard gzipDecompress(gz)
    except PackitChecksumError:
      gzRaised = true
    check gzRaised

    var zl = zlibCompress(payload)
    zl[^1] = zl[^1] xor 0xff'u8 # corrupt Adler-32
    var zlRaised = false
    try:
      discard zlibDecompress(zl)
    except PackitChecksumError:
      zlRaised = true
    check zlRaised

  test "gzip/zlib reject malformed input":
    var raised = false
    try:
      discard gzipDecompress(bytes("not a gzip stream"))
    except PackitFormatError:
      raised = true
    check raised

    raised = false
    try:
      discard zlibDecompress(bytes("not a zlib stream"))
    except PackitFormatError:
      raised = true
    check raised

  test "gzip/zlib decompression limits":
    let payload = newSeq[byte](10_000)
    var raised = false
    try:
      discard gzipDecompress(gzipCompress(payload), maxDecompressed = 100)
    except PackitLimitError:
      raised = true
    check raised

    raised = false
    try:
      discard zlibDecompress(zlibCompress(payload), maxDecompressed = 100)
    except PackitLimitError:
      raised = true
    check raised

  test "zlib roundtrip is stable":
    let payload = bytes("stable zlib payload")
    check asString(zlibDecompress(zlibCompress(payload))) == asString(payload)
