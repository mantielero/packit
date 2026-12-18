## Zstandard Huffman literals: tree description parsing and stream decoding.
## Encoder-side code lives in `zstd_huf_enc.nim`.

import ./zstd_common
import ./zstd_fse

{.push checks: off.}

const
  HufTableSize = 1 shl HufMaxBits
  HufWeightLog = 6
  HufWeightMaxSym = 11

type
  HufDTable* = object
    maxBits*: int
    ## entry = symbol | (code length shl 8), indexed by the next `maxBits` bits
    entries*: array[HufTableSize, uint16]

proc weightsToTable(t: var HufDTable; w: var array[HufMaxSyms, uint8];
                    nExplicit: int): ZErr =
  ## `w[0 ..< nExplicit]` are the stored weights; the last symbol's weight is
  ## implied so that the Kraft sum is exactly a power of two.
  var sum = 0'u32
  for i in 0 ..< nExplicit:
    if w[i] > byte(HufMaxBits):
      return zeCorrupt
    if w[i] > 0'u8:
      sum += 1'u32 shl (int(w[i]) - 1)
  if sum == 0'u32:
    return zeCorrupt
  let maxBits = highBit32(sum) + 1
  if maxBits > HufMaxBits:
    return zeCorrupt
  let rest = (1'u32 shl maxBits) - sum
  if rest == 0'u32 or (rest and (rest - 1'u32)) != 0'u32:
    return zeCorrupt
  if nExplicit >= HufMaxSyms:
    return zeCorrupt
  w[nExplicit] = uint8(highBit32(rest) + 1)
  let nSyms = nExplicit + 1
  var count: array[HufMaxBits + 2, uint32]
  for i in 0 ..< nSyms:
    inc count[w[i]]
  var rank: array[HufMaxBits + 2, uint32]
  var start = 0'u32
  for k in 1 .. maxBits:
    rank[k] = start
    start += count[k] shl (k - 1)
  if start != (1'u32 shl maxBits):
    return zeCorrupt
  for s in 0 ..< nSyms:
    let k = int(w[s])
    if k == 0:
      continue
    let len = 1'u32 shl (k - 1)
    let e = uint16(s) or (uint16(maxBits + 1 - k) shl 8)
    var p = rank[k]
    for _ in 0 ..< int(len):
      t.entries[p] = e
      inc p
    rank[k] += len
  t.maxBits = maxBits
  zeOk

proc readHufTree*(t: var HufDTable; src: ptr UncheckedArray[byte]; n: int;
                  used: var int): ZErr =
  ## Parse the Huffman tree description at `src`; `used` = bytes consumed.
  if n < 1:
    return zeTruncated
  let hdr = int(src[0])
  var w: array[HufMaxSyms, uint8]
  var nExplicit: int
  if hdr >= 128:
    nExplicit = hdr - 127
    let nb = (nExplicit + 1) shr 1
    if 1 + nb > n:
      return zeTruncated
    for i in 0 ..< nExplicit:
      let b = src[1 + (i shr 1)]
      w[i] = if (i and 1) == 0: b shr 4 else: b and 0xF'u8
    used = 1 + nb
  else:
    if hdr == 0:
      return zeCorrupt
    if 1 + hdr > n:
      return zeTruncated
    let body = cast[ptr UncheckedArray[byte]](addr src[1])
    var norm: NormCounts
    var symCount, log, tableUsed: int
    var err = readNCount(body, hdr, HufWeightMaxSym, HufWeightLog, norm,
                         symCount, log, tableUsed)
    if err != zeOk:
      return err
    var ft: FseDTable
    err = buildFseDTable(ft, norm, symCount, log)
    if err != zeOk:
      return err
    var r: RBits
    let rest = hdr - tableUsed
    if rest <= 0 or not initRBits(r, cast[ptr UncheckedArray[byte]](addr body[tableUsed]), rest):
      return zeCorrupt
    refill(r)
    var s1 = int(readBits(r, log))
    var s2 = int(readBits(r, log))
    nExplicit = 0
    # Two interleaved states; the stream ends when an update would read past
    # its start, at which point the other state's symbol is the last one.
    while true:
      if nExplicit >= HufMaxSyms - 1:
        return zeCorrupt
      w[nExplicit] = ft.entries[s1].symbol
      inc nExplicit
      refill(r)
      s1 = int(ft.entries[s1].newState) + int(readBits(r, int(ft.entries[s1].nbBits)))
      if overRead(r):
        w[nExplicit] = ft.entries[s2].symbol
        inc nExplicit
        break
      if nExplicit >= HufMaxSyms - 1:
        return zeCorrupt
      w[nExplicit] = ft.entries[s2].symbol
      inc nExplicit
      refill(r)
      s2 = int(ft.entries[s2].newState) + int(readBits(r, int(ft.entries[s2].nbBits)))
      if overRead(r):
        w[nExplicit] = ft.entries[s1].symbol
        inc nExplicit
        break
    used = 1 + hdr
  weightsToTable(t, w, nExplicit)

template hufSym(t: HufDTable; r: var RBits; mb: int; o: untyped) =
  let e = t.entries[int((r.buf shl (r.cons and 63)) shr (64 - mb))]
  o = byte(e and 0xFF'u16)
  skip(r, int(e shr 8))

proc hufTail(t: HufDTable; r: var RBits; dst: ptr UncheckedArray[byte];
             from0, count: int): ZErr =
  ## Decode symbols `from0 ..< count` of one stream, then require that every
  ## bit of the stream was consumed exactly.
  let mb = t.maxBits
  for i in from0 ..< count:
    refill(r)
    hufSym(t, r, mb, dst[i])
    if overRead(r):
      return zeCorrupt
  if not atEnd(r):
    return zeCorrupt
  zeOk

proc hufDecodeStream*(t: HufDTable; src: ptr UncheckedArray[byte]; n: int;
                      dst: ptr UncheckedArray[byte]; count: int): ZErr =
  ## Decode exactly `count` symbols from one reverse-coded stream.
  var r: RBits
  if count == 0:
    return if n == 0: zeOk else: zeCorrupt
  if not initRBits(r, src, n):
    return zeCorrupt
  let mb = t.maxBits
  var i = 0
  while i + 4 <= count:
    refill(r)
    hufSym(t, r, mb, dst[i])
    hufSym(t, r, mb, dst[i + 1])
    hufSym(t, r, mb, dst[i + 2])
    hufSym(t, r, mb, dst[i + 3])
    if overRead(r):
      return zeCorrupt
    i += 4
  hufTail(t, r, dst, i, count)

proc hufDecode4X*(t: HufDTable; src: ptr UncheckedArray[byte]; n: int;
                  dst: ptr UncheckedArray[byte]; regen: int): ZErr =
  ## Four-stream layout: 6-byte jump table of three LE16 sizes. The streams
  ## are decoded interleaved so their dependency chains overlap.
  if n < 10 or regen < 6:
    return zeCorrupt
  let l1 = int(load16(src, 0))
  let l2 = int(load16(src, 2))
  let l3 = int(load16(src, 4))
  let l4 = n - 6 - l1 - l2 - l3
  if l4 < 1 or l1 < 1 or l2 < 1 or l3 < 1:
    return zeCorrupt
  let seg = (regen + 3) shr 2
  let last = regen - 3 * seg
  if last < 0:
    return zeCorrupt
  var r1, r2, r3, r4: RBits
  if not initRBits(r1, cast[ptr UncheckedArray[byte]](addr src[6]), l1) or
     not initRBits(r2, cast[ptr UncheckedArray[byte]](addr src[6 + l1]), l2) or
     not initRBits(r3, cast[ptr UncheckedArray[byte]](addr src[6 + l1 + l2]), l3) or
     not initRBits(r4, cast[ptr UncheckedArray[byte]](addr src[6 + l1 + l2 + l3]), l4):
    return zeCorrupt
  let d1 = dst
  let d2 = cast[ptr UncheckedArray[byte]](addr dst[seg])
  let d3 = cast[ptr UncheckedArray[byte]](addr dst[2 * seg])
  let d4 = cast[ptr UncheckedArray[byte]](addr dst[3 * seg])
  let mb = t.maxBits
  var i = 0
  # Each group takes at most 4 * HufMaxBits = 44 bits (< 6 bytes) per stream,
  # so while every stream still has >= 8 bytes ahead of its window the plain
  # branch-free refill is valid and no over-read is possible.
  let room = min(min(r1.p, r2.p), min(r3.p, r4.p))
  if room >= 8 + 6:
    var groups = min((room - 8) div 6, last div 4)
    while groups > 0:
      refillFast(r1)
      refillFast(r2)
      refillFast(r3)
      refillFast(r4)
      hufSym(t, r1, mb, d1[i])
      hufSym(t, r2, mb, d2[i])
      hufSym(t, r3, mb, d3[i])
      hufSym(t, r4, mb, d4[i])
      hufSym(t, r1, mb, d1[i + 1])
      hufSym(t, r2, mb, d2[i + 1])
      hufSym(t, r3, mb, d3[i + 1])
      hufSym(t, r4, mb, d4[i + 1])
      hufSym(t, r1, mb, d1[i + 2])
      hufSym(t, r2, mb, d2[i + 2])
      hufSym(t, r3, mb, d3[i + 2])
      hufSym(t, r4, mb, d4[i + 2])
      hufSym(t, r1, mb, d1[i + 3])
      hufSym(t, r2, mb, d2[i + 3])
      hufSym(t, r3, mb, d3[i + 3])
      hufSym(t, r4, mb, d4[i + 3])
      i += 4
      dec groups
  while i + 4 <= last:
    refill(r1)
    refill(r2)
    refill(r3)
    refill(r4)
    hufSym(t, r1, mb, d1[i])
    hufSym(t, r2, mb, d2[i])
    hufSym(t, r3, mb, d3[i])
    hufSym(t, r4, mb, d4[i])
    hufSym(t, r1, mb, d1[i + 1])
    hufSym(t, r2, mb, d2[i + 1])
    hufSym(t, r3, mb, d3[i + 1])
    hufSym(t, r4, mb, d4[i + 1])
    hufSym(t, r1, mb, d1[i + 2])
    hufSym(t, r2, mb, d2[i + 2])
    hufSym(t, r3, mb, d3[i + 2])
    hufSym(t, r4, mb, d4[i + 2])
    hufSym(t, r1, mb, d1[i + 3])
    hufSym(t, r2, mb, d2[i + 3])
    hufSym(t, r3, mb, d3[i + 3])
    hufSym(t, r4, mb, d4[i + 3])
    if overRead(r1) or overRead(r2) or overRead(r3) or overRead(r4):
      return zeCorrupt
    i += 4
  var err = hufTail(t, r1, d1, i, seg)
  if err != zeOk: return err
  err = hufTail(t, r2, d2, i, seg)
  if err != zeOk: return err
  err = hufTail(t, r3, d3, i, seg)
  if err != zeOk: return err
  hufTail(t, r4, d4, i, last)

