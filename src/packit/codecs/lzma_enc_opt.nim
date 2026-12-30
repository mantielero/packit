## LZMA optimal parser and chunk/stream encoding drivers.
##
## The parser performs forward dynamic programming over a bounded lookahead
## block, considering literals, short repeats, repeat matches and new matches.
## Match costs come from ``lzma_price`` using the model probabilities at the
## start of the block; the selected path is then encoded through the shared
## symbol emitters, which update the real probability model.

import ../errors
import ./lzma_common
import ./lzma_range
import ./lzma_dec
import ./lzma_mf
import ./lzma_enc_base
import ./lzma_price

const
  OptsMax* = 4096
  OptPriceInf = high(uint32)

  TokLiteral = 0'u8
  TokShortRep = 1'u8
  TokRep = 2'u8
  TokMatch = 3'u8

type
  OptEntry = object
    price: uint32
    gen: uint32
    prev: int32
    backKind: uint8
    backLen: uint16
    backDist: uint32
    state: uint8
    reps: array[4, uint32]

  OptToken = object
    kind: uint8
    len: uint16
    dist: uint32

# Safety proof for unchecked indexing in the optimal parser:
# - ``opt``/``tokens`` have OptsMax + 1 = 4097 entries; every transition
#   target is bounded by the block horizon (<= OptsMax) and every length is
#   capped to the remaining input (2..273), so ``cur + length`` stays within
#   ``0 .. horizon`` and backtracking token count within ``0 .. horizon``.
# - Probability/price indices follow ``lzma_price``'s invariants: state
#   0..11, posState 0..15, length symbol 0..271, literal state <= 15.
# - Input offsets are bounded by ``li0 + horizon <= input.len`` and token
#   lengths emitted by ``encodePath`` sum exactly to ``endPos <= horizon``.
# - LzmaMatchFinder ring pointers access a non-empty ring allocated for
#   level > 0 (the parser is never called for level 0).
{.push checks: off.}

proc writeOpt(opt: var seq[OptEntry]; gen: uint32; nxt: int; price: uint32;
              prev: int; kind: uint8; length: int; dist: uint32;
              state: uint32; reps: array[4, uint32]) {.noinline.} =
  opt[nxt].gen = gen
  opt[nxt].price = price
  opt[nxt].prev = int32(prev)
  opt[nxt].backKind = kind
  opt[nxt].backLen = uint16(length)
  opt[nxt].backDist = dist
  opt[nxt].state = uint8(state)
  opt[nxt].reps = reps

template relax(opt: var seq[OptEntry]; pGen: uint32; pNxt: int;
               pPrice: uint32; pPrev: int; pKind: uint8; pLen: int;
               pDist: uint32; pState: uint32;
               pReps: array[4, uint32]) =
  if opt[pNxt].gen != pGen or pPrice < opt[pNxt].price:
    writeOpt(opt, pGen, pNxt, pPrice, pPrev, pKind, pLen, pDist, pState,
             pReps)

proc repReordered(reps: array[4, uint32]; r: int): array[4, uint32] =
  result = reps
  case r
  of 1:
    result[0] = reps[1]
    result[1] = reps[0]
  of 2:
    result[0] = reps[2]
    result[1] = reps[0]
    result[2] = reps[1]
  of 3:
    result[0] = reps[3]
    result[1] = reps[0]
    result[2] = reps[1]
    result[3] = reps[2]
  else:
    discard

