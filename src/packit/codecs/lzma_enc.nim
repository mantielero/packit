## LZMA encoder core (known-size chunks, as used inside LZMA2).
##
## Shares the probability model layout and state transitions with the decoder
## (``LzmaDecoder`` is used purely as the model/state container). Each chunk
## gets a fresh range coder while the model and dictionary persist across
## chunks. If a chunk would exceed the LZMA2 compressed-size limit, the model
## is rolled back and the match finder history is updated with the raw bytes
## so the caller can emit uncompressed LZMA2 chunks instead.

import ../errors
import ./lzma_common
import ./lzma_range
import ./lzma_dec
import ./lzma_mf

const
  LzmaChunkMaxCompressed* = 65536
  LzmaDefaultLc* = 3
  LzmaDefaultLp* = 0
  LzmaDefaultPb* = 2
  LzmaDefaultPropsByte* = byte((LzmaDefaultPb * 5 + LzmaDefaultLp) * 9 +
                               LzmaDefaultLc)

type
  LzmaChunkTooBig = object of CatchableError

  LzmaEncoder* = object
    model*: LzmaDecoder
    mf*: LzmaMatchFinder
    totalPos*: int64
    level*: int
    dictSize*: uint32
    propsByte*: byte
    lastByte*: byte

  LzmaChunkResult* = object
    compressed*: bool
    data*: seq[byte]

proc cloneModel(src: LzmaDecoder): LzmaDecoder =
  result = src
  result.probs.isMatch = src.probs.isMatch
  result.probs.isRep = src.probs.isRep
  result.probs.isRepG0 = src.probs.isRepG0
  result.probs.isRepG1 = src.probs.isRepG1
  result.probs.isRepG2 = src.probs.isRepG2
  result.probs.isRep0Long = src.probs.isRep0Long
  result.probs.posSlot = src.probs.posSlot
  result.probs.posDecoders = src.probs.posDecoders
  result.probs.posAlign = src.probs.posAlign
  result.probs.lenEnc = src.probs.lenEnc
  result.probs.repLenEnc = src.probs.repLenEnc
  result.probs.litProbs = src.probs.litProbs

proc initLzmaEncoder*(dictSize: uint32; level: int;
                      maxMemoryUsage: uint64;
                      lc: int = LzmaDefaultLc;
                      lp: int = LzmaDefaultLp;
                      pb: int = LzmaDefaultPb): LzmaEncoder =
  if level < 0 or level > 9:
    raise packitFormat("LZMA compression level must be in 0..9")
  if dictSize == 0'u32:
    raise packitFormat("LZMA dictionary size cannot be zero")
  if lc < 0 or lc > 8 or lp < 0 or lp > 4 or pb < 0 or pb > 4 or
      lc + lp > LzmaLclpMax:
    raise packitFormat("Invalid LZMA lc/lp/pb properties")
  result.level = level
  result.dictSize = dictSize
  result.totalPos = 0'i64
  result.propsByte = encodeLzmaPropsByte(uint8(lc), uint8(lp), uint8(pb))
  result.model.setLzmaProps(lc, lp, pb)
  if level > 0:
    result.mf = initLzmaMatchFinder(dictSize, level, maxMemoryUsage)

proc encodeBitTree(rc: var RangeEncoder; probs: var seq[LzmaProb];
                   base, numBits: int; value: uint32) =
  var m = 1
  for i in countdown(numBits - 1, 0):
    let bit = (value shr i) and 1'u32
    rc.encodeBit(probs[base + m], bit)
    m = (m shl 1) or int(bit)

proc encodeReverseBitTree(rc: var RangeEncoder; probs: var seq[LzmaProb];
                          base, numBits: int; value: uint32) =
  var m = 1
  for i in 0 ..< numBits:
    let bit = (value shr i) and 1'u32
    rc.encodeBit(probs[base + m], bit)
    m = (m shl 1) or int(bit)

