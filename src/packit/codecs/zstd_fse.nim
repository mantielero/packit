## Zstandard FSE (tANS): normalized-count header parsing and decode tables.
## Encoder-side tables live in `zstd_fse_enc.nim`.

import ./zstd_common

{.push checks: off.}

const
  FseTableMax* = 1 shl FseMaxLog
  NormMax* = 64

type
  FseEntry* = object
    newState*: uint16
    symbol*: uint8
    nbBits*: uint8

  FseDTable* = object
    log*: int
    entries*: array[FseTableMax, FseEntry]

  NormCounts* = array[NormMax, int16]

proc peekAt(src: ptr UncheckedArray[byte]; n, bitPos: int): uint32 {.inline.} =
  ## Up to 32 bits starting at `bitPos`, zero-filled past the end.
  let idx = bitPos shr 3
  var v = 0'u64
  for i in 0 ..< 5:
    if idx + i < n:
      v = v or (uint64(src[idx + i]) shl (8 * i))
  uint32((v shr (bitPos and 7)) and 0xFFFFFFFF'u64)

proc readNCount*(src: ptr UncheckedArray[byte]; n: int; maxSym, maxLog: int;
                 norm: var NormCounts; symCount, log, used: var int): ZErr =
  ## Parse an FSE table description (forward, LSB-first bit stream).
  if n < 1:
    return zeTruncated
  let al = int(peekAt(src, n, 0) and 0xF'u32) + 5
  if al > maxLog:
    return zeCorrupt
  var bitPos = 4
  var remaining = (1 shl al) + 1
  var threshold = 1 shl al
  var nbBits = al + 1
  var sym = 0
  var prev0 = false
  let totalBits = 8 * n
  while remaining > 1 and sym <= maxSym:
    if prev0:
      var n0 = sym
      while (peekAt(src, n, bitPos) and 0xFFFF'u32) == 0xFFFF'u32:
        n0 += 24
        bitPos += 16
        if bitPos > totalBits:
          return zeTruncated
      while (peekAt(src, n, bitPos) and 3'u32) == 3'u32:
        n0 += 3
        bitPos += 2
      n0 += int(peekAt(src, n, bitPos) and 3'u32)
      bitPos += 2
      if n0 > maxSym:
        return zeCorrupt
      while sym < n0:
        norm[sym] = 0
        inc sym
    let maxv = (2 * threshold - 1) - remaining
    let v = int(peekAt(src, n, bitPos))
    var count: int
    var bits: int
    if (v and (threshold - 1)) < maxv:
      count = v and (threshold - 1)
      bits = nbBits - 1
    else:
      count = v and (2 * threshold - 1)
      if count >= threshold:
        count -= maxv
      bits = nbBits
    dec count
    remaining -= (if count < 0: -count else: count)
    norm[sym] = int16(count)
    inc sym
    prev0 = count == 0
    while remaining < threshold:
      dec nbBits
      threshold = threshold shr 1
    bitPos += bits
    if bitPos > totalBits + 7:
      return zeTruncated
  if remaining != 1:
    return zeCorrupt
  if bitPos > totalBits:
    return zeTruncated
  symCount = sym
  log = al
  used = (bitPos + 7) shr 3
  zeOk

proc buildFseDTable*(t: var FseDTable; norm: openArray[int16];
                     symCount, log: int): ZErr =
  if log < 0 or log > FseMaxLog or symCount > NormMax:
    return zeCorrupt
  let size = 1 shl log
  let mask = size - 1
  var next: array[NormMax, uint16]
  var high = size - 1
  var total = 0
  for s in 0 ..< symCount:
    let c = int(norm[s])
    if c == -1:
      t.entries[high].symbol = uint8(s)
      dec high
      next[s] = 1
      inc total
    elif c >= 0:
      next[s] = uint16(c)
      total += c
    else:
      return zeCorrupt
  if total != size:
    return zeCorrupt
  let step = (size shr 1) + (size shr 3) + 3
  var pos = 0
  for s in 0 ..< symCount:
    for _ in 0 ..< int(norm[s]):
      t.entries[pos].symbol = uint8(s)
      pos = (pos + step) and mask
      while pos > high:
        pos = (pos + step) and mask
  if pos != 0:
    return zeCorrupt
  for i in 0 ..< size:
    let s = int(t.entries[i].symbol)
    let ns = int(next[s])
    inc next[s]
    let nb = log - highBit32Ct(uint32(ns))
    t.entries[i].nbBits = uint8(nb)
    t.entries[i].newState = uint16((ns shl nb) - size)
  t.log = log
  zeOk

proc buildFseRle*(t: var FseDTable; sym: uint8) =
  ## Degenerate single-symbol table (sequence mode RLE): no bits consumed.
  t.log = 0
  t.entries[0].symbol = sym
  t.entries[0].nbBits = 0
  t.entries[0].newState = 0

proc buildFsePredefined*(t: var FseDTable; norm: openArray[int16]; log: int) =
  ## Build from one of the spec's default distributions (always valid).
  discard buildFseDTable(t, norm, norm.len, log)
