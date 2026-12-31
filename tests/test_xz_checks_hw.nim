## X4: hardware CRC64/SHA-256 vs independent portable references.
##
## The accelerated paths must match the scalar checksum definitions for every
## length, alignment, incremental chunking and seeded continuation. Hardware
## tests are skipped (but reported) on hosts/compilers without the path.
import std/unittest
import packit/codecs/crc64
import packit/codecs/crc64_fast
import packit/codecs/sha256
import packit/codecs/sha256_fast

proc crc64Ref(state: uint64; data: openArray[byte]): uint64 =
  ## Portable byte-at-a-time CRC-64/XZ reference.
  result = state
  for b in data:
    let idx = int((result xor uint64(b)) and 0xff'u64)
    result = Crc64Table[idx] xor (result shr 8)

const RefShaK: array[64, uint32] = [
  0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32,
  0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
  0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32,
  0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
  0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32,
  0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
  0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32,
  0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
  0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32,
  0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
  0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32,
  0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
  0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32,
  0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
  0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32,
  0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32]

proc refCompress(h: var array[8, uint32]; blk: openArray[byte]) =
  var w: array[64, uint32]
  for i in 0 .. 15:
    let p = i * 4
    w[i] = (uint32(blk[p]) shl 24) or (uint32(blk[p + 1]) shl 16) or
           (uint32(blk[p + 2]) shl 8) or uint32(blk[p + 3])
  for i in 16 .. 63:
    let x = w[i - 15]
    let y = w[i - 2]
    let s0 = ((x shr 7) or (x shl 25)) xor
             ((x shr 18) or (x shl 14)) xor (x shr 3)
    let s1 = ((y shr 17) or (y shl 15)) xor
             ((y shr 19) or (y shl 13)) xor (y shr 10)
    w[i] = w[i - 16] + s0 + w[i - 7] + s1
  var a = h[0]
  var b = h[1]
  var c = h[2]
  var d = h[3]
  var e = h[4]
  var f = h[5]
  var g = h[6]
  var hh = h[7]
  for i in 0 .. 63:
    let S1 = ((e shr 6) or (e shl 26)) xor
             ((e shr 11) or (e shl 21)) xor
             ((e shr 25) or (e shl 7))
    let ch = (e and f) xor ((not e) and g)
    let t1 = hh + S1 + ch + RefShaK[i] + w[i]
    let S0 = ((a shr 2) or (a shl 30)) xor
             ((a shr 13) or (a shl 19)) xor
             ((a shr 22) or (a shl 10))
    let maj = (a and b) xor (a and c) xor (b and c)
    let t2 = S0 + maj
    hh = g
    g = f
    f = e
    e = d + t1
    d = c
    c = b
    b = a
    a = t1 + t2
  h[0] += a
  h[1] += b
  h[2] += c
  h[3] += d
  h[4] += e
  h[5] += f
  h[6] += g
  h[7] += hh

proc sha256Ref(data: openArray[byte]): array[32, byte] =
  ## Portable one-shot FIPS 180-4 SHA-256 reference.
  var h = [0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
           0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32]
  var off = 0
  while off + 64 <= data.len:
    refCompress(h, data.toOpenArray(off, off + 63))
    off += 64
  var tail: array[128, byte]
  let rem = data.len - off
  for i in 0 ..< rem:
    tail[i] = data[off + i]
  tail[rem] = 0x80'u8
  let padLen = if rem < 56: 64 else: 128
  let bitLen = uint64(data.len) * 8'u64
  for i in 0 .. 7:
    tail[padLen - 1 - i] = byte((bitLen shr (8 * i)) and 0xff'u64)
  refCompress(h, tail.toOpenArray(0, 63))
  if padLen == 128:
    refCompress(h, tail.toOpenArray(64, 127))
  for i in 0 .. 7:
    result[i * 4] = byte((h[i] shr 24) and 0xff'u32)
    result[i * 4 + 1] = byte((h[i] shr 16) and 0xff'u32)
    result[i * 4 + 2] = byte((h[i] shr 8) and 0xff'u32)
    result[i * 4 + 3] = byte(h[i] and 0xff'u32)

proc hex(data: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(data.len * 2)
  for i, b in data:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f)]

proc makeData(n: int): seq[byte] =
  result = newSeq[byte](n)
  var x = 0x12345678'u32
  for i in 0 ..< n:
    x = x * 1664525'u32 + 1013904223'u32
    result[i] = byte(x shr 24)

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

suite "XZ checksum acceleration":
  test "crc64 hardware matches scalar for lengths, alignments and states":
    let hw = crc64HardwareAvailable()
    if not hw:
      echo "    [SKIP] no hardware CRC64 path on this host"
    echo "    crc64 clmul kernel: ", hw
    let msg = makeData(300000 + 64)
    let init = crc64Init()
    let seeded = 0x0123456789abcdef'u64

    let empty: seq[byte] = @[]
    check crc64Ref(init, bytes("123456789")) ==
      not crc64(bytes("123456789"), 0'u64)
    check crc64Ref(init, empty) == init
    check crc64Feed(init, empty) == init
    check crc64Feed(init, []) == init
    if hw:
      check crc64HardwareFeed(init, []) == init

    proc checkPiece(piece: openArray[byte]) =
      let want0 = crc64Ref(init, piece)
      let want1 = crc64Ref(seeded, piece)
      check crc64Feed(init, piece) == want0
      check crc64Feed(seeded, piece) == want1
      check crc64Finish(crc64Feed(init, piece)) == crc64Finish(want0)
      check crc64(piece, 0x1234'u64) ==
        crc64Finish(crc64Ref(not 0x1234'u64, piece))
      if hw and piece.len > 0:
        check crc64HardwareFeed(init, piece) == want0
        check crc64HardwareFeed(seeded, piece) == want1
        let directFinal = not crc64HardwareFeed(not 0x1234'u64, piece)
        check directFinal == crc64(piece, 0x1234'u64)

    # Every short length across alignments, including empty/1-byte/short paths.
    for off in [0, 1, 7, 15, 16, 31, 33]:
      for n in 1 .. 600:
        checkPiece(msg.toOpenArray(off, off + n - 1))
      checkPiece(empty)

    # Fold-loop and chunk boundaries at larger sizes.
    for off in [0, 3, 16, 17, 31]:
      for n in [1023, 1024, 1025, 2047, 2048, 2049, 4095, 4096, 4097,
                8191, 8192, 8193, 65535, 65536, 65537, 65567, 100001,
                200003, 300000]:
        checkPiece(msg.toOpenArray(off, off + n - 1))
    for off in 1 .. 40:
      checkPiece(msg.toOpenArray(off, off + 140000 - 1))

    # Every two-way split of a short buffer, mixing scalar and hardware chunks.
    const smallStart = 17
    const smallLen = 257
    let wantSmall = crc64Ref(init,
      msg.toOpenArray(smallStart, smallStart + smallLen - 1))
    for cut in 0 .. smallLen:
      var s = init
      if cut > 0:
        s = crc64Feed(s,
          msg.toOpenArray(smallStart, smallStart + cut - 1))
      if cut < smallLen:
        s = crc64Feed(s,
          msg.toOpenArray(smallStart + cut, smallStart + smallLen - 1))
      check s == wantSmall
      if hw:
        var hs = init
        if cut > 0:
          hs = crc64HardwareFeed(hs,
            msg.toOpenArray(smallStart, smallStart + cut - 1))
        if cut < smallLen:
          hs = crc64HardwareFeed(hs,
            msg.toOpenArray(smallStart + cut, smallStart + smallLen - 1))
        check hs == wantSmall

    # Irregular growing chunks over a large buffer.
    var autoState = init
    var hwState = init
    var pos = 0
    var step = 17
    while pos < 250000:
      let n = min(step, 250000 - pos)
      autoState = crc64Feed(autoState, msg.toOpenArray(pos, pos + n - 1))
      if hw:
        hwState = crc64HardwareFeed(hwState,
          msg.toOpenArray(pos, pos + n - 1))
      pos += n
      step = step * 3 div 2 + 1
      if step > 70000:
        step = 19
    check autoState == crc64Ref(init, msg.toOpenArray(0, 249999))
    if hw:
      check hwState == autoState

  test "sha256 hardware matches scalar for lengths, alignments and chunking":
    let hw = sha256HardwareAvailable()
    if not hw:
      echo "    [SKIP] no hardware SHA-256 path on this host"
    echo "    sha256 sha-ni kernel: ", hw
    let msg = makeData(300000 + 64)

    let empty: seq[byte] = @[]
    check hex(sha256Ref(empty)) ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check hex(sha256(bytes("abc"))) ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let abc = bytes("abc")
    check sha256(abc) == sha256Ref(abc)
    check sha256(empty) == sha256Ref(empty)

    for off in [0, 1, 7, 15, 31, 63]:
      for n in 1 .. 600:
        check sha256(msg.toOpenArray(off, off + n - 1)) ==
          sha256Ref(msg.toOpenArray(off, off + n - 1))
      for n in [1023, 1024, 1025, 4095, 4096, 4097, 8191, 8192, 8193,
                65535, 65536, 65537, 70001, 100001, 200003, 300000]:
        check sha256(msg.toOpenArray(off, off + n - 1)) ==
          sha256Ref(msg.toOpenArray(off, off + n - 1))

    # Incremental paths: 1-byte feeds (portable compression), odd/growing
    # chunk sizes (buffer refill plus hardware bulk) and every split.
    const oneByteStart = 5
    const oneByteLen = 1000
    let oneByteWant = sha256Ref(
      msg.toOpenArray(oneByteStart, oneByteStart + oneByteLen - 1))
    var h = sha256Init()
    for i in 0 ..< oneByteLen:
      sha256Update(h, msg.toOpenArray(oneByteStart + i, oneByteStart + i))
    check h.sha256Finish() == oneByteWant

    const growStart = 3
    const growLen = 250000
    let growWant = sha256Ref(
      msg.toOpenArray(growStart, growStart + growLen - 1))
    h = sha256Init()
    var pos = 0
    var step = 1
    while pos < growLen:
      let n = min(step, growLen - pos)
      sha256Update(h, msg.toOpenArray(
        growStart + pos, growStart + pos + n - 1))
      pos += n
      step = step * 3 div 2 + 1
      if step > 70001:
        step = 13
    check h.sha256Finish() == growWant

    const splitStart = 9
    const splitLen = 300
    let splitWant = sha256Ref(
      msg.toOpenArray(splitStart, splitStart + splitLen - 1))
    for cut in 0 .. splitLen:
      var s = sha256Init()
      if cut > 0:
        sha256Update(s,
          msg.toOpenArray(splitStart, splitStart + cut - 1))
      if cut < splitLen:
        sha256Update(s,
          msg.toOpenArray(splitStart + cut, splitStart + splitLen - 1))
      check s.sha256Finish() == splitWant

    # 1,000,000 'a' NIST vector exercises many hardware blocks.
    var million = newSeq[byte](1_000_000)
    for i in 0 ..< million.len:
      million[i] = byte('a')
    check hex(sha256(million)) ==
      "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
    check sha256(million) == sha256Ref(million)
