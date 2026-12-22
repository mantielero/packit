## CRC64, SHA-256, XZ varint, check-state and property helpers.

import std/unittest
import packit
import packit/codecs/crc64
import packit/codecs/sha256
import packit/codecs/xz_varint
import packit/codecs/lzma_common

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc hex(data: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(data.len * 2)
  for i, b in data:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f)]

suite "XZ checksums and helpers":
  test "crc64 known vector and incremental updates":
    check crc64(bytes("123456789")) == 0x995DC9BBDF1939FA'u64
    check crc64(newSeq[byte](0)) == 0'u64
    let msg = bytes("The quick brown fox jumps over the lazy dog")
    let oneShot = crc64(msg)
    check crc64Update(crc64(newSeq[byte](0)), msg) == oneShot
    var st = crc64Init()
    for i in 0 ..< msg.len:
      st = crc64Feed(st, [msg[i]])
    check crc64Finish(st) == oneShot
    # Split at every position matches the one-shot value.
    for cut in 0 .. msg.len:
      var s = crc64Init()
      s = crc64Feed(s, msg.toOpenArray(0, cut - 1))
      s = crc64Feed(s, msg.toOpenArray(cut, msg.len - 1))
      check crc64Finish(s) == oneShot

  test "sha256 standard vectors and incremental hashing":
    check hex(sha256(newSeq[byte](0))) ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check hex(sha256(bytes("abc"))) ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    check hex(sha256(bytes(
      "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"))) ==
      "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    let msg = bytes("sha256 incremental message 0123456789" & "xyz")
    let expected = sha256(msg)
    var h = sha256Init()
    var pos = 0
    while pos < msg.len:
      let n = min((pos mod 7) + 1, msg.len - pos)
      sha256Update(h, msg.toOpenArray(pos, pos + n - 1))
      pos += n
    check h.sha256Finish() == expected

  test "xz varints encode/decode roundtrip and bounds":
    var buf: seq[byte] = @[]
    let values = [0'u64, 1'u64, 127'u64, 128'u64, 255'u64, 16383'u64,
                  16384'u64, 114800'u64, 0x3FFF_FFFF'u64,
                  0x7FFF_FFFF_FFFF_FFFF'u64]
    for v in values:
      buf.setLen(0)
      writeXzVarint(v, buf)
      check buf.len == xzVarintSize(v)
      check buf.len <= XzVarintMaxBytes
      var pos = 0
      check decodeXzVarint(buf, pos) == v
      check pos == buf.len
      check encodeXzVarint(v) == buf

    # Interior zero groups are canonical (f0 80 07 = 114800).
    var pos = 0
    check decodeXzVarint([0xF0'u8, 0x80, 0x07], pos) == 114800'u64
    check pos == 3

    # Trailing zero byte is overlong/non-canonical.
    pos = 0
    expect PackitFormatError:
      discard decodeXzVarint([0x80'u8, 0x00], pos)

    # Truncated continuation.
    pos = 0
    expect PackitFormatError:
      discard decodeXzVarint([0x80'u8], pos)

    # More than nine bytes.
    let ten = [0xFF'u8, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F]
    pos = 0
    expect PackitFormatError:
      discard decodeXzVarint(ten, pos)

    expect PackitFormatError:
      discard encodeXzVarint(0x8000_0000_0000_0000'u64)

    var val = 0'u64
    pos = 0
    check tryDecodeXzVarint([0x05'u8], pos, val)
    check val == 5'u64
    pos = 0
    check not tryDecodeXzVarint([0x80'u8, 0x00], pos, val)
    check pos == 0

  test "incremental XZ checks and wire byte order":
    let msg = bytes("packit xz check state test")
    check xzCheckSize(xcNone) == 0
    check xzCheckSize(xcCrc32) == 4
    check xzCheckSize(xcCrc64) == 8
    check xzCheckSize(xcSha256) == 32
    check xzCheckIdByte(xcNone) == 0'u8
    check xzCheckIdByte(xcCrc32) == 1'u8
    check xzCheckIdByte(xcCrc64) == 4'u8
    check xzCheckIdByte(xcSha256) == 10'u8
    check parseXzCheckId(4'u8) == xcCrc64
    expect PackitUnsupportedError:
      discard parseXzCheckId(2'u8)

    let crcState = xzCheckValue(msg, xcCrc32)
    check crcState[0] == byte(crc32(msg) and 0xff'u32)
    check crcState[3] == byte((crc32(msg) shr 24) and 0xff'u32)
    let crc64State = xzCheckValue(msg, xcCrc64)
    let c64 = crc64(msg)
    for i in 0 .. 7:
      check crc64State[i] == byte((c64 shr (8 * i)) and 0xff'u64)
    let shaState = xzCheckValue(msg, xcSha256)
    let expectedSha = sha256(msg)
    for i in 0 .. 31:
      check shaState[i] == expectedSha[i]

    for id in [xcNone, xcCrc32, xcCrc64, xcSha256]:
      var inc = initXzCheck(id)
      var pos = 0
      while pos < msg.len:
        let n = min(3, msg.len - pos)
        inc.updateXzCheck(msg.toOpenArray(pos, pos + n - 1))
        pos += n
      let a = inc.finishXzCheck()
      let b = xzCheckValue(msg, id)
      for i in 0 .. 31:
        check a[i] == b[i]

  test "LZMA property byte and LZMA2 dictionary sizes":
    for lc in 0 .. 4:
      for lp in 0 .. (4 - lc):
        for pb in 0 .. 4:
          let b = encodeLzmaPropsByte(uint8(lc), uint8(lp), uint8(pb))
          let (rlc, rlp, rpb) = parseLzmaPropsByte(b)
          check int(rlc) == lc
          check int(rlp) == lp
          check int(rpb) == pb
    check encodeLzmaPropsByte(3'u8, 0'u8, 2'u8) == 0x5D'u8
    check parseLzmaPropsByte(0x5D'u8) == (3'u8, 0'u8, 2'u8)
    expect PackitFormatError:
      discard parseLzmaPropsByte(225'u8)
    # lc + lp > 4 is invalid even though lc <= 8 and lp <= 4.
    expect PackitFormatError:
      discard parseLzmaPropsByte(byte((0 * 5 + 2) * 9 + 3))
    expect PackitFormatError:
      discard encodeLzmaPropsByte(3'u8, 2'u8, 2'u8)

    check xzLzma2DictSize(0'u8) == 4096'u32
    check xzLzma2DictSize(1'u8) == 6144'u32
    check xzLzma2DictSize(40'u8) == 0xFFFF_FFFF'u32
    for requested in [4096'u32, 8192'u32, 65536'u32, 1024'u32 * 1024'u32,
                      8'u32 * 1024'u32 * 1024'u32,
                      64'u32 * 1024'u32 * 1024'u32]:
      let p = xzLzma2PropForDict(requested)
      check xzLzma2DictSize(p) >= requested
    expect PackitFormatError:
      discard xzLzma2DictSize(0x40'u8)
    expect PackitFormatError:
      discard xzLzma2DictSize(41'u8)

    check lzmaStateAfterLiteral(0'u32) == 0'u32
    check lzmaStateAfterLiteral(4'u32) == 1'u32
    check lzmaStateAfterLiteral(12'u32) == 6'u32
    check lzmaStateAfterMatch(0'u32) == 7'u32
    check lzmaStateAfterMatch(7'u32) == 10'u32
    check lzmaStateAfterRep(0'u32) == 8'u32
    check lzmaStateAfterRep(7'u32) == 11'u32
    check lzmaStateAfterShortRep(0'u32) == 9'u32
    check lzmaLenToPosState(0'u32) == 0'u32
    check lzmaLenToPosState(3'u32) == 3'u32
    check lzmaLenToPosState(100'u32) == 3'u32
