## Streaming Zstandard encoder and decoder: roundtrips for arbitrary write /
## feed sizes, interoperability with libzstd (skipped when it cannot be
## loaded; set PACKIT_LIBZSTD), error paths, limits, the `Codec` stream
## methods and a bounded-memory check on a stream far larger than any window.

import std/[unittest, random, streams]
import packit
import packit/errors
import packit/codecs/zstd_common
import packit/codecs/zstd_enc
import packit/codecs/zstd_enc_stream
import packit/codecs/zstd_dec
import packit/codecs/zstd_dec_stream
import helpers/zstd_ref

proc matchy(n: int; maxBack: int; seed = 7): seq[byte] =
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

proc encodeStream(data: openArray[byte]; level, chunk: int;
                  checksum = true): seq[byte] =
  var enc = initZstdEncoder(level, checksum)
  var acc: seq[byte]
  let sink: ZstdSink = proc(c: openArray[byte]) = acc.add c
  var p = 0
  while p < data.len:
    let n = min(chunk, data.len - p)
    enc.write(data.toOpenArray(p, p + n - 1), sink)
    p += n
  enc.finish(sink)
  acc

proc decodeStream(z: openArray[byte]; chunk: int;
                  limits = defaultZstdLimits()): seq[byte] =
  var dec = initZstdDecoder(limits)
  var acc: seq[byte]
  let sink: ZstdSink = proc(c: openArray[byte]) = acc.add c
  var p = 0
  while p < z.len:
    let n = min(chunk, z.len - p)
    dec.feed(z.toOpenArray(p, p + n - 1), sink)
    p += n
  dec.finish()
  acc

