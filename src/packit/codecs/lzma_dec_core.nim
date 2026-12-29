## Fast LZMA chunk decoder core shared by the memory and ring writers.
##
## The hot loop keeps the range-coder state, LZMA state and repeat distances
## in locals, uses precomputed pointers into the validated probability arrays
## and validates every match distance before copying. Probability indices are
## bounded structurally by the validated lc/lp/pb properties (lc + lp <= 4),
## the 12-state transition table, the masked position state and the fixed
## tree sizes, which is what allows unchecked pointer indexing in the hot
## path. All untrusted length/distance/range-coder checks remain explicit.
##
## Safety proof for the unchecked section below (``{.push checks: off.}``):
## - Input: ``input.len >= 5`` and ``input[0] == 0`` are checked before
##   constructing ``fPtr``. Every byte read through ``normalizeF`` first
##   checks ``fPos < fLen``; the final normalization does the same. Direct
##   bits only halve ``fRange`` (initialized to ``0xFFFFFFFF`` and kept above
##   ``LzmaTopValue`` by normalization), so ``fRange`` never becomes zero.
## - Range coder arithmetic: probabilities stay in ``1 .. 2047`` under the
##   move-bit update, so ``(fRange shr 11) * p < fRange`` and ``fCode -=
##   bound`` only runs when ``fCode >= bound``; no unsigned wrap occurs.
## - Probability tables: lc/lp/pb were validated when properties were set
##   (lc <= 8, lp <= 4, pb <= 4, lc + lp <= 4). State is produced only by the
##   LZMA transition functions (0 .. 11), posState is masked by pb (0 .. 15),
##   litState is in ``0 .. 2^(lc+lp)-1`` and its symbol indices stay below
##   ``0x300``, len trees stay below ``LzmaLenProbsSize`` (514), posSlot
##   trees use indices below 256, ``posDecoders`` indices stay in 0 .. 113
##   (start can be -1 only at posSlot 4 where the first tree index is 0),
##   and align trees stay in 0 .. 15. Thus every table pointer index is
##   structurally in bounds.
## - Output/matches: chunk capacity was checked by the caller; each decoded
##   length is checked against ``uncompressedSize - produced`` before copying;
##   every match distance is checked against the writer's available history
##   and against ``high(uint32)`` before ``copyMatchValidated``. The writers
##   validate/guard their buffer and dictionary ranges as documented above.
## - Range-coder finish: the final normalization is guarded like the loop
##   normalization, and the final code/trailing-byte checks are explicit.

import ../errors
import ./lzma_common
import ./lzma_dict

type
  LzmaDecProbs* = object
    lc*, lp*, pb*: int
    isMatch*: seq[LzmaProb]
    isRep*: seq[LzmaProb]
    isRepG0*: seq[LzmaProb]
    isRepG1*: seq[LzmaProb]
    isRepG2*: seq[LzmaProb]
    isRep0Long*: seq[LzmaProb]
    posSlot*: seq[LzmaProb]
    posDecoders*: seq[LzmaProb]
    posAlign*: seq[LzmaProb]
    lenEnc*: seq[LzmaProb]
    repLenEnc*: seq[LzmaProb]
    litProbs*: seq[LzmaProb]

  LzmaDecoder* = object
    probs*: LzmaDecProbs
    state*: uint32
    rep0*, rep1*, rep2*, rep3*: uint32
    propsSet*: bool

proc fillProb(s: var seq[LzmaProb]; n: int) =
  s = newSeq[LzmaProb](n)
  for i in 0 ..< n:
    s[i] = LzmaProbInit

proc resetProbs(p: var LzmaDecProbs) =
  for s in [addr p.isMatch, addr p.isRep, addr p.isRepG0, addr p.isRepG1,
            addr p.isRepG2, addr p.isRep0Long, addr p.posSlot,
            addr p.posDecoders, addr p.posAlign, addr p.lenEnc,
            addr p.repLenEnc, addr p.litProbs]:
    for i in 0 ..< s[].len:
      s[][i] = LzmaProbInit

