## CRC-64/XZ (ECMA-182 reflected) used by the .xz file format.
##
## Polynomial (reflected): 0xC96C5795D7870F42
## Init: 0, RefIn: true, RefOut: true, XorOut: 0.
##
## Like CRC-32 in io.nim, the public ``crc64`` value is the finalized form;
## ``crc64Update`` chains finalized values and ``crc64Init``/``crc64Feed``/
## ``crc64Finish`` expose the raw running state.

import ./crc64_fast

const
  Crc64Poly = 0xC96C5795D7870F42'u64

proc makeCrc64Tables(): array[8, array[256, uint64]] =
  for i in 0'u32 .. 255'u32:
    var c = uint64(i)
    for _ in 0 .. 7:
      if (c and 1'u64) != 0'u64:
        c = Crc64Poly xor (c shr 1)
      else:
        c = c shr 1
    result[0][i] = c
  for i in 0 .. 255:
    var c = result[0][i]
    for k in 1 .. 7:
      c = result[0][int(c and 0xff'u64)] xor (c shr 8)
      result[k][i] = c

const Crc64Tables* = makeCrc64Tables()
const Crc64Table* = Crc64Tables[0]

proc crc64Init*(): uint64 {.inline.} =
  ## Initial raw CRC64 state (not finalized).
  0xffffffffffffffff'u64

proc crc64Finish*(c: uint64): uint64 {.inline.} =
  ## Finalize a raw CRC64 state.
  not c

proc crc64Feed*(state: uint64; data: openArray[byte]): uint64 =
  ## Feed bytes into a raw (unfinalized) CRC64 state.
  ##
  ## The hot loop reads only fully in-bounds 8-byte words (``i + 8 <= n``)
  ## and indexes the 8x256 lookup table with masked bytes, so the unchecked
  ## pointer accesses below cannot leave the input or table storage.
  result = state
  let n = data.len
  if n == 0:
    return
  when Crc64ClmulSupported:
    if crc64HardwareAvailable() and n >= 16:
      return crc64HardwareFeed(state, data)
  let p = cast[ptr UncheckedArray[byte]](unsafeAddr data[0])
  let tab = cast[ptr UncheckedArray[uint64]](unsafeAddr Crc64Tables[0][0])
  var i = 0
  while i + 8 <= n:
    var lo: uint64
    when cpuEndian == littleEndian:
      copyMem(addr lo, addr p[i], 8)
    else:
      lo = uint64(p[i]) or (uint64(p[i + 1]) shl 8) or
           (uint64(p[i + 2]) shl 16) or (uint64(p[i + 3]) shl 24) or
           (uint64(p[i + 4]) shl 32) or (uint64(p[i + 5]) shl 40) or
           (uint64(p[i + 6]) shl 48) or (uint64(p[i + 7]) shl 56)
    lo = lo xor result
    result = tab[7 * 256 + int(lo and 0xff'u64)] xor
             tab[6 * 256 + int((lo shr 8) and 0xff'u64)] xor
             tab[5 * 256 + int((lo shr 16) and 0xff'u64)] xor
             tab[4 * 256 + int((lo shr 24) and 0xff'u64)] xor
             tab[3 * 256 + int((lo shr 32) and 0xff'u64)] xor
             tab[2 * 256 + int((lo shr 40) and 0xff'u64)] xor
             tab[1 * 256 + int((lo shr 48) and 0xff'u64)] xor
             tab[0 * 256 + int((lo shr 56) and 0xff'u64)]
    inc i, 8
  while i < n:
    let idx = int((result xor uint64(p[i])) and 0xff'u64)
    result = tab[idx] xor (result shr 8)
    inc i

proc crc64*(data: openArray[byte]; start: uint64 = 0'u64): uint64 =
  ## Compute CRC-64/XZ over ``data``, optionally continuing from ``start``.
  crc64Finish(crc64Feed(not start, data))

proc crc64Update*(state: uint64; data: openArray[byte]): uint64 =
  ## Update a running finalized CRC64 value with more data.
  if data.len == 0:
    return state
  crc64Finish(crc64Feed(not state, data))
