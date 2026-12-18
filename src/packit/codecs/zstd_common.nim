## Zstandard (RFC 8878) shared constants, tables, XXH64 and the reverse
## bit reader. Own pure-Nim implementation; see `ZSTD_PLAN.md`.
##
## Internal modules report corruption through `ZErr` codes instead of raising:
## on MinGW every proc that can raise pays a thread-local error-flag cost, so
## hot loops stay non-raising and the public entry points translate codes to
## packit errors.

import std/bitops

{.push checks: off.}

when defined(zstdProf):
  proc rdtsc*(): uint64 {.importc: "__rdtsc", header: "<x86intrin.h>".}
  var profT*: array[8, uint64]

const
  ZstdMagic* = 0xFD2FB528'u32
  ZstdSkipMagicLo* = 0x184D2A50'u32
  ZstdSkipMagicMask* = 0xFFFFFFF0'u32
  BlockMax* = 128 * 1024
  WindowMin* = 1024'u64
  HufMaxBits* = 11
  HufMaxSyms* = 256
  FseMaxLog* = 9
  MaxLLCode* = 35
  MaxMLCode* = 52
  MaxOFCode* = 31
  LLMaxLog* = 9
  MLMaxLog* = 9
  OFMaxLog* = 8
  LLDefaultLog* = 6
  MLDefaultLog* = 6
  OFDefaultLog* = 5
  ## Largest ratio a conforming stream can reach (RLE blocks: 4 input bytes
  ## yield `BlockMax`), used to reject forged content sizes before allocating.
  MaxExpansion* = 32768'u64
  ExpansionSlack* = 1024'u64

type
  ZstdSink* = proc(chunk: openArray[byte]) {.closure.}
    ## Receives output chunks of a streaming encoder or decoder (each at most
    ## about 128 KiB).

  ZErr* = enum
    zeOk
    zeCorrupt       ## malformed data
    zeTruncated     ## input ended early
    zeLimit         ## configured output/window limit exceeded
    zeUnsupported   ## valid but unsupported (dictionary, reserved features)
    zeChecksum      ## XXH64 content checksum mismatch