proc initProbs(p: var LzmaDecProbs; lc, lp, pb: int) =
  p.lc = lc
  p.lp = lp
  p.pb = pb
  fillProb(p.isMatch, LzmaNumStates * LzmaNumPosStatesMax)
  fillProb(p.isRep, LzmaNumStates)
  fillProb(p.isRepG0, LzmaNumStates)
  fillProb(p.isRepG1, LzmaNumStates)
  fillProb(p.isRepG2, LzmaNumStates)
  fillProb(p.isRep0Long, LzmaNumStates * LzmaNumPosStatesMax)
  fillProb(p.posSlot, LzmaNumPosSlots)
  fillProb(p.posDecoders, LzmaNumPosDecoders)
  fillProb(p.posAlign, 16)
  fillProb(p.lenEnc, LzmaLenProbsSize)
  fillProb(p.repLenEnc, LzmaLenProbsSize)
  fillProb(p.litProbs, 0x300 shl (lc + lp))

proc setLzmaProps*(dec: var LzmaDecoder; lc, lp, pb: int) =
  ## Set new lc/lp/pb properties and reset state (LZMA2 property reset).
  if lc < 0 or lc > 8 or lp < 0 or lp > 4 or pb < 0 or pb > 4 or
      lc + lp > LzmaLclpMax:
    raise packitFormat("Invalid LZMA lc/lp/pb properties")
  dec.probs.initProbs(lc, lp, pb)
  dec.state = 0'u32
  dec.rep0 = 0'u32
  dec.rep1 = 0'u32
  dec.rep2 = 0'u32
  dec.rep3 = 0'u32
  dec.propsSet = true

proc resetLzmaState*(dec: var LzmaDecoder) =
  ## Reset probability models and state while keeping lc/lp/pb properties.
  if not dec.propsSet:
    raise packitCodec("LZMA state reset requested before properties were set")
  dec.probs.resetProbs()
  dec.state = 0'u32
  dec.rep0 = 0'u32
  dec.rep1 = 0'u32
  dec.rep2 = 0'u32
  dec.rep3 = 0'u32

proc resetLzmaDecoder*(dec: var LzmaDecoder) =
  dec.propsSet = false
  dec.probs = LzmaDecProbs()
  dec.state = 0'u32
  dec.rep0 = 0'u32
  dec.rep1 = 0'u32
  dec.rep2 = 0'u32
  dec.rep3 = 0'u32

proc invalidDistance(distance: uint32; avail: uint64) {.noreturn.} =
  raise packitCodec("Invalid LZMA match distance " & $distance &
    " (available " & $avail & ")")

proc invalidRepDistance() {.noreturn.} =
  raise packitCodec("Invalid LZMA repeat distance")

proc copyForwardOverlap(dst: ptr UncheckedArray[byte];
                        dstPos, srcPos, length, distance: int)
                        {.inline, raises: [].} =
  ## Copy an overlap-safe match already validated inside ``dst``.
  ## ``distance >= 8`` uses 8-byte copies; shorter distances repeat the
  ## pattern by copying the first ``distance`` bytes and then doubling the
  ## already-produced match region, which is correct for periods that do not
  ## divide 8. Every access stays in the produced range of the buffer.
  if distance >= length:
    copyMem(addr dst[dstPos], addr dst[srcPos], length)
  else:
    copyMem(addr dst[dstPos], addr dst[srcPos], distance)
    var filled = distance
    while filled < length:
      let chunk = min(filled, length - filled)
      copyMem(addr dst[dstPos + filled], addr dst[dstPos], chunk)
      inc filled, chunk

# --- Memory writer: contiguous output buffer as dictionary -----------------

type
  LzmaMemChunkWriter* = object
    data*: ptr UncheckedArray[byte]
    chunkStart*: int
    chunkPos*: int
    histBefore*: uint64
    dictSize*: uint32

proc totalProduced*(w: LzmaMemChunkWriter): uint64 {.inline, raises: [].} =
  w.histBefore + uint64(w.chunkPos)

proc available*(w: LzmaMemChunkWriter): uint64 {.inline, raises: [].} =
  min(w.totalProduced(), uint64(w.dictSize))

proc emitByte*(w: var LzmaMemChunkWriter; b: byte) {.inline, raises: [].} =
  w.data[w.chunkStart + w.chunkPos] = b
  inc w.chunkPos

proc prevByte*(w: LzmaMemChunkWriter): byte {.inline, raises: [].} =
  if w.totalProduced() == 0'u64:
    0'u8
  else:
    w.data[w.chunkStart + w.chunkPos - 1]

proc byteAtDistance*(w: LzmaMemChunkWriter; distance: uint32): byte {.inline.} =
  let avail = w.available()
  if distance == 0'u32 or uint64(distance) > avail:
    invalidDistance(distance, avail)
  w.data[w.chunkStart + w.chunkPos - int(distance)]