proc encodePath(enc: var LzmaEncoder; rc: var RangeEncoder;
                input: openArray[byte]; opt: var seq[OptEntry];
                tokens: var seq[OptToken]; li0, endPos, maxCompressed: int;
                pbMask: int64): int =
  var pos = endPos
  var ntok = 0
  while pos > 0:
    let e = opt[pos]
    if e.prev < 0:
      raise packitCodec("LZMA optimal parser path is broken")
    tokens[ntok] = OptToken(kind: e.backKind, len: e.backLen,
                            dist: e.backDist)
    inc ntok
    pos = int(e.prev)
  var localPos = li0
  for ti in countdown(ntok - 1, 0):
    let tok = tokens[ti]
    let gpos = enc.totalPos + int64(localPos)
    let ps = int(gpos and pbMask)
    case tok.kind
    of TokLiteral:
      enc.encodeLiteral(rc, input, localPos, input[localPos])
      inc localPos
    of TokShortRep:
      enc.encodeShortRep(rc, ps)
      inc localPos
    of TokRep:
      enc.encodeRepMatch(rc, ps, int(tok.dist), int(tok.len))
      localPos += int(tok.len)
    of TokMatch:
      enc.encodeNewMatch(rc, ps, int(tok.len), tok.dist)
      localPos += int(tok.len)
    else:
      raise packitCodec("Invalid LZMA optimal token")
    if maxCompressed > 0 and rc.output.len > maxCompressed:
      raise newException(LzmaChunkTooBig, "LZMA chunk exceeds limit")
  localPos