const
  LLBase* = [0'u32, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20,
    22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
    32768, 65536]
  LLExtra* = [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
    3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
  MLBase* = [3'u32, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20,
    21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 37, 39, 41, 43,
    47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771,
    65539]
  MLExtra* = [0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10,
    11, 12, 13, 14, 15, 16]
  LLDefaultNorm* = [4'i16, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2,
    2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
  OFDefaultNorm* = [1'i16, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, -1, -1, -1, -1, -1]
  MLDefaultNorm* = [1'i16, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    -1, -1, -1, -1, -1, -1, -1]

proc errMessage*(e: ZErr): string =
  case e
  of zeOk: "ok"
  of zeCorrupt: "Corrupt Zstandard data"
  of zeTruncated: "Truncated Zstandard data"
  of zeLimit: "Zstandard output or window exceeds the configured limit"
  of zeUnsupported: "Unsupported Zstandard feature (dictionary or reserved bits)"
  of zeChecksum: "Zstandard content checksum mismatch"

# ---------------------------------------------------------------------------
# Little-endian loads/stores (unaligned, via copyMem)

proc load16*(p: ptr UncheckedArray[byte]; i: int): uint32 {.inline.} =
  uint32(p[i]) or (uint32(p[i + 1]) shl 8)

proc load32*(p: ptr UncheckedArray[byte]; i: int): uint32 {.inline.} =
  var v: uint32
  copyMem(addr v, addr p[i], 4)
  v

proc load64*(p: ptr UncheckedArray[byte]; i: int): uint64 {.inline.} =
  var v: uint64
  copyMem(addr v, addr p[i], 8)
  v

proc builtinClz32(x: uint32): cint {.importc: "__builtin_clz", nodecl.}
proc builtinCtz64(x: uint64): cint {.importc: "__builtin_ctzll", nodecl.}

proc highBit32*(x: uint32): int {.inline, raises: [].} =
  ## Index of the highest set bit (x > 0).
  31 - int(builtinClz32(x))

proc highBit32Ct*(x: uint32): int =
  ## Same as highBit32, usable at compile time.
  31 - countLeadingZeroBits(x)

proc lowBit64*(x: uint64): int {.inline, raises: [].} =
  ## Index of the lowest set bit (x > 0).
  int(builtinCtz64(x))

# ---------------------------------------------------------------------------
# XXH64 (seed 0), incremental

const
  P1 = 11400714785074694791'u64
  P2 = 14029467366897019727'u64
  P3 = 1609587929392839161'u64
  P4 = 9650029242287828579'u64
  P5 = 2870177450012600261'u64

proc rotl(x: uint64; r: int): uint64 {.inline.} = (x shl r) or (x shr (64 - r))

proc xround(acc, v: uint64): uint64 {.inline.} = rotl(acc + v * P2, 31) * P1

proc xmerge(acc, v: uint64): uint64 {.inline.} = (acc xor xround(0, v)) * P1 + P4

type
  Xxh64* = object
    v1, v2, v3, v4: uint64
    total: uint64
    mem: array[32, byte]
    memLen: int

proc initXxh64*(): Xxh64 =
  result.v1 = P1 + P2
  result.v2 = P2
  result.v3 = 0
  result.v4 = 0'u64 - P1

proc update*(h: var Xxh64; data: ptr UncheckedArray[byte]; n: int) =
  if n <= 0:
    return
  h.total += uint64(n)
  var i = 0
  if h.memLen > 0:
    let take = min(32 - h.memLen, n)
    copyMem(addr h.mem[h.memLen], addr data[0], take)
    h.memLen += take
    i = take
    if h.memLen < 32:
      return
    let m = cast[ptr UncheckedArray[byte]](addr h.mem[0])
    h.v1 = xround(h.v1, load64(m, 0))
    h.v2 = xround(h.v2, load64(m, 8))
    h.v3 = xround(h.v3, load64(m, 16))
    h.v4 = xround(h.v4, load64(m, 24))
    h.memLen = 0
  var v1 = h.v1
  var v2 = h.v2
  var v3 = h.v3
  var v4 = h.v4
  while i + 32 <= n:
    v1 = xround(v1, load64(data, i))
    v2 = xround(v2, load64(data, i + 8))
    v3 = xround(v3, load64(data, i + 16))
    v4 = xround(v4, load64(data, i + 24))
    i += 32
  h.v1 = v1
  h.v2 = v2
  h.v3 = v3
  h.v4 = v4
  if i < n:
    copyMem(addr h.mem[0], addr data[i], n - i)
    h.memLen = n - i

proc digest*(h: Xxh64): uint64 =
  var r: uint64
  if h.total >= 32'u64:
    r = rotl(h.v1, 1) + rotl(h.v2, 7) + rotl(h.v3, 12) + rotl(h.v4, 18)
    r = xmerge(r, h.v1)
    r = xmerge(r, h.v2)
    r = xmerge(r, h.v3)
    r = xmerge(r, h.v4)
  else:
    r = P5
  r += h.total
  let m = cast[ptr UncheckedArray[byte]](unsafeAddr h.mem[0])
  var i = 0
  while i + 8 <= h.memLen:
    r = rotl(r xor xround(0, load64(m, i)), 27) * P1 + P4
    i += 8
  if i + 4 <= h.memLen:
    r = rotl(r xor (uint64(load32(m, i)) * P1), 23) * P2 + P3
    i += 4
  while i < h.memLen:
    r = rotl(r xor (uint64(m[i]) * P5), 11) * P1
    inc i
  r = r xor (r shr 33)
  r *= P2
  r = r xor (r shr 29)
  r *= P3
  r xor (r shr 32)

# ---------------------------------------------------------------------------
# Reverse (backward) bit reader used by FSE and Huffman streams.
#
# `buf` is an 8-byte window of the stream (little-endian load, so the byte at
# the highest address is on top) and `cons` counts the bits already taken from
# the top. Reads never shift `buf`: each one is a variable shift of the same
# word plus an add on `cons`, so the dependency chain between consecutive
# reads is a single addition. `refill` slides the window towards the start of
# the stream. The highest set bit of the last byte is a sentinel dropped at
# init; the stream is consumed exactly when `p == 0 and cons == 64`.

type
  RBits* = object
    data*: ptr UncheckedArray[byte]
    p*: int        ## index of the first byte of the window
    buf*: uint64
    cons*: int     ## bits consumed from the top of `buf` (> 64: over-read)

proc initRBits*(r: var RBits; data: ptr UncheckedArray[byte]; n: int): bool =
  ## False when the stream is empty or its last byte is zero (no sentinel).
  if n <= 0:
    return false
  let last = data[n - 1]
  if last == 0:
    return false
  r.data = data
  if n >= 8:
    r.p = n - 8
    r.buf = load64(data, n - 8)
    r.cons = 8 - highBit32(uint32(last))
  else:
    var v = 0'u64
    for i in 0 ..< n:
      v = v or (uint64(data[i]) shl (8 * i))
    r.p = 0
    r.buf = v
    r.cons = (8 - n) * 8 + 8 - highBit32(uint32(last))
  true

proc refillNearStart(r: RBits): RBits {.noinline.} =
  ## Window within 8 bytes of the stream start. Taken and returned by value so
  ## that callers keep their reader in registers (an address-taken reader
  ## lives in memory and makes every bit read a store-forwarding round trip).
  result = r
  var k = r.cons shr 3
  if k > r.p:
    k = r.p
  result.p -= k
  result.cons -= 8 * k
  result.buf = load64(r.data, result.p)

template refillFast*(r: var RBits) =
  ## `refill` for callers that know `r.p >= 8`.
  let k = r.cons shr 3
  r.p -= k
  r.cons = r.cons and 7
  r.buf = load64(r.data, r.p)

template refill*(r: var RBits) =
  ## Slide the window so that at least 57 bits are available, as far as the
  ## stream allows. Callers consume at most 57 bits between refills.
  if r.p >= 8:
    let k = r.cons shr 3
    r.p -= k
    r.cons = r.cons and 7
    r.buf = load64(r.data, r.p)
  elif r.p > 0:
    r = refillNearStart(r)

proc peek*(r: RBits; n: int): uint32 {.inline.} =
  ## Next `n` (0..32) bits without consuming them.
  uint32(((r.buf shl (r.cons and 63)) shr 1) shr (63 - n))

proc skip*(r: var RBits; n: int) {.inline.} =
  r.cons += n

proc readBits*(r: var RBits; n: int): uint32 {.inline.} =
  result = peek(r, n)
  r.cons += n

proc atEnd*(r: RBits): bool {.inline.} =
  ## Every bit consumed exactly (required at the end of each stream).
  r.p == 0 and r.cons == 64

proc overRead*(r: RBits): bool {.inline.} =
  r.cons > 64

