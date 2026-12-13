## Gzip/zlib single-stream wrapper tests.

import std/unittest
import std/os
import std/streams
import packit
import packit/codecs/codec_base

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

  test "gzip decompresses concatenated members":
    let a = bytes("hello ")
    let b = bytes("gzip ")
    let c = bytes("world")
    let m1 = gzipCompress(a)
    let m2 = gzipCompress(b)
    let m3 = gzipCompress(c)
    var stream: seq[byte] = @[]
    stream.add(m1)
    stream.add(m2)
    stream.add(m3)
    check asString(gzipDecompress(stream)) == "hello gzip world"

  test "gzip concatenated members enforce total limit":
    let a = gzipCompress(newSeq[byte](100))
    let b = gzipCompress(newSeq[byte](100))
    var stream: seq[byte] = @[]
    stream.add(a)
    stream.add(b)
    var raised = false
    try:
      discard gzipDecompress(stream, maxDecompressed = 150)
    except PackitLimitError:
      raised = true
    check raised

  test "gzip/zlib decompressToSink streams output":
    let payload = bytes("streamed payload for sink")
    var gzOut: seq[byte] = @[]
    let gzSink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        gzOut.add(chunk)
    let gzTotal = gzipDecompressToSink(gzipCompress(payload), gzSink)
    check gzTotal == uint64(payload.len)
    check gzOut == payload

    var zlOut: seq[byte] = @[]
    let zlSink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        zlOut.add(chunk)
    let zlTotal = zlibDecompressToSink(zlibCompress(payload), zlSink)
    check zlTotal == uint64(payload.len)
    check zlOut == payload

  test "gzip/zlib decompressToStream writes to output stream":
    let payload = bytes("streamed payload for stream")
    let gzOut = newStringStream()
    let gzTotal = gzipDecompressToStream(gzipCompress(payload), gzOut)
    check gzTotal == uint64(payload.len)
    check gzOut.data == asString(payload)

    let zlOut = newStringStream()
    let zlTotal = zlibDecompressToStream(zlibCompress(payload), zlOut)
    check zlTotal == uint64(payload.len)
    check zlOut.data == asString(payload)

  test "gzip/zlib decompress from input stream":
    let payload = bytes("payload from stream source")
    let gzIn = newStringStream(asString(gzipCompress(payload)))
    check asString(gzipDecompress(gzIn)) == asString(payload)

    let zlIn = newStringStream(asString(zlibCompress(payload)))
    check asString(zlibDecompress(zlIn)) == asString(payload)

  test "gzip/zlib compressToStream bounds memory and roundtrips >32KiB":
    var payload = bytes("streaming compression payload ")
    for i in 0 ..< 5000:
      payload.add(bytes("abc123-"))
    let gzIn = newStringStream(asString(payload))
    let gzOut = newStringStream()
    check gzipCompressToStream(gzIn, gzOut, CompressionLevel(6)) == uint64(payload.len)
    check gzipDecompress(cast[seq[byte]](gzOut.data)) == payload

    let zlIn = newStringStream(asString(payload))
    let zlOut = newStringStream()
    check zlibCompressToStream(zlIn, zlOut, CompressionLevel(9)) == uint64(payload.len)
    check zlibDecompress(cast[seq[byte]](zlOut.data)) == payload

  test "gzip/zlib compress from input stream":
    let payload = bytes("payload to compress from stream")
    let gz = gzipCompress(newStringStream(asString(payload)))
    check asString(gzipDecompress(gz)) == asString(payload)

    let zl = zlibCompress(newStringStream(asString(payload)))
    check asString(zlibDecompress(zl)) == asString(payload)
