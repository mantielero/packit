## LZMA encoder price tables and price calculations.
##
## Prices are fixed-point bit costs (``1 shl PriceShift`` units per bit) used
## by the optimal parser to compare literal, match and repeat-match choices
## under the current probability model. Tables are refreshed when the parser
## starts a new lookahead block so that every comparison in that block uses a
## consistent cost model.

import std/math
import ./lzma_common
import ./lzma_dec

const
  PriceShift* = 6
  PriceOne* = 1 shl PriceShift

type
  ProbPriceTables = object
    p0: array[2049, uint32]
    p1: array[2049, uint32]

proc buildProbPriceTables(): ProbPriceTables =
  result.p0[0] = PriceOne * 30'u32
  result.p1[0] = PriceOne * 30'u32
  result.p0[2048] = PriceOne * 30'u32
  result.p1[2048] = PriceOne * 30'u32
  for p in 1 .. 2047:
    let a = -log2(float64(p) / 2048.0) * float64(PriceOne)
    let b = -log2(float64(2048 - p) / 2048.0) * float64(PriceOne)
    result.p0[p] = max(1'u32, uint32(round(a)))
    result.p1[p] = max(1'u32, uint32(round(b)))

let probPrice = buildProbPriceTables()

# Safety proof for unchecked indexing in this module:
# - LZMA probabilities (``LzmaProb``) are initialized to 1024 and updated by
#   the range coder's shift-5 rule, keeping them in 1..2047, so indexing the
#   2049-entry price tables by ``p`` is always in bounds.
# - Probability arrays are sized for validated lc/lp/pb (lc + lp <= 4,
#   pb <= 4); tree bases and levels are fixed constants inside each sequence
#   (len trees within 514 entries, posSlot within 256, litProbs within
#   0x300 * (1 shl (lc + lp))).
# - Length symbols are length - 2 in 0..271, posState in 0..15,
#   lenToPosState in 0..3, dist0 < 128 for the distance price cache, and
#   alignment values in 0..15; literal states are bounded by
#   1 shl (lc + lp) <= 16.
# - Price sums are bounded by a few million fixed-point units (well below
#   2^32) for the bounded parser horizon.
{.push checks: off.}

proc price0*(p: LzmaProb): uint32 {.inline.} =
  probPrice.p0[int(p)]

proc price1*(p: LzmaProb): uint32 {.inline.} =
  probPrice.p1[int(p)]

type
  EncPrices* = object
    lenPrice*: array[16, array[LzmaNumLenSymbols, uint32]]
    repLenPrice*: array[16, array[LzmaNumLenSymbols, uint32]]
    posSlotPrice*: array[LzmaNumLenToPosStates, array[64, uint32]]
    distPrice*: array[LzmaNumLenToPosStates, array[128, uint32]]
    alignPrice*: array[16, uint32]
    litPrice*: array[16, array[256, uint32]]

proc bitTreePrice(probs: seq[LzmaProb]; base, numBits: int;
                  value: uint32): uint32 {.inline.} =
  var m = 1
  for i in countdown(numBits - 1, 0):
    let bit = (value shr i) and 1'u32
    let p = probs[base + m]
    if bit == 0'u32:
      result += price0(p)
    else:
      result += price1(p)
    m = (m shl 1) or int(bit)

proc reverseBitTreePrice(probs: seq[LzmaProb]; base, numBits: int;
                         value: uint32): uint32 {.inline.} =
  var m = 1
  for i in 0 ..< numBits:
    let bit = (value shr i) and 1'u32
    let p = probs[base + m]
    if bit == 0'u32:
      result += price0(p)
    else:
      result += price1(p)
    m = (m shl 1) or int(bit)

proc lenTreePrice(probs: seq[LzmaProb]; posState: int;
                  lenSymbol: uint32): uint32 {.inline.} =
  if lenSymbol < 8'u32:
    result = price0(probs[LzmaLenChoiceOffset])
    result += bitTreePrice(probs, LzmaLenLowOffset + posState * 8, 3,
                           lenSymbol)
  elif lenSymbol < 16'u32:
    result = price1(probs[LzmaLenChoiceOffset])
    result += price0(probs[LzmaLenChoice2Offset])
    result += bitTreePrice(probs, LzmaLenMidOffset + posState * 8, 3,
                           lenSymbol - 8'u32)
  else:
    result = price1(probs[LzmaLenChoiceOffset])
    result += price1(probs[LzmaLenChoice2Offset])
    result += bitTreePrice(probs, LzmaLenHighOffset, 8, lenSymbol - 16'u32)

proc posSlotForDist*(dist0: uint32): uint32 {.inline.} =
  if dist0 < 4'u32:
    return dist0
  let bit = lzmaIlog2(dist0)
  uint32(bit shl 1) or ((dist0 shr (bit - 1)) and 1'u32)

proc updatePrices*(prices: var EncPrices; model: LzmaDecoder) =
  let numPosStates = 1 shl model.probs.pb
  for ps in 0 ..< numPosStates:
    for ls in 0 ..< LzmaNumLenSymbols:
      prices.lenPrice[ps][ls] =
        lenTreePrice(model.probs.lenEnc, ps, uint32(ls))
      prices.repLenPrice[ps][ls] =
        lenTreePrice(model.probs.repLenEnc, ps, uint32(ls))

  for lts in 0 ..< LzmaNumLenToPosStates:
    let base = lts * 64
    for slot in 0 ..< 64:
      prices.posSlotPrice[lts][slot] =
        bitTreePrice(model.probs.posSlot, base, 6, uint32(slot))

  for v in 0 ..< 16:
    prices.alignPrice[v] =
      reverseBitTreePrice(model.probs.posAlign, 0, LzmaNumAlignBits,
                          uint32(v))

  for lts in 0 ..< LzmaNumLenToPosStates:
    for dist0 in 0 ..< 128:
      let slot = posSlotForDist(uint32(dist0))
      var p = prices.posSlotPrice[lts][int(slot)]
      if slot >= 4'u32:
        let numDirectBits = int((slot shr 1) - 1'u32)
        let base = (2'u32 or (slot and 1'u32)) shl numDirectBits
        let rem = uint32(dist0) - base
        let start = int(base) - int(slot) - 1
        p += reverseBitTreePrice(model.probs.posDecoders, start,
                                 numDirectBits, rem)
      prices.distPrice[lts][dist0] = p

  let numLitStates = 1 shl (model.probs.lc + model.probs.lp)
  var nodePrice: array[512, uint32]
  for litState in 0 ..< numLitStates:
    let base = litState * LzmaLitProbsPerContext
    nodePrice[1] = 0'u32
    for node in 1 .. 255:
      let p = model.probs.litProbs[base + node]
      let c0 = node shl 1
      let c1 = c0 or 1
      let pr = nodePrice[node]
      let p0 = pr + price0(p)
      let p1 = pr + price1(p)
      if c0 >= 256:
        prices.litPrice[litState][c0 - 256] = p0
        prices.litPrice[litState][c1 - 256] = p1
      else:
        nodePrice[c0] = p0
        nodePrice[c1] = p1

proc matchedLiteralPrice*(prices: EncPrices; model: LzmaDecoder;
                          litState: int; state: uint32;
                          matchByte, value: byte): uint32 {.inline.} =
  if state < LzmaNumLitStates:
    return prices.litPrice[litState][int(value)]
  let base = litState * LzmaLitProbsPerContext
  var mb = uint32(matchByte)
  var symbol = 1'u32
  var matched = true
  for i in countdown(7, 0):
    let bit = (uint32(value) shr i) and 1'u32
    if matched:
      let matchBit = (mb shr 7) and 1'u32
      mb = mb shl 1
      let p = model.probs.litProbs[
        base + ((1 + int(matchBit)) shl 8) + int(symbol)]
      if bit == 0'u32: result += price0(p) else: result += price1(p)
      if bit != matchBit:
        matched = false
    else:
      let p = model.probs.litProbs[base + int(symbol)]
      if bit == 0'u32: result += price0(p) else: result += price1(p)
    symbol = (symbol shl 1) or bit

proc distancePriceLts*(prices: EncPrices; model: LzmaDecoder;
                       lts: int; dist0: uint32): uint32 {.inline.} =
  ## Distance price given the already-computed length-to-position state.
  if dist0 < 128'u32:
    return prices.distPrice[lts][int(dist0)]
  let slot = posSlotForDist(dist0)
  result = prices.posSlotPrice[lts][int(slot)]
  let numDirectBits = (int(slot shr 1) - 1)
  let base = (2'u32 or (slot and 1'u32)) shl numDirectBits
  let rem = dist0 - base
  if slot < uint32(LzmaEndPosModelIndex):
    let start = int(base) - int(slot) - 1
    result += reverseBitTreePrice(model.probs.posDecoders, start,
                                  numDirectBits, rem)
  else:
    result += uint32(numDirectBits - LzmaNumAlignBits) * PriceOne
    result += prices.alignPrice[int(rem and 15'u32)]

proc distancePrice*(prices: EncPrices; model: LzmaDecoder;
                    lenSymbol, dist0: uint32): uint32 {.inline.} =
  prices.distancePriceLts(model, int(lzmaLenToPosState(lenSymbol)), dist0)

proc matchPrice*(prices: EncPrices; model: LzmaDecoder; state: uint32;
                 posState: int; length: int; dist0: uint32): uint32 {.inline.} =
  let lenSymbol = uint32(length - LzmaMatchMinLen)
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  result = price1(model.probs.isMatch[isMatchIdx])
  result += price0(model.probs.isRep[int(state)])
  result += prices.lenPrice[posState][int(lenSymbol)]
  result += distancePrice(prices, model, lenSymbol, dist0)

proc repPrice*(prices: EncPrices; model: LzmaDecoder; state: uint32;
               posState: int; repIndex: int; length: int): uint32 {.inline.} =
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  result = price1(model.probs.isMatch[isMatchIdx])
  result += price1(model.probs.isRep[int(state)])
  if repIndex == 0:
    result += price0(model.probs.isRepG0[int(state)])
    result += price1(model.probs.isRep0Long[isMatchIdx])
  else:
    result += price1(model.probs.isRepG0[int(state)])
    if repIndex == 1:
      result += price0(model.probs.isRepG1[int(state)])
    else:
      result += price1(model.probs.isRepG1[int(state)])
      if repIndex == 2:
        result += price0(model.probs.isRepG2[int(state)])
      else:
        result += price1(model.probs.isRepG2[int(state)])
  result += prices.repLenPrice[posState][length - LzmaMatchMinLen]

proc shortRepPrice*(model: LzmaDecoder; state: uint32;
                    posState: int): uint32 {.inline.} =
  let isMatchIdx = int(state) * LzmaNumPosStatesMax + posState
  result = price1(model.probs.isMatch[isMatchIdx])
  result += price1(model.probs.isRep[int(state)])
  result += price0(model.probs.isRepG0[int(state)])
  result += price0(model.probs.isRep0Long[isMatchIdx])

{.pop.}