proc copyMatch*(w: var LzmaMemChunkWriter; distance, length: uint32) {.inline.} =
  let avail = w.available()
  if distance == 0'u32 or uint64(distance) > avail:
    invalidDistance(distance, avail)
  let dpos = w.chunkStart + w.chunkPos
  copyForwardOverlap(w.data, dpos, dpos - int(distance), int(length),
                     int(distance))
  inc w.chunkPos, int(length)

proc byteAtDistanceValidated*(w: LzmaMemChunkWriter;
                              distance: uint32): byte {.inline, raises: [].} =
  w.data[w.chunkStart + w.chunkPos - int(distance)]

proc copyMatchValidated*(w: var LzmaMemChunkWriter; distance, length: uint32)
                         {.inline, raises: [].} =
  let dpos = w.chunkStart + w.chunkPos
  copyForwardOverlap(w.data, dpos, dpos - int(distance), int(length),
                     int(distance))
  inc w.chunkPos, int(length)

# --- Ring writer: chunk output + previous history in LzmaDictionary ------

type
  LzmaRingChunkWriter* = object
    outData*: ptr UncheckedArray[byte]
    chunkPos*: int
    ringData*: ptr UncheckedArray[byte]
    ringCap*: int
    ringPos*: int
    baseTotal*: uint64
    dictSize*: uint32

proc initRingChunkWriter*(dict: var LzmaDictionary; output: var seq[byte];
                          size: int): LzmaRingChunkWriter =
  result.chunkPos = 0
  result.ringCap = int(dict.maxCapacity)
  result.ringPos = int(dict.pos)
  result.baseTotal = dict.totalProduced
  result.dictSize = dict.maxCapacity
  if output.len > 0:
    result.outData = cast[ptr UncheckedArray[byte]](addr output[0])
  if dict.data.len > 0:
    result.ringData = cast[ptr UncheckedArray[byte]](addr dict.data[0])

proc totalProduced*(w: LzmaRingChunkWriter): uint64 {.inline, raises: [].} =
  w.baseTotal + uint64(w.chunkPos)

proc available*(w: LzmaRingChunkWriter): uint64 {.inline, raises: [].} =
  min(w.totalProduced(), uint64(w.dictSize))

proc ringByteAt(w: LzmaRingChunkWriter; back: int): byte
                 {.inline, raises: [].} =
  let idx =
    if w.ringPos >= back: w.ringPos - back
    else: w.ringCap - (back - w.ringPos)
  w.ringData[idx]

proc emitByte*(w: var LzmaRingChunkWriter; b: byte) {.inline, raises: [].} =
  w.outData[w.chunkPos] = b
  inc w.chunkPos

proc prevByte*(w: LzmaRingChunkWriter): byte {.inline, raises: [].} =
  if w.totalProduced() == 0'u64:
    0'u8
  elif w.chunkPos > 0:
    w.outData[w.chunkPos - 1]
  else:
    w.ringByteAt(1)

proc byteAtDistance*(w: LzmaRingChunkWriter; distance: uint32): byte {.inline.} =
  let avail = w.available()
  if distance == 0'u32 or uint64(distance) > avail:
    invalidDistance(distance, avail)
  let d = int(distance)
  if d <= w.chunkPos:
    w.outData[w.chunkPos - d]
  else:
    w.ringByteAt(d - w.chunkPos)

proc copyMatch*(w: var LzmaRingChunkWriter; distance, length: uint32) {.inline.} =
  let avail = w.available()
  if distance == 0'u32 or uint64(distance) > avail:
    invalidDistance(distance, avail)
  let dist = int(distance)
  let n = int(length)
  var p = w.chunkPos
  if dist > p:
    # Leading bytes come from the ring history; the ring is static while
    # decoding the chunk, and may wrap once at ringCap.
    let back = dist - p
    let ringPart = min(n, back)
    var srcIdx =
      if w.ringPos >= back: w.ringPos - back
      else: w.ringCap - (back - w.ringPos)
    var dstIdx = p
    var remRing = ringPart
    while remRing > 0:
      let take = min(remRing, w.ringCap - srcIdx)
      copyMem(addr w.outData[dstIdx], addr w.ringData[srcIdx], take)
      inc dstIdx, take
      dec remRing, take
      srcIdx = 0
    p += ringPart
    let rem = n - ringPart
    if rem > 0:
      copyForwardOverlap(w.outData, p, p - dist, rem, dist)
  else:
    copyForwardOverlap(w.outData, p, p - dist, n, dist)
  w.chunkPos += n