proc rawFrame(payload: seq[byte]; blockSize: int; wd: byte): seq[byte] =
  ## Frame made of raw blocks, window descriptor `wd`, no checksum.
  result = @[0x28'u8, 0xB5, 0x2F, 0xFD, 0x00, wd]
  var p = 0
  while true:
    let n = min(blockSize, payload.len - p)
    let last = p + n >= payload.len
    let h = uint32(n shl 3) or (if last: 1'u32 else: 0'u32)
    result.add byte(h and 255)
    result.add byte((h shr 8) and 255)
    result.add byte((h shr 16) and 255)
    for i in 0 ..< n:
      result.add payload[p + i]
    p += n
    if last:
      break

suite "zstd streaming encoder":
  test "roundtrip for every write size and level":
    let data = matchy(1_500_000, 200_000)
    for level in [1, 3, 5, 9]:
      for chunk in [1_000_003, 65536, 777, 1 shl 20]:
        let z = encodeStream(data.toOpenArray(0, 299_999), level, chunk)
        check decodeStream(z, 1 shl 20) == data[0 .. 299_999]
      let z = encodeStream(data, level, 100_000)
      check decodeStream(z, 4096) == data
      check zstdDecompress(z) == data

  test "output does not depend on write sizes":
    let data = matchy(700_000, 100_000, 3)
    let a = encodeStream(data, 3, 700_000)
    check encodeStream(data, 3, 1000) == a
    check encodeStream(data, 3, 131072) == a
    check encodeStream(data, 3, 130000) == a

  test "empty, tiny and block-boundary inputs":
    for n in [0, 1, 2, 100, BlockMax - 1, BlockMax, BlockMax + 1, 2 * BlockMax]:
      let data = matchy(max(n, 1), 1000, n + 1)[0 ..< n]
      for checksum in [true, false]:
        let z = encodeStream(data, 3, 50_000, checksum)
        check decodeStream(z, 100_000) == data
        check zstdDecompress(z) == data

  test "stream larger than the window slides the history":
    # Level 1 uses a 512 KiB window; 6 MB forces several slides.
    let data = matchy(6_000_000, 400_000, 9)
    let z = encodeStream(data, 1, 300_000)
    check z.len < data.len
    check decodeStream(z, 70_000) == data

  test "write after finish is rejected":
    var enc = initZstdEncoder(1)
    let sink: ZstdSink = proc(c: openArray[byte]) = discard
    enc.finish(sink)
    expect PackitCodecError:
      enc.write([byte 1], sink)
    enc.finish(sink)

suite "zstd streaming decoder":
  test "multi-frame input with a skippable frame":
    let a = matchy(300_000, 5000, 1)
    let b = matchy(1000, 100, 2)
    let skip = @[byte 0x50, 0x2A, 0x4D, 0x18, 3, 0, 0, 0, 1, 2, 3]
    let z = zstdCompress(a, 3) & skip & encodeStream(b, 1, 10) & zstdCompress(@[byte 7], 1)
    let expect = a & b & @[byte 7]
    for chunk in [1, 5, 4096, 1 shl 20]:
      if chunk == 1 and z.len > 400_000:
        continue
      check decodeStream(z, chunk) == expect

  test "byte-at-a-time feed":
    let data = matchy(60_000, 3000, 4)
    let z = zstdCompress(data, 3)
    check decodeStream(z, 1) == data

  test "frames from the buffer encoder and from libzstd":
    let data = matchy(2_500_000, 300_000, 5)
    for level in [1, 3, 9]:
      check decodeStream(zstdCompress(data, level), 65536) == data
      if refAvailable():
        check decodeStream(refCompress(data, level), 65536) == data

  test "libzstd decodes the streaming encoder output":
    if not refAvailable():
      skip()
    else:
      let data = matchy(3_000_000, 300_000, 6)
      for level in [1, 3, 9]:
        let z = encodeStream(data, level, 50_000)
        check refDecompress(z, data.len + 10) == data

  test "small window frame (raw blocks)":
    var payload = newSeq[byte](5000)
    for i in 0 ..< payload.len:
      payload[i] = byte(i mod 251)
    let z = rawFrame(payload, 1000, 0'u8)
    check decodeStream(z, 7) == payload
    check zstdDecompress(z) == payload
    # A block larger than the 1 KiB window is corrupt.
    let bad = rawFrame(payload, 2000, 0'u8)
    expect PackitCodecError:
      discard decodeStream(bad, 100)

  test "truncated input is detected at finish":
    let z = encodeStream(matchy(400_000, 10_000), 3, 100_000)
    for cut in [1, 3, 5, 9, z.len div 2, z.len - 5, z.len - 1]:
      expect PackitCodecError:
        discard decodeStream(z.toOpenArray(0, cut - 1), 4096)
    expect PackitCodecError:
      discard decodeStream(newSeq[byte](0), 4096)

  test "content checksum mismatch":
    var z = encodeStream(matchy(100_000, 1000), 3, 100_000)
    z[z.len - 1] = z[z.len - 1] xor 1
    expect PackitChecksumError:
      discard decodeStream(z, 4096)

  test "corrupt data and trailing garbage":
    let z = encodeStream(matchy(200_000, 1000), 3, 100_000)
    expect PackitCodecError:
      discard decodeStream(z & @[byte 1, 2, 3, 4, 5], 4096)
    expect PackitCodecError:
      discard decodeStream(@[byte 0, 1, 2, 3, 4, 5, 6, 7], 4096)
    var failed = 0
    var r = initRand(99)
    for t in 0 ..< 60:
      var m = z
      m[r.rand(m.len - 1)] = byte(r.rand(255))
      try:
        let d = decodeStream(m, 1 + r.rand(70_000))
        if d != matchy(200_000, 1000):
          inc failed
      except PackitError:
        discard
    check failed == 0

  test "errors are sticky":
    var dec = initZstdDecoder()
    let sink: ZstdSink = proc(c: openArray[byte]) = discard
    expect PackitCodecError:
      dec.feed([byte 1, 2, 3, 4, 5], sink)
    expect PackitCodecError:
      dec.feed([byte 1], sink)
    expect PackitCodecError:
      dec.finish()

  test "output and window limits":
    let z = encodeStream(matchy(500_000, 1000), 3, 100_000)
    expect PackitLimitError:
      discard decodeStream(z, 4096, ZstdLimits(maxOutput: 100_000, maxWindow: 0))
    check decodeStream(z, 4096, ZstdLimits(maxOutput: 500_000, maxWindow: 0)).len == 500_000
    expect PackitLimitError:
      discard decodeStream(z, 4096, ZstdLimits(maxOutput: 0, maxWindow: 1024))
    # Declared content size beyond the limit is refused before decoding.
    let known = zstdCompress(matchy(500_000, 1000), 3)
    expect PackitLimitError:
      discard decodeStream(known, 4096, ZstdLimits(maxOutput: 1000, maxWindow: 0))

  test "forged content size does not match the data":
    # Single-segment frame announcing 50 bytes but carrying 10.
    var forged = rawFrame(newSeq[byte](10), 10, 0'u8)
    forged[4] = 0x20  # single segment, 1-byte content size
    forged.delete(5)
    forged.insert(byte 50, 5)
    expect PackitCodecError:
      discard decodeStream(forged, 3)

suite "zstd streaming through the codec":
  test "compressStream / decompressStream":
    let codec = makeCodec(ccZstd)
    let data = matchy(900_000, 50_000, 8)
    var inS = newStringStream(cast[string](data))
    var mid = newStringStream()
    codec.compressStream(inS, mid)
    let z = mid.data
    check z.len > 0 and z.len < data.len
    var rs = newStringStream(z)
    var outS = newStringStream()
    codec.decompressStream(rs, outS)
    check outS.data == cast[string](data)
    check codec.decompress(cast[seq[byte]](z)) == data

  test "empty stream":
    let codec = makeCodec(ccZstd)
    var inS = newStringStream("")
    var mid = newStringStream()
    codec.compressStream(inS, mid)
    var rs = newStringStream(mid.data)
    var outS = newStringStream()
    codec.decompressStream(rs, outS)
    check outS.data.len == 0

  test "decompressToSink streams the output and enforces the limit":
    let codec = makeCodec(ccZstd)
    let data = matchy(800_000, 50_000, 12)
    let z = codec.compress(data)
    var got: seq[byte]
    var chunks = 0
    let n = codec.decompressToSink(z, proc(c: openArray[byte]) =
      got.add c
      inc chunks)
    check n == uint64(data.len)
    check got == data
    check chunks > 1
    var opts = defaultCodecOptions()
    opts.maxDecompressedSize = 1000
    expect PackitLimitError:
      discard codec.decompressToSink(z, proc(c: openArray[byte]) = discard, opts)

suite "zstd streaming memory":
  test "encoder and decoder memory does not follow the stream length":
    # 40 MB of text-like data generated on the fly, piped through both
    # directions without ever being held whole.
    const Total = 40 * 1024 * 1024
    const Piece = 256 * 1024
    var base = matchy(Piece, 20_000, 21)
    let startMem = getOccupiedMem()
    var peak = 0
    var inHash = 14695981039346656037'u64
    var outHash = 14695981039346656037'u64
    var outCount = 0
    var enc = initZstdEncoder(1)
    var dec = initZstdDecoder()
    let outSink: ZstdSink = proc(c: openArray[byte]) =
      for b in c:
        outHash = (outHash xor uint64(b)) * 1099511628211'u64
      outCount += c.len
    let mid: ZstdSink = proc(c: openArray[byte]) =
      dec.feed(c, outSink)
      peak = max(peak, getOccupiedMem() - startMem)
    var written = 0
    var round = 0
    while written < Total:
      # Vary each piece a little so the stream is not a pure repeat.
      base[round mod Piece] = byte(round)
      for b in base:
        inHash = (inHash xor uint64(b)) * 1099511628211'u64
      enc.write(base, mid)
      written += Piece
      inc round
    enc.finish(mid)
    dec.finish()
    check outCount == written
    check outHash == inHash
    # Window 512 KiB: buffers stay within a few MiB regardless of 40 MB.
    check peak < 12 * 1024 * 1024
