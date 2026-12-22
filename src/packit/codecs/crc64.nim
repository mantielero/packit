## CRC-64/XZ (ECMA-182 reflected) used by the .xz file format.
##
## Polynomial (reflected): 0xC96C5795D7870F42
## Init: 0, RefIn: true, RefOut: true, XorOut: 0.
##
## Like CRC-32 in io.nim, the public ``crc64`` value is the finalized form;
## ``crc64Update`` chains finalized values and ``crc64Init``/``crc64Feed``/
## ``crc64Finish`` expose the raw running state.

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
  result = state
  var i = 0
  let n = data.len
  while i + 8 <= n:
    let lo = result xor (uint64(data[i]) or (uint64(data[i + 1]) shl 8) or
                         (uint64(data[i + 2]) shl 16) or
                         (uint64(data[i + 3]) shl 24) or
                         (uint64(data[i + 4]) shl 32) or
                         (uint64(data[i + 5]) shl 40) or
                         (uint64(data[i + 6]) shl 48) or
                         (uint64(data[i + 7]) shl 56))
    result = Crc64Tables[7][int(lo and 0xff'u64)] xor
             Crc64Tables[6][int((lo shr 8) and 0xff'u64)] xor
             Crc64Tables[5][int((lo shr 16) and 0xff'u64)] xor
             Crc64Tables[4][int((lo shr 24) and 0xff'u64)] xor
             Crc64Tables[3][int((lo shr 32) and 0xff'u64)] xor
             Crc64Tables[2][int((lo shr 40) and 0xff'u64)] xor
             Crc64Tables[1][int((lo shr 48) and 0xff'u64)] xor
             Crc64Tables[0][int((lo shr 56) and 0xff'u64)]
    inc(i, 8)
  while i < n:
    let idx = int((result xor uint64(data[i])) and 0xff'u64)
    result = Crc64Tables[0][idx] xor (result shr 8)
    inc i

proc crc64*(data: openArray[byte]; start: uint64 = 0'u64): uint64 =
  ## Compute CRC-64/XZ over ``data``, optionally continuing from ``start``.
  crc64Finish(crc64Feed(not start, data))

proc crc64Update*(state: uint64; data: openArray[byte]): uint64 =
  ## Update a running finalized CRC64 value with more data.
  if data.len == 0:
    return state
  crc64Finish(crc64Feed(not state, data))