proc byteAtDistanceValidated*(w: LzmaRingChunkWriter;
                              distance: uint32): byte {.inline, raises: [].} =
  let d = int(distance)
  if d <= w.chunkPos:
    w.outData[w.chunkPos - d]
  else:
    w.ringByteAt(d - w.chunkPos)

proc copyMatchValidated*(w: var LzmaRingChunkWriter; distance, length: uint32)
                         {.inline, raises: [].} =
  let dist = int(distance)
  let n = int(length)
  var p = w.chunkPos
  if dist > p:
    let back = dist - p
    let ringPart = min(n, back)
    var srcIdx =
      if w.ringPos >= back: w.ringPos - back
      else: w.ringCap - (back - w.ringPos)
    var dstIdx = p
    var remRing = ringPart
    while remRing > 0:
      let take = min(remRing, w.ringCap - srcIdx)
      copyMem(addr w.outData[dstIdx], addr w.ringData[srcIdx], take)
      inc dstIdx, take
      dec remRing, take
      srcIdx = 0
    p += ringPart
    let rem = n - ringPart
    if rem > 0:
      copyForwardOverlap(w.outData, p, p - dist, rem, dist)
  else:
    copyForwardOverlap(w.outData, p, p - dist, n, dist)
  w.chunkPos += n

# --- Shared symbol decoder ------------------------------------------------