proc encodeLen(rc: var RangeEncoder; probs: var seq[LzmaProb];
               posState: int; lenSymbol: uint32) =
  if lenSymbol < 8'u32:
    rc.encodeBit(probs[LzmaLenChoiceOffset], 0'u32)
    encodeBitTree(rc, probs, LzmaLenLowOffset + posState * 8, 3, lenSymbol)
  elif lenSymbol < 16'u32:
    rc.encodeBit(probs[LzmaLenChoiceOffset], 1'u32)
    rc.encodeBit(probs[LzmaLenChoice2Offset], 0'u32)
    encodeBitTree(rc, probs, LzmaLenMidOffset + posState * 8, 3,
                  lenSymbol - 8'u32)
  else:
    rc.encodeBit(probs[LzmaLenChoiceOffset], 1'u32)
    rc.encodeBit(probs[LzmaLenChoice2Offset], 1'u32)
    encodeBitTree(rc, probs, LzmaLenHighOffset, 8, lenSymbol - 16'u32)

proc encodeDistance(rc: var RangeEncoder; model: var LzmaDecoder;
                    lenSymbol, dist0: uint32) =
  let lenToPosState = int(lzmaLenToPosState(lenSymbol))
  var posSlot: uint32
  if dist0 < 4'u32:
    posSlot = dist0
  else:
    var bit = 0
    var v = dist0
    while v > 1'u32:
      v = v shr 1
      inc bit
    posSlot = uint32(bit shl 1) or ((dist0 shr (bit - 1)) and 1'u32)
  encodeBitTree(rc, model.probs.posSlot, lenToPosState * 64, 6, posSlot)
  if posSlot < 4'u32:
    return
  let numDirectBits = int((posSlot shr 1) - 1'u32)
  let base = uint64(2'u32 or (posSlot and 1'u32)) shl numDirectBits
  let rem = uint64(dist0) - base
  if posSlot < uint32(LzmaEndPosModelIndex):
    let start = int(base) - int(posSlot) - 1
    encodeReverseBitTree(rc, model.probs.posDecoders, start, numDirectBits,
                         uint32(rem))
  else:
    let directBits = numDirectBits - LzmaNumAlignBits
    rc.encodeDirectBits(uint32(rem shr LzmaNumAlignBits), directBits)
    encodeReverseBitTree(rc, model.probs.posAlign, 0, LzmaNumAlignBits,
                         uint32(rem and 0xF'u64))

proc encodeLiteral(enc: var LzmaEncoder; rc: var RangeEncoder;
                   input: openArray[byte]; li: int; value: byte) =
  let model = addr enc.model
  let lc = model.probs.lc
  let lp = model.probs.lp
  let pos = enc.totalPos + int64(li)
  let prevByte =
    if pos == 0'i64: 0'u8
    elif enc.level <= 0:
      if li > 0: input[li - 1] else: enc.lastByte
    else: enc.mf.byteAtGlobal(input, pos - 1'i64)
  var litState = uint32((pos and int64((1 shl lp) - 1)) shl lc)
  if lc > 0:
    litState += uint32(prevByte shr (8 - lc))
  let base = int(litState) * LzmaLitProbsPerContext
  let stateBefore = model.state
  let posState = int(pos and int64((1 shl model.probs.pb) - 1))
  let isMatchIdx = int(stateBefore) * LzmaNumPosStatesMax + posState
  rc.encodeBit(model.probs.isMatch[isMatchIdx], 0'u32)
  if stateBefore >= 7'u32:
    let distance = uint64(model.rep0) + 1'u64
    if distance > uint64(pos):
      raise packitCodec("LZMA encoder rep distance exceeds produced data")
    let matchByte = enc.mf.byteAtGlobal(input, pos - int64(distance))
    var mb = uint32(matchByte)
    var symbol = 1'u32
    var matched = true
    for i in countdown(7, 0):
      let bit = (uint32(value) shr i) and 1'u32
      if matched:
        let matchBit = (mb shr 7) and 1'u32
        mb = mb shl 1
        rc.encodeBit(model.probs.litProbs[
          base + ((1 + int(matchBit)) shl 8) + int(symbol)], bit)
        if bit != matchBit:
          matched = false
      else:
        rc.encodeBit(model.probs.litProbs[base + int(symbol)], bit)
      symbol = (symbol shl 1) or bit
  else:
    var symbol = 1'u32
    for i in countdown(7, 0):
      let bit = (uint32(value) shr i) and 1'u32
      rc.encodeBit(model.probs.litProbs[base + int(symbol)], bit)
      symbol = (symbol shl 1) or bit
  model.state = lzmaStateAfterLiteral(stateBefore)
  if enc.level <= 0:
    enc.lastByte = value

proc repDistanceValid(enc: LzmaEncoder; li: int; distance: uint64): bool =
  let pos = uint64(enc.totalPos + int64(li))
  distance > 0'u64 and distance <= uint64(enc.dictSize) and distance <= pos

proc historyMatchLen(enc: LzmaEncoder; input: openArray[byte]; li: int;
                     distance: uint64): int =
  let pos = enc.totalPos + int64(li)
  let maxLen = min(273, input.len - li)
  let candBase = pos - int64(distance)
  result = 0
  while result < maxLen and
      enc.mf.byteAtGlobal(input, candBase + int64(result)) ==
        input[li + result]:
    inc result

proc encodeRepMatch(enc: var LzmaEncoder; rc: var RangeEncoder;
                    posState: int; repIndex: int; length: int) =
  let state = enc.model.state
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  rc.encodeBit(enc.model.probs.isMatch[isMatchIdx], 1'u32)
  rc.encodeBit(enc.model.probs.isRep[int(state)], 1'u32)
  rc.encodeBit(enc.model.probs.isRepG0[int(state)],
               if repIndex == 0: 0'u32 else: 1'u32)
  if repIndex == 0:
    # Long rep0 match (isRep0Long=1); short rep length 1 is not emitted.
    rc.encodeBit(enc.model.probs.isRep0Long[isMatchIdx], 1'u32)
  else:
    rc.encodeBit(enc.model.probs.isRepG1[int(state)],
                 if repIndex == 1: 0'u32 else: 1'u32)
    if repIndex >= 2:
      rc.encodeBit(enc.model.probs.isRepG2[int(state)],
                   if repIndex == 2: 0'u32 else: 1'u32)
    if repIndex == 1:
      let dist = enc.model.rep1
      enc.model.rep1 = enc.model.rep0
      enc.model.rep0 = dist
    elif repIndex == 2:
      let dist = enc.model.rep2
      enc.model.rep2 = enc.model.rep1
      enc.model.rep1 = enc.model.rep0
      enc.model.rep0 = dist
    else:
      let dist = enc.model.rep3
      enc.model.rep3 = enc.model.rep2
      enc.model.rep2 = enc.model.rep1
      enc.model.rep1 = enc.model.rep0
      enc.model.rep0 = dist
  enc.model.state = lzmaStateAfterRep(state)
  let lenSymbol = uint32(length - LzmaMatchMinLen)
  encodeLen(rc, enc.model.probs.repLenEnc, posState, lenSymbol)

proc encodeNewMatch(enc: var LzmaEncoder; rc: var RangeEncoder;
                    posState: int; length: int; distance: uint32) =
  let state = enc.model.state
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  rc.encodeBit(enc.model.probs.isMatch[isMatchIdx], 1'u32)
  rc.encodeBit(enc.model.probs.isRep[int(state)], 0'u32)
  enc.model.state = lzmaStateAfterMatch(state)
  let lenSymbol = uint32(length - LzmaMatchMinLen)
  encodeLen(rc, enc.model.probs.lenEnc, posState, lenSymbol)
  let dist0 = distance - 1'u32
  encodeDistance(rc, enc.model, lenSymbol, dist0)
  enc.model.rep3 = enc.model.rep2
  enc.model.rep2 = enc.model.rep1
  enc.model.rep1 = enc.model.rep0
  enc.model.rep0 = dist0

proc tryEncodeChunk*(enc: var LzmaEncoder; input: openArray[byte]):
                    LzmaChunkResult =
  ## Encode ``input`` as one LZMA range-coded stream, preserving model state.
  ## On failure the model is rolled back and ``compressed`` is false.
  if input.len == 0:
    return LzmaChunkResult(compressed: true, data: @[])
  if enc.level <= 0:
    return LzmaChunkResult(compressed: false, data: @[])
  let savedModel = cloneModel(enc.model)
  enc.mf.beginChunk(enc.totalPos)
  var rc = initRangeEncoder()
  var li = 0
  var failed = false
  try:
    while li < input.len:
      if rc.output.len > LzmaChunkMaxCompressed:
        raise newException(LzmaChunkTooBig, "LZMA chunk exceeds limit")
      let pos = enc.totalPos + int64(li)
      let posState = int(pos and int64((1 shl enc.model.probs.pb) - 1))
      let maxLen = min(273, input.len - li)
      var repLen = 0
      var repIndex = -1
      for r in 0 .. 3:
        let rep = case r
          of 0: enc.model.rep0
          of 1: enc.model.rep1
          of 2: enc.model.rep2
          else: enc.model.rep3
        let distance = uint64(rep) + 1'u64
        if enc.repDistanceValid(li, distance):
          let l = enc.historyMatchLen(input, li, distance)
          if l > repLen:
            repLen = l
            repIndex = r
            if repLen == maxLen:
              break
      let best = enc.mf.findAndInsert(input, li)
      if repLen >= 2 and repLen >= best.length:
        enc.encodeRepMatch(rc, posState, repIndex, repLen)
        li += repLen
      elif best.length >= 2:
        enc.encodeNewMatch(rc, posState, best.length, best.distance)
        li += best.length
      else:
        enc.encodeLiteral(rc, input, li, input[li])
        inc li
  except LzmaChunkTooBig:
    failed = true

  if not failed:
    let raw = finishRangeEncoder(rc)
    if raw.len <= LzmaChunkMaxCompressed:
      enc.mf.finishChunk(input)
      enc.totalPos += int64(input.len)
      return LzmaChunkResult(compressed: true, data: raw)
    failed = true

  enc.model = savedModel
  enc.mf.finishChunk(input)
  enc.totalPos += int64(input.len)
  result.compressed = false
  result.data = @[]

proc encodeStreamChunk*(enc: var LzmaEncoder; rc: var RangeEncoder;
                        input: openArray[byte]) =
  ## Encode ``input`` into an existing continuous LZMA stream/range coder.
  ## Unlike ``tryEncodeChunk`` (LZMA2 chunks), the model, range coder and
  ## dictionary state all persist and there is no 64 KiB compressed limit.
  if input.len == 0:
    return
  if enc.level <= 0:
    var li = 0
    while li < input.len:
      enc.encodeLiteral(rc, input, li, input[li])
      inc li
    enc.totalPos += int64(input.len)
    return

  enc.mf.beginChunk(enc.totalPos)
  var li = 0
  while li < input.len:
    let pos = enc.totalPos + int64(li)
    let posState = int(pos and int64((1 shl enc.model.probs.pb) - 1))
    let maxLen = min(273, input.len - li)
    var repLen = 0
    var repIndex = -1
    for r in 0 .. 3:
      let rep = case r
        of 0: enc.model.rep0
        of 1: enc.model.rep1
        of 2: enc.model.rep2
        else: enc.model.rep3
      let distance = uint64(rep) + 1'u64
      if enc.repDistanceValid(li, distance):
        let l = enc.historyMatchLen(input, li, distance)
        if l > repLen:
          repLen = l
          repIndex = r
          if repLen == maxLen:
            break
    let best = enc.mf.findAndInsert(input, li)
    if repLen >= 2 and repLen >= best.length:
      enc.encodeRepMatch(rc, posState, repIndex, repLen)
      li += repLen
    elif best.length >= 2:
      enc.encodeNewMatch(rc, posState, best.length, best.distance)
      li += best.length
    else:
      enc.encodeLiteral(rc, input, li, input[li])
      inc li
  enc.mf.finishChunk(input)
  enc.totalPos += int64(input.len)

proc encodeEndMarker*(enc: var LzmaEncoder; rc: var RangeEncoder) =
  ## Emit the LZMA end-of-stream marker used by unknown-size .lzma streams.
  let state = enc.model.state
  let posState = int(enc.totalPos and
                     int64((1 shl enc.model.probs.pb) - 1))
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  rc.encodeBit(enc.model.probs.isMatch[isMatchIdx], 1'u32)
  rc.encodeBit(enc.model.probs.isRep[int(state)], 0'u32)
  enc.model.state = lzmaStateAfterMatch(state)
  encodeLen(rc, enc.model.probs.lenEnc, posState, 0'u32)
  encodeDistance(rc, enc.model, 0'u32, high(uint32))