proc encodeOptimalRange(enc: var LzmaEncoder; rc: var RangeEncoder;
                        input: openArray[byte]; maxCompressed: int) =
  let lc = enc.model.probs.lc
  let lp = enc.model.probs.lp
  let pb = enc.model.probs.pb
  let lpMask = int64((1 shl lp) - 1)
  let pbMask = int64((1 shl pb) - 1)
  let niceLen = enc.mf.niceLen
  var opt = newSeq[OptEntry](OptsMax + 1)
  var tokens = newSeq[OptToken](OptsMax + 1)
  var distForLen: array[LzmaMatchMaxLen + 1, uint32]
  var repLens: array[4, int]
  var prices: EncPrices
  var li0 = 0
  var gen = 0'u32
  var lastPricePos = -1
  let inputPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let ringPtr = cast[ptr UncheckedArray[byte]](addr enc.mf.ring[0])
  let inputLen = input.len

  while li0 < input.len:
    let horizon = min(OptsMax, input.len - li0)
    if lastPricePos < 0 or li0 - lastPricePos >= 2 * OptsMax:
      prices.updatePrices(enc.model)
      lastPricePos = li0
    inc gen
    if gen == 0'u32:
      for i in 0 ..< opt.len:
        opt[i].gen = 0'u32
      gen = 1'u32
    opt[0].gen = gen
    opt[0].price = 0'u32
    opt[0].prev = -1
    opt[0].state = uint8(enc.model.state)
    opt[0].reps[0] = enc.model.rep0
    opt[0].reps[1] = enc.model.rep1
    opt[0].reps[2] = enc.model.rep2
    opt[0].reps[3] = enc.model.rep3
    var shortcut = false

    for cur in 0 ..< horizon:
      let li = li0 + cur
      let maxLenBlock = min(LzmaMatchMaxLen, horizon - cur)
      let matchLen = enc.mf.findMatches(input, li, maxLenBlock, distForLen)
      if opt[cur].gen != gen:
        continue

      let curPrice = opt[cur].price
      let curState = uint32(opt[cur].state)
      let curReps = opt[cur].reps
      let globalPos = enc.totalPos + int64(li)
      let posState = int(globalPos and pbMask)

      for r in 0 .. 3:
        let dist = uint64(curReps[r]) + 1'u64
        repLens[r] = enc.mf.matchLengthAt(inputPtr, ringPtr, inputLen, li,
                                          dist, maxLenBlock)

      # Long matches are taken greedily (shortcut) to bound the parser cost
      # on highly repetitive data.
      var longKind = 0'u8
      var longLen = 0
      var longRep = 0
      if matchLen >= niceLen:
        longKind = TokMatch
        longLen = matchLen
      for r in 0 .. 3:
        let l = repLens[r]
        if l >= niceLen:
          if l > longLen or (l == longLen and longKind != TokRep and
              (longKind == 0'u8 or longKind == TokMatch)):
            longKind = TokRep
            longLen = l
            longRep = r
          elif l == longLen and longKind == TokRep and r < longRep:
            longRep = r
      if longLen >= niceLen:
        var localPos = encodePath(enc, rc, input, opt, tokens, li0, cur,
                                  maxCompressed, pbMask)
        let ps = int((enc.totalPos + int64(localPos)) and pbMask)
        if longKind == TokMatch:
          enc.encodeNewMatch(rc, ps, longLen, distForLen[longLen])
        else:
          enc.encodeRepMatch(rc, ps, longRep, longLen)
        if maxCompressed > 0 and rc.output.len > maxCompressed:
          raise newException(LzmaChunkTooBig, "LZMA chunk exceeds limit")
        li0 = localPos + longLen
        shortcut = true
        break

      # Literal transition.
      block:
        let prevByte =
          if globalPos == 0'i64: 0'u8
          else: enc.mf.byteAtGlobal(input, globalPos - 1'i64)
        var litState = int((globalPos and lpMask) shl lc)
        if lc > 0:
          litState += int(prevByte shr (8 - lc))
        var litCost: uint32
        if curState >= 7'u32:
          let dist = uint64(curReps[0]) + 1'u64
          if dist > uint64(globalPos):
            raise packitCodec("LZMA encoder rep distance exceeds produced data")
          let matchByte = enc.mf.byteAtGlobal(input, globalPos - int64(dist))
          litCost = prices.matchedLiteralPrice(enc.model, litState, curState,
                                               matchByte, input[li])
        else:
          litCost = prices.matchedLiteralPrice(enc.model, litState, curState,
                                               0'u8, input[li])
        let newState = lzmaStateAfterLiteral(curState)
        relax(opt, gen, cur + 1, curPrice + litCost, cur, TokLiteral, 1, 0'u32,
              newState, curReps)

      # Repeat matches (including the short rep0 length-1 form).
      let isMatchIdx = int(curState) * LzmaNumPosStatesMax + posState
      let matchBase = curPrice + price1(enc.model.probs.isMatch[isMatchIdx])
      let repBase = matchBase + price1(enc.model.probs.isRep[int(curState)])
      for r in 0 .. 3:
        let l = repLens[r]
        if r == 0 and l >= 1:
          let cost = curPrice + shortRepPrice(enc.model, curState, posState)
          let newState = lzmaStateAfterShortRep(curState)
          relax(opt, gen, cur + 1, cost, cur, TokShortRep, 1, 0'u32,
                newState, curReps)
        if l >= 2:
          let newReps = repReordered(curReps, r)
          let newState = lzmaStateAfterRep(curState)
          var bitsCost = repBase
          if r == 0:
            bitsCost += price0(enc.model.probs.isRepG0[int(curState)]) +
                        price1(enc.model.probs.isRep0Long[isMatchIdx])
          else:
            bitsCost += price1(enc.model.probs.isRepG0[int(curState)])
            if r == 1:
              bitsCost += price0(enc.model.probs.isRepG1[int(curState)])
            else:
              bitsCost += price1(enc.model.probs.isRepG1[int(curState)]) +
                          (if r == 2:
                            price0(enc.model.probs.isRepG2[int(curState)])
                          else:
                            price1(enc.model.probs.isRepG2[int(curState)]))
          for length in 2 .. l:
            let cost = bitsCost +
                       prices.repLenPrice[posState][length - LzmaMatchMinLen]
            relax(opt, gen, cur + length, cost, cur, TokRep, length, uint32(r),
                  newState, newReps)

      # New matches from the match finder.
      if matchLen >= 2:
        let newState = lzmaStateAfterMatch(curState)
        var newReps = curReps
        newReps[3] = curReps[2]
        newReps[2] = curReps[1]
        newReps[1] = curReps[0]
        let newMatchBase = matchBase +
                           price0(enc.model.probs.isRep[int(curState)])
        var lastDist = high(uint32)
        var lastLts = -1
        var distCost = 0'u32
        let lenPrices = addr prices.lenPrice[posState]
        let shortEnd = min(matchLen, 4)
        for length in 2 .. shortEnd:
          let dist = distForLen[length]
          let d0 = dist - 1'u32
          let lenSymbol = length - LzmaMatchMinLen
          let lts = lenSymbol
          if d0 != lastDist or lts != lastLts:
            distCost = prices.distancePriceLts(enc.model, lts, d0)
            lastDist = d0
            lastLts = lts
          newReps[0] = d0
          let cost = newMatchBase + lenPrices[lenSymbol] + distCost
          relax(opt, gen, cur + length, cost, cur, TokMatch, length, dist,
                newState, newReps)
        if matchLen >= 5:
          block:
            let length = 5
            let dist = distForLen[length]
            let d0 = dist - 1'u32
            let lenSymbol = length - LzmaMatchMinLen
            if d0 != lastDist or lastLts != 3:
              distCost = prices.distancePriceLts(enc.model, 3, d0)
              lastDist = d0
              lastLts = 3
            newReps[0] = d0
            let cost = newMatchBase + lenPrices[lenSymbol] + distCost
            relax(opt, gen, cur + length, cost, cur, TokMatch, length, dist,
                  newState, newReps)
          for length in 6 .. matchLen:
            let dist = distForLen[length]
            let d0 = dist - 1'u32
            if d0 != lastDist:
              distCost = prices.distancePriceLts(enc.model, 3, d0)
              lastDist = d0
            let lenSymbol = length - LzmaMatchMinLen
            newReps[0] = d0
            let cost = newMatchBase + lenPrices[lenSymbol] + distCost
            relax(opt, gen, cur + length, cost, cur, TokMatch, length, dist,
                  newState, newReps)

    if shortcut:
      continue

    # Backtrack the best path to the horizon.
    li0 = encodePath(enc, rc, input, opt, tokens, li0, horizon,
                     maxCompressed, pbMask)

type
  FastChoice = object
    kind: uint8       # 0 literal, 1 short rep, 2 rep match, 3 new match
    length: int
    dist: uint32
    repIndex: int

proc computeFastChoice(matchLen: int;
                       distPtr: ptr UncheckedArray[uint32];
                       repLens: array[4, int]): FastChoice {.inline.} =
  var bestRep = -1
  var bestRepLen = 0
  for r in 0 .. 3:
    if repLens[r] > bestRepLen:
      bestRepLen = repLens[r]
      bestRep = r
  result.length = 1
  if bestRepLen >= 2 and bestRepLen >= matchLen:
    result.kind = 2'u8
    result.length = bestRepLen
    result.repIndex = bestRep
  elif matchLen >= 2 and
      not (matchLen == 2 and distPtr[2] > 256'u32):
    let d = distPtr[matchLen]
    if d != 0'u32:
      result.kind = 3'u8
      result.length = matchLen
      result.dist = d
  if result.kind == 0'u8 and bestRepLen >= 2:
    result.kind = 2'u8
    result.length = bestRepLen
    result.repIndex = bestRep
  if result.kind == 0'u8 and repLens[0] >= 1:
    result.kind = 1'u8

proc fillRepLens(mf: LzmaMatchFinder; inputPtr, ringPtr: ptr UncheckedArray[byte];
                 inputLen, li, maxLen: int; reps: array[4, uint32];
                 repLens: var array[4, int]) {.inline.} =
  for r in 0 .. 3:
    let dist = uint64(reps[r]) + 1'u64
    repLens[r] = mf.matchLengthAt(inputPtr, ringPtr, inputLen, li, dist,
                                  maxLen)

proc encodeFastRange(enc: var LzmaEncoder; rc: var RangeEncoder;
                      input: openArray[byte]; maxCompressed: int) =
  ## Fast lazy parser for level 1: at each position choose a repeat match,
  ## new match, short rep0 or literal; defer a short match to the next
  ## position when that yields a strictly longer match (one-byte lazy
  ## lookahead), and take long matches directly. Safety follows the parent
  ## unchecked block: all positions are bounded by ``inputLen``, lengths by
  ## ``LzmaMatchMaxLen``, distances by the match finder window, and
  ## probability indices follow the model invariants.
  let pb = enc.model.probs.pb
  let pbMask = int64((1 shl pb) - 1)
  let niceLen = enc.mf.niceLen
  var distForLen: array[LzmaMatchMaxLen + 1, uint32]
  var repLens: array[4, int]
  var li = 0
  let inputPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let ringPtr = cast[ptr UncheckedArray[byte]](addr enc.mf.ring[0])
  let inputLen = input.len
  var curChoice: FastChoice
  var haveCur = false
  while li < inputLen:
    let maxLen = min(LzmaMatchMaxLen, inputLen - li)
    var curReps = [enc.model.rep0, enc.model.rep1, enc.model.rep2,
                   enc.model.rep3]
    if not haveCur:
      let matchLen = enc.mf.findMatches(input, li, maxLen, distForLen)
      fillRepLens(enc.mf, inputPtr, ringPtr, inputLen, li, maxLen, curReps,
                  repLens)
      curChoice = computeFastChoice(matchLen,
                                    cast[ptr UncheckedArray[uint32]](
                                      addr distForLen[0]),
                                    repLens)
    var deferLiteral = false
    var nextChoice: FastChoice
    if curChoice.kind >= 2'u8 and curChoice.length < niceLen and
        li + 1 < inputLen:
      let nextLi = li + 1
      let nextMaxLen = min(LzmaMatchMaxLen, inputLen - nextLi)
      let nextMatchLen = enc.mf.findMatches(input, nextLi, nextMaxLen,
                                            distForLen)
      fillRepLens(enc.mf, inputPtr, ringPtr, inputLen, nextLi, nextMaxLen,
                  curReps, repLens)
      nextChoice = computeFastChoice(nextMatchLen,
                                     cast[ptr UncheckedArray[uint32]](
                                       addr distForLen[0]),
                                     repLens)
      if nextChoice.kind >= 2'u8 and
          nextChoice.length > curChoice.length + 1:
        deferLiteral = true
    let globalPos = enc.totalPos + int64(li)
    let ps = int(globalPos and pbMask)
    if deferLiteral:
      enc.encodeLiteral(rc, input, li, input[li])
      if maxCompressed > 0 and rc.output.len > maxCompressed:
        raise newException(LzmaChunkTooBig, "LZMA chunk exceeds limit")
      inc li
      curChoice = nextChoice
      haveCur = true
    else:
      case curChoice.kind
      of 2'u8:
        enc.encodeRepMatch(rc, ps, curChoice.repIndex, curChoice.length)
      of 3'u8:
        enc.encodeNewMatch(rc, ps, curChoice.length, curChoice.dist)
      of 1'u8:
        enc.encodeShortRep(rc, ps)
      else:
        enc.encodeLiteral(rc, input, li, input[li])
      if maxCompressed > 0 and rc.output.len > maxCompressed:
        raise newException(LzmaChunkTooBig, "LZMA chunk exceeds limit")
      li += curChoice.length
      haveCur = false

{.pop.}

proc encodeLiteralsOnly(enc: var LzmaEncoder; rc: var RangeEncoder;
                        input: openArray[byte]) =
  var li = 0
  while li < input.len:
    enc.encodeLiteral(rc, input, li, input[li])
    inc li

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
  var failed = false
  try:
    if enc.level <= 1:
      encodeFastRange(enc, rc, input, LzmaChunkMaxCompressed)
    else:
      encodeOptimalRange(enc, rc, input, LzmaChunkMaxCompressed)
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
    encodeLiteralsOnly(enc, rc, input)
    enc.totalPos += int64(input.len)
    return
  enc.mf.beginChunk(enc.totalPos)
  if enc.level <= 1:
    encodeFastRange(enc, rc, input, 0)
  else:
    encodeOptimalRange(enc, rc, input, 0)
  enc.mf.finishChunk(input)
  enc.totalPos += int64(input.len)
