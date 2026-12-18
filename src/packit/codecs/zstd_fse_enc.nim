## Zstandard encoder side of FSE (tANS): forward bit writer, count
## normalization, table description writer, encoding tables and state
## transitions. Non-raising.

import std/math
import ./zstd_common
import ./zstd_fse

{.push checks: off, raises: [].}

# ---------------------------------------------------------------------------
# Forward bit writer. Bits are appended LSB-first; the decoder consumes the
# stream backwards, so the last bits written are the first ones read.

type
  WBits* = object
    buf*: uint64
    nb*: int
    dst*: ptr UncheckedArray[byte]
    pos*: int
    cap*: int   ## logical capacity; the storage needs >= 8 spare bytes

proc initWBits*(w: var WBits; dst: ptr UncheckedArray[byte]; cap: int) {.inline.} =
  w.buf = 0
  w.nb = 0
  w.dst = dst
  w.pos = 0
  w.cap = cap

proc addBits*(w: var WBits; v: uint64; n: int) {.inline.} =
  ## Callers keep `w.nb + n <= 64` by flushing between groups.
  w.buf = w.buf or ((v and ((1'u64 shl n) - 1'u64)) shl w.nb)
  w.nb += n

proc flush*(w: var WBits) {.inline.} =
  copyMem(addr w.dst[w.pos], addr w.buf, 8)
  let k = w.nb shr 3
  w.pos += k
  w.buf = w.buf shr (k * 8)
  w.nb = w.nb and 7

proc close*(w: var WBits): int =
  ## Add the end sentinel and pad; the byte count, or -1 on overflow.
  addBits(w, 1, 1)
  flush(w)
  if w.nb > 0:
    inc w.pos
  if w.pos > w.cap:
    return -1
  w.pos

# ---------------------------------------------------------------------------
# Table log selection and count normalization

proc fseOptimalTableLog*(maxLog, srcSize, maxSym, minus: int): int =
  if srcSize < 2:
    return 5
  let minBits = min(highBit32(uint32(srcSize)) + 1,
                    highBit32(uint32(max(maxSym, 1))) + 2)
  var tl = maxLog
  let maxBitsSrc = highBit32(uint32(srcSize - 1)) - minus
  if maxBitsSrc < tl:
    tl = maxBitsSrc
  if minBits > tl:
    tl = minBits
  if tl > maxLog:
    tl = maxLog
  if tl < 5:
    tl = 5
  tl

const RtbTable = [0'u64, 473195, 504333, 520860, 550000, 700000, 750000, 830000]

proc normalizeSlow(norm: var NormCounts; log: int; count: openArray[uint32];
                   total0: uint64; maxSym: int; lowProb: int16): bool =
  const NotYet = -2'i16
  var total = total0
  let lowThreshold = int(total shr log)
  var lowOne = int((total * 3'u64) shr (log + 1))
  var distributed = 0
  for s in 0 .. maxSym:
    let c = int(count[s])
    if c == 0:
      norm[s] = 0
    elif c <= lowThreshold:
      norm[s] = lowProb
      inc distributed
      total -= uint64(c)
    elif c <= lowOne:
      norm[s] = 1
      inc distributed
      total -= uint64(c)
    else:
      norm[s] = NotYet
  var toDist = (1 shl log) - distributed
  if toDist == 0:
    return true
  if int(total) div toDist > lowOne:
    lowOne = int((total * 3'u64) div (uint64(toDist) * 2'u64))
    for s in 0 .. maxSym:
      if norm[s] == NotYet and int(count[s]) <= lowOne:
        norm[s] = 1
        inc distributed
        total -= uint64(count[s])
    toDist = (1 shl log) - distributed
  if distributed == maxSym + 1:
    var maxV, maxC = 0
    for s in 0 .. maxSym:
      if int(count[s]) > maxC:
        maxV = s
        maxC = int(count[s])
    norm[maxV] += int16(toDist)
    return true
  if total == 0:
    var any = false
    for s in 0 .. maxSym:
      if norm[s] > 0:
        any = true
    if not any:
      return false
    var s = 0
    while toDist > 0:
      if norm[s] > 0:
        dec toDist
        inc norm[s]
      s = (s + 1) mod (maxSym + 1)
    return true
  let vStepLog = 62 - log
  let mid = (1'u64 shl (vStepLog - 1)) - 1'u64
  let rStep = (((1'u64 shl vStepLog) * uint64(toDist)) + mid) div total
  var tmpTotal = mid
  for s in 0 .. maxSym:
    if norm[s] == NotYet:
      let e = tmpTotal + uint64(count[s]) * rStep
      let weight = int(e shr vStepLog) - int(tmpTotal shr vStepLog)
      if weight < 1:
        return false
      norm[s] = int16(weight)
      tmpTotal = e
  true

proc fseNormalize*(norm: var NormCounts; log0: int; count: openArray[uint32];
                   total: int; maxSym: int; useLowProb: bool): int =
  ## Scale `count[0 .. maxSym]` (summing to `total`) to `2^log` points.
  ## Returns the table log, 0 when a single symbol holds everything (use an
  ## RLE table) and -1 on failure.
  let log = if log0 == 0: 5 else: log0
  let lowProb = if useLowProb: -1'i16 else: 1'i16
  let scale = uint64(62 - log)
  let step = (1'u64 shl 62) div uint64(total)
  let vStep = 1'u64 shl (scale - 20)
  var stillToDist = 1 shl log
  var largest = 0
  var largestP = 0'i16
  let lowThreshold = total shr log
  for s in 0 .. maxSym:
    let c = count[s]
    if int(c) == total:
      return 0
    if c == 0:
      norm[s] = 0
    elif int(c) <= lowThreshold:
      norm[s] = lowProb
      dec stillToDist
    else:
      let prod = uint64(c) * step
      var proba = int16(prod shr scale)
      if proba < 8:
        let restToBeat = vStep * RtbTable[proba]
        if prod - (uint64(proba) shl scale) > restToBeat:
          inc proba
      if proba > largestP:
        largestP = proba
        largest = s
      norm[s] = proba
      stillToDist -= int(proba)
  if -stillToDist >= int(norm[largest] shr 1):
    if not normalizeSlow(norm, log, count, uint64(total), maxSym, lowProb):
      return -1
  else:
    norm[largest] += int16(stillToDist)
  log

# ---------------------------------------------------------------------------
# Table description (the inverse of `readNCount`)

proc writeNCount*(dst: ptr UncheckedArray[byte]; norm: openArray[int16];
                  symCount, log: int): int =
  ## Bytes written, or 0 for an inconsistent distribution. `dst` needs room
  ## for 4 + 2 * symCount bytes.
  var o = 0
  let tableSize = 1 shl log
  var bitStream = uint32(log - 5)
  var bitCount = 4
  var remaining = tableSize + 1
  var threshold = tableSize
  var nbBits = log + 1
  var symbol = 0
  var previousIs0 = false
  while symbol < symCount and remaining > 1:
    if previousIs0:
      var start = symbol
      while symbol < symCount and norm[symbol] == 0:
        inc symbol
      if symbol == symCount:
        break
      while symbol >= start + 24:
        start += 24
        bitStream += 0xFFFF'u32 shl bitCount
        dst[o] = byte(bitStream and 0xFF'u32)
        dst[o + 1] = byte((bitStream shr 8) and 0xFF'u32)
        o += 2
        bitStream = bitStream shr 16
      while symbol >= start + 3:
        start += 3
        bitStream += 3'u32 shl bitCount
        bitCount += 2
      bitStream += uint32(symbol - start) shl bitCount
      bitCount += 2
      if bitCount > 16:
        dst[o] = byte(bitStream and 0xFF'u32)
        dst[o + 1] = byte((bitStream shr 8) and 0xFF'u32)
        o += 2
        bitStream = bitStream shr 16
        bitCount -= 16
    var count = int(norm[symbol])
    inc symbol
    let maxv = (2 * threshold - 1) - remaining
    remaining -= (if count < 0: -count else: count)
    inc count
    if count >= threshold:
      count += maxv
    bitStream += uint32(count) shl bitCount
    bitCount += nbBits
    if count < maxv:
      dec bitCount
    previousIs0 = count == 1
    if remaining < 1:
      return 0
    while remaining < threshold:
      dec nbBits
      threshold = threshold shr 1
    if bitCount > 16:
      dst[o] = byte(bitStream and 0xFF'u32)
      dst[o + 1] = byte((bitStream shr 8) and 0xFF'u32)
      o += 2
      bitStream = bitStream shr 16
      bitCount -= 16
  if remaining != 1:
    return 0
  dst[o] = byte(bitStream and 0xFF'u32)
  dst[o + 1] = byte((bitStream shr 8) and 0xFF'u32)
  o += (bitCount + 7) shr 3
  o

# ---------------------------------------------------------------------------
# Encoding tables

type
  FseSymTT* = object
    deltaNbBits*: uint32
    deltaFindState*: int32

  FseCTable* = object
    log*: int
    stateTable*: array[FseTableMax, uint16]
    sym*: array[NormMax, FseSymTT]

proc buildFseCTable*(ct: var FseCTable; norm: openArray[int16];
                     symCount, log: int) =
  let size = 1 shl log
  let mask = size - 1
  var cumul: array[NormMax + 2, int32]
  var tableSymbol: array[FseTableMax, uint8]
  var high = size - 1
  ct.log = log
  for u in 1 .. symCount:
    if norm[u - 1] == -1:
      cumul[u] = cumul[u - 1] + 1
      tableSymbol[high] = uint8(u - 1)
      dec high
    else:
      cumul[u] = cumul[u - 1] + int32(norm[u - 1])
  cumul[symCount] = int32(size + 1)
  let step = (size shr 1) + (size shr 3) + 3
  var position = 0
  for s in 0 ..< symCount:
    for _ in 0 ..< int(norm[s]):
      tableSymbol[position] = uint8(s)
      position = (position + step) and mask
      while position > high:
        position = (position + step) and mask
  for u in 0 ..< size:
    let s = int(tableSymbol[u])
    ct.stateTable[cumul[s]] = uint16(size + u)
    inc cumul[s]
  var total = 0'i32
  for s in 0 ..< symCount:
    let n = int(norm[s])
    case n
    of 0:
      ct.sym[s].deltaNbBits = (uint32(log + 1) shl 16) - (1'u32 shl log)
      ct.sym[s].deltaFindState = 0
    of -1, 1:
      ct.sym[s].deltaNbBits = (uint32(log) shl 16) - (1'u32 shl log)
      ct.sym[s].deltaFindState = total - 1
      inc total
    else:
      let maxBitsOut = log - highBit32(uint32(n - 1))
      let minStatePlus = uint32(n) shl maxBitsOut
      ct.sym[s].deltaNbBits = (uint32(maxBitsOut) shl 16) - minStatePlus
      ct.sym[s].deltaFindState = total - int32(n)
      total += int32(n)

proc buildFseCTableRle*(ct: var FseCTable; sym: int) =
  ct.log = 0
  ct.stateTable[0] = 0
  ct.stateTable[1] = 0
  ct.sym[sym].deltaNbBits = 0
  ct.sym[sym].deltaFindState = 0

proc fseInitState*(ct: FseCTable; st: var uint32; sym: int) {.inline.} =
  ## Start a state from the first symbol to encode (writes no bits).
  let tt = ct.sym[sym]
  let nbOut = (tt.deltaNbBits + (1'u32 shl 15)) shr 16
  let value = (nbOut shl 16) - tt.deltaNbBits
  st = uint32(ct.stateTable[int(int32(value shr nbOut) + tt.deltaFindState)])

proc fseEncode*(ct: FseCTable; w: var WBits; st: var uint32; sym: int) {.inline.} =
  let tt = ct.sym[sym]
  let nbOut = (st + tt.deltaNbBits) shr 16
  addBits(w, uint64(st), int(nbOut))
  st = uint32(ct.stateTable[int(int32(st shr nbOut) + tt.deltaFindState)])

proc fseFlushState*(ct: FseCTable; w: var WBits; st: uint32) {.inline.} =
  addBits(w, uint64(st), ct.log)

# ---------------------------------------------------------------------------
# Cost estimates (bits) used to choose between table modes

proc fseCostBits*(norm: openArray[int16]; log: int; count: openArray[uint32];
                  maxSym: int): float =
  ## Payload cost of coding `count[0 .. maxSym]` with `norm`/`log`; a huge
  ## value when a used symbol has no probability.
  var bits = 0.0
  for s in 0 .. maxSym:
    let c = count[s]
    if c == 0:
      continue
    if s >= norm.len or norm[s] == 0:
      return 1.0e18
    let p = if norm[s] < 0: 1 else: int(norm[s])
    bits += float(c) * (float(log) - log2(float(p)))
  bits