{.push checks: off.}
proc decodeChunkCore*[W](input: openArray[byte]; uncompressedSize: uint32;
                         dec: var LzmaDecoder; writer: var W) =
  ## Decode one known-size LZMA chunk into ``writer``. The caller validates
  ## the writer's capacity and persists model/dictionary state afterwards.
  mixin emitByte, copyMatchValidated, byteAtDistanceValidated, prevByte,
        totalProduced, available
  template failEmpty() =
    raise packitCodec("Invalid empty LZMA chunk")
  if uncompressedSize == 0'u32:
    if input.len != 5:
      failEmpty()
    if input[0] != 0'u8:
      raise packitFormat("LZMA range coder must start with a zero byte")
    if input[1] != 0'u8 or input[2] != 0'u8 or input[3] != 0'u8 or
        input[4] != 0'u8:
      raise packitCodec("Corrupt LZMA range coder stream (non-zero final code)")
    return
  if input.len < 5:
    raise packitCodec("Truncated LZMA range coder stream")
  if input[0] != 0'u8:
    raise packitFormat("LZMA range coder must start with a zero byte")

  let fPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let fLen = input.len
  var fPos = 5
  var fRange = 0xFFFF_FFFF'u32
  var fCode = (uint32(fPtr[1]) shl 24) or (uint32(fPtr[2]) shl 16) or
              (uint32(fPtr[3]) shl 8) or uint32(fPtr[4])

  let probs = addr dec.probs
  let pIsMatch = cast[ptr UncheckedArray[LzmaProb]](addr probs.isMatch[0])
  let pIsRep = cast[ptr UncheckedArray[LzmaProb]](addr probs.isRep[0])
  let pIsRepG0 = cast[ptr UncheckedArray[LzmaProb]](addr probs.isRepG0[0])
  let pIsRepG1 = cast[ptr UncheckedArray[LzmaProb]](addr probs.isRepG1[0])
  let pIsRepG2 = cast[ptr UncheckedArray[LzmaProb]](addr probs.isRepG2[0])
  let pIsRep0Long =
    cast[ptr UncheckedArray[LzmaProb]](addr probs.isRep0Long[0])
  let pPosSlot = cast[ptr UncheckedArray[LzmaProb]](addr probs.posSlot[0])
  let pPosDecoders =
    cast[ptr UncheckedArray[LzmaProb]](addr probs.posDecoders[0])
  let pPosAlign = cast[ptr UncheckedArray[LzmaProb]](addr probs.posAlign[0])
  let pLenEnc = cast[ptr UncheckedArray[LzmaProb]](addr probs.lenEnc[0])
  let pRepLenEnc =
    cast[ptr UncheckedArray[LzmaProb]](addr probs.repLenEnc[0])
  let pLitProbs = cast[ptr UncheckedArray[LzmaProb]](addr probs.litProbs[0])
  let lc = probs.lc
  let lp = probs.lp
  let pb = probs.pb

  var state = dec.state
  var rep0 = dec.rep0
  var rep1 = dec.rep1
  var rep2 = dec.rep2
  var rep3 = dec.rep3

  template normalizeF() =
    fRange = fRange shl 8
    if fPos >= fLen:
      raise packitCodec("Truncated LZMA range coder data")
    fCode = (fCode shl 8) or uint32(fPtr[fPos])
    inc fPos

  template decodeBitF(prob: untyped): uint32 =
    block:
      let p = uint32(prob)
      let bound = (fRange shr 11) * p
      let bit = uint32(fCode >= bound)
      let mask0 = bit - 1'u32
      let mask1 = not mask0
      fRange = (bound and mask0) or ((fRange - bound) and mask1)
      fCode -= bound and mask1
      let p0 = p + ((uint32(LzmaBitModelTotal) - p) shr LzmaMoveBits)
      let p1 = p - (p shr LzmaMoveBits)
      prob = LzmaProb((p0 and mask0) or (p1 and mask1))
      if fRange < LzmaTopValue:
        normalizeF()
      bit

  template decodeLenF(p: untyped; posState: int): uint32 =
    block:
      var res: uint32
      if decodeBitF(p[LzmaLenChoiceOffset]) == 0'u32:
        var m = 1
        let base = LzmaLenLowOffset + posState * 8
        for _ in 0 ..< 3:
          m = (m shl 1) or int(decodeBitF(p[base + m]))
        res = uint32(m - 8)
      elif decodeBitF(p[LzmaLenChoice2Offset]) == 0'u32:
        var m = 1
        let base = LzmaLenMidOffset + posState * 8
        for _ in 0 ..< 3:
          m = (m shl 1) or int(decodeBitF(p[base + m]))
        res = 8'u32 + uint32(m - 8)
      else:
        var m = 1
        let base = LzmaLenHighOffset
        for _ in 0 ..< 8:
          m = (m shl 1) or int(decodeBitF(p[base + m]))
        res = 16'u32 + uint32(m - 256)
      res

  template decodeDistanceF(lenSymbol: uint32): uint32 =
    block:
      let lenToPosState =
        if lenSymbol < 3'u32: int(lenSymbol) else: 3
      var m = 1
      let slotBase = lenToPosState * 64
      for _ in 0 ..< 6:
        m = (m shl 1) or int(decodeBitF(pPosSlot[slotBase + m]))
      let posSlot = uint32(m - 64)
      var dist: uint64
      if posSlot < 4'u32:
        dist = uint64(posSlot)
      else:
        let numDirectBits = int((posSlot shr 1) - 1'u32)
        dist = uint64(2'u32 or (posSlot and 1'u32)) shl numDirectBits
        if posSlot < uint32(LzmaEndPosModelIndex):
          let start = int(dist) - int(posSlot) - 1
          var rm = 1
          var sym = 0'u32
          for i in 0 ..< numDirectBits:
            let bit = decodeBitF(pPosDecoders[start + rm])
            rm = (rm shl 1) or int(bit)
            sym = sym or (bit shl i)
          dist += uint64(sym)
        else:
          let nDirect = numDirectBits - LzmaNumAlignBits
          var direct = 0'u32
          for _ in 0 ..< nDirect:
            fRange = fRange shr 1
            let bit = uint32(fCode >= fRange)
            fCode -= fRange and (0'u32 - bit)
            direct = (direct shl 1) or bit
            if fRange < LzmaTopValue:
              normalizeF()
          dist += uint64(direct) shl LzmaNumAlignBits
          var rm = 1
          var sym = 0'u32
          for i in 0 ..< LzmaNumAlignBits:
            let bit = decodeBitF(pPosAlign[rm])
            rm = (rm shl 1) or int(bit)
            sym = sym or (bit shl i)
          dist += uint64(sym)
      if dist > uint64(high(uint32)):
        raise packitCodec("LZMA distance overflow")
      uint32(dist)

  let posStateMask = uint32((1 shl pb) - 1)
  let lpMask = uint64((1 shl lp) - 1)
  var produced = 0'u32
  while produced < uncompressedSize:
    let totalProd = writer.totalProduced()
    let posState = int(uint32(totalProd) and posStateMask)
    let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
    if decodeBitF(pIsMatch[isMatchIdx]) == 0'u32:
      # Literal.
      let prev = writer.prevByte()
      var litState = uint32((totalProd and lpMask) shl lc)
      if lc > 0:
        litState += uint32(prev shr (8 - lc))
      let litBase = int(litState) * LzmaLitProbsPerContext
      var symbol = 1'u32
      if state >= 7'u32:
        if rep0 == high(uint32):
          invalidRepDistance()
        let matchDist = rep0 + 1'u32
        let matchAvail = writer.available()
        if uint64(matchDist) > matchAvail:
          invalidDistance(matchDist, matchAvail)
        let matchByte = writer.byteAtDistanceValidated(matchDist)
        var mb = uint32(matchByte)
        while symbol < 0x100'u32:
          let matchBit = (mb shr 7) and 1'u32
          mb = mb shl 1
          let bit = decodeBitF(pLitProbs[
            litBase + ((1 + int(matchBit)) shl 8) + int(symbol)])
          symbol = (symbol shl 1) or bit
          if matchBit != bit:
            while symbol < 0x100'u32:
              symbol = (symbol shl 1) or
                decodeBitF(pLitProbs[litBase + int(symbol)])
            break
      else:
        while symbol < 0x100'u32:
          symbol = (symbol shl 1) or
            decodeBitF(pLitProbs[litBase + int(symbol)])
      writer.emitByte(byte(symbol and 0xFF'u32))
      state = lzmaStateAfterLiteral(state)
      inc produced
    elif decodeBitF(pIsRep[int(state)]) == 0'u32:
      # New match.
      state = lzmaStateAfterMatch(state)
      let lenSymbol = decodeLenF(pLenEnc, posState)
      let length = lenSymbol + LzmaMatchMinLen
      if length > uncompressedSize - produced:
        raise packitCodec("LZMA match exceeds declared chunk size")
      let dist = decodeDistanceF(lenSymbol)
      rep3 = rep2
      rep2 = rep1
      rep1 = rep0
      rep0 = dist
      if dist == high(uint32):
        invalidRepDistance()
      let distance = dist + 1'u32
      let avail = writer.available()
      if uint64(distance) > avail:
        invalidDistance(distance, avail)
      writer.copyMatchValidated(distance, length)
      produced += length
    else:
      # Rep match.
      if decodeBitF(pIsRepG0[int(state)]) == 0'u32:
        if decodeBitF(pIsRep0Long[isMatchIdx]) == 0'u32:
          state = lzmaStateAfterShortRep(state)
          if rep0 == high(uint32):
            invalidRepDistance()
          let distance = rep0 + 1'u32
          let avail = writer.available()
          if uint64(distance) > avail:
            invalidDistance(distance, avail)
          writer.copyMatchValidated(distance, 1'u32)
          inc produced
          continue
      else:
        var dist: uint32
        if decodeBitF(pIsRepG1[int(state)]) == 0'u32:
          dist = rep1
        else:
          if decodeBitF(pIsRepG2[int(state)]) == 0'u32:
            dist = rep2
          else:
            dist = rep3
            rep3 = rep2
          rep2 = rep1
        rep1 = rep0
        rep0 = dist
      state = lzmaStateAfterRep(state)
      let lenSymbol = decodeLenF(pRepLenEnc, posState)
      let length = lenSymbol + LzmaMatchMinLen
      if length > uncompressedSize - produced:
        raise packitCodec("LZMA rep match exceeds declared chunk size")
      if rep0 == high(uint32):
        invalidRepDistance()
      let distance = rep0 + 1'u32
      let avail = writer.available()
      if uint64(distance) > avail:
        invalidDistance(distance, avail)
      writer.copyMatchValidated(distance, length)
      produced += length

  dec.state = state
  dec.rep0 = rep0
  dec.rep1 = rep1
  dec.rep2 = rep2
  dec.rep3 = rep3

  # Finish the range coder: one final normalization if needed, then require
  # a zero code and no trailing bytes.
  if fRange < LzmaTopValue:
    if fPos >= fLen:
      raise packitCodec("Truncated LZMA range coder stream")
    fRange = fRange shl 8
    fCode = (fCode shl 8) or uint32(fPtr[fPos])
    inc fPos
  if fCode != 0'u32:
    raise packitCodec("Corrupt LZMA range coder stream (non-zero final code)")
  if fPos != fLen:
    raise packitCodec("LZMA range coder has unconsumed trailing bytes")
{.pop.}
