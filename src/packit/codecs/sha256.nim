## Pure-Nim SHA-256 (FIPS 180-4) used by .xz stream integrity checks.
##
## No external library is required. The implementation is incremental so
## blocks can be checked without buffering their entire uncompressed data.
## Complete 64-byte blocks are compressed with SHA-NI when available at
## runtime (x86_64 GCC/Clang); the portable compression path remains the
## fallback and handles padding/final blocks.

import ./sha256_fast

const
  Sha256K: array[64, uint32] = [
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

type
  Sha256* = object
    h*: array[8, uint32]
    buf: array[64, byte]
    bufLen: int
    totalLen: uint64

proc rotr(x: uint32; n: uint32): uint32 {.inline.} =
  (x shr n) or (x shl (32'u32 - n))

proc sha256Init*(): Sha256 =
  result.h = [0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
              0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32]
  result.bufLen = 0
  result.totalLen = 0'u64

proc compressBlock(s: var Sha256; blk: openArray[byte]) =
  var w: array[64, uint32]
  for i in 0 .. 15:
    let p = i * 4
    w[i] = (uint32(blk[p]) shl 24) or (uint32(blk[p + 1]) shl 16) or
           (uint32(blk[p + 2]) shl 8) or uint32(blk[p + 3])
  for i in 16 .. 63:
    let s0 = rotr(w[i - 15], 7) xor rotr(w[i - 15], 18) xor (w[i - 15] shr 3)
    let s1 = rotr(w[i - 2], 17) xor rotr(w[i - 2], 19) xor (w[i - 2] shr 10)
    w[i] = w[i - 16] + s0 + w[i - 7] + s1

  var a = s.h[0]
  var b = s.h[1]
  var c = s.h[2]
  var d = s.h[3]
  var e = s.h[4]
  var f = s.h[5]
  var g = s.h[6]
  var h = s.h[7]

  for i in 0 .. 63:
    let S1 = rotr(e, 6) xor rotr(e, 11) xor rotr(e, 25)
    let ch = (e and f) xor ((not e) and g)
    let temp1 = h + S1 + ch + Sha256K[i] + w[i]
    let S0 = rotr(a, 2) xor rotr(a, 13) xor rotr(a, 22)
    let maj = (a and b) xor (a and c) xor (b and c)
    let temp2 = S0 + maj
    h = g
    g = f
    f = e
    e = d + temp1
    d = c
    c = b
    b = a
    a = temp1 + temp2

  s.h[0] += a
  s.h[1] += b
  s.h[2] += c
  s.h[3] += d
  s.h[4] += e
  s.h[5] += f
  s.h[6] += g
  s.h[7] += h

proc sha256Update*(s: var Sha256; data: openArray[byte]) =
  ## Feed more bytes into a running SHA-256 state.
  let n = data.len
  s.totalLen += uint64(n)
  if n == 0:
    return
  var i = 0
  if s.bufLen > 0:
    let take = min(64 - s.bufLen, n)
    copyMem(addr s.buf[s.bufLen], unsafeAddr data[0], take)
    s.bufLen += take
    i += take
    if s.bufLen == 64:
      s.compressBlock(s.buf)
      s.bufLen = 0
  if i + 64 <= n:
    let full = (n - i) and not 63
    if sha256HardwareAvailable() and
        sha256HardwareCompress(addr s.h[0], unsafeAddr data[i], full):
      i += full
    while i + 64 <= n:
      s.compressBlock(data.toOpenArray(i, i + 63))
      i += 64
  if i < n:
    let tail = n - i
    copyMem(addr s.buf[0], unsafeAddr data[i], tail)
    s.bufLen = tail

proc sha256Finish*(s: var Sha256): array[32, byte] =
  ## Finalize the digest (does not mutate the caller's state after return).
  let bitLen = s.totalLen * 8'u64
  s.buf[s.bufLen] = 0x80'u8
  inc s.bufLen
  if s.bufLen > 56:
    while s.bufLen < 64:
      s.buf[s.bufLen] = 0'u8
      inc s.bufLen
    s.compressBlock(s.buf)
    s.bufLen = 0
  while s.bufLen < 56:
    s.buf[s.bufLen] = 0'u8
    inc s.bufLen
  for i in 0 .. 7:
    s.buf[56 + i] = byte((bitLen shr (56 - 8 * i)) and 0xff'u64)
  s.compressBlock(s.buf)
  for i in 0 .. 7:
    result[i * 4] = byte((s.h[i] shr 24) and 0xff'u32)
    result[i * 4 + 1] = byte((s.h[i] shr 16) and 0xff'u32)
    result[i * 4 + 2] = byte((s.h[i] shr 8) and 0xff'u32)
    result[i * 4 + 3] = byte(s.h[i] and 0xff'u32)

proc sha256*(data: openArray[byte]): array[32, byte] =
  ## One-shot SHA-256 digest.
  var s = sha256Init()
  s.sha256Update(data)
  s.sha256Finish()
