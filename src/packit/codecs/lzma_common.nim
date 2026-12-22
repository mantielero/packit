## Shared LZMA constants, property parsing and state transitions.
##
## Used by both the decoder and encoder. No allocations or I/O happen here.

import ../errors

const
  LzmaNumStates* = 12
  LzmaNumPosBitsMax* = 4
  LzmaNumPosStatesMax* = 16
  LzmaNumLenToPosStates* = 4
  LzmaNumPosSlotBits* = 6
  LzmaNumAlignBits* = 4
  LzmaEndPosModelIndex* = 14
  LzmaNumFullDistances* = 128
  LzmaMatchMinLen* = 2
  LzmaMatchMaxLen* = 273
  LzmaNumLenSymbols* = 272
  LzmaNumLitStates* = 7
  LzmaBitModelTotalBits* = 11
  LzmaBitModelTotal* = 2048
  LzmaMoveBits* = 5
  LzmaTopValue* = 0x01000000'u32
  LzmaProbInit* = 1024'u16
  LzmaNumPosDecoders* = 114
  LzmaNumPosSlots* = 4 * 64
  LzmaLenProbsSize* = 514
  LzmaLenChoiceOffset* = 0
  LzmaLenChoice2Offset* = 1
  LzmaLenLowOffset* = 2
  LzmaLenMidOffset* = 2 + 16 * 8
  LzmaLenHighOffset* = 2 + 16 * 8 + 16 * 8
  LzmaLitProbsPerContext* = 0x300
  LzmaLclpMax* = 4

type
  LzmaProb* = uint16

  LzmaProperties* = object
    lc*: uint8
    lp*: uint8
    pb*: uint8
    dictionarySize*: uint32

  LzmaState* = object
    ## Symbol state and the four recent-distance registers (zero-based).
    state*: uint32
    rep0*: uint32
    rep1*: uint32
    rep2*: uint32
    rep3*: uint32

proc parseLzmaPropsByte*(b: byte): tuple[lc, lp, pb: uint8] =
  ## Decode the one-byte lc/lp/pb property (also used by LZMA2 chunks).
  if int(b) >= 9 * 5 * 5:
    raise packitFormat("Invalid LZMA properties byte")
  let lc = uint8(int(b) mod 9)
  let rem = int(b) div 9
  let lp = uint8(rem mod 5)
  let pb = uint8(rem div 5)
  if int(lc) + int(lp) > LzmaLclpMax:
    raise packitFormat("LZMA lc + lp exceeds supported maximum (4)")
  (lc, lp, pb)

proc encodeLzmaPropsByte*(lc, lp, pb: uint8): byte =
  ## Encode lc/lp/pb into the LZMA property byte.
  if lc > 8'u8 or lp > 4'u8 or pb > 4'u8 or int(lc) + int(lp) > LzmaLclpMax:
    raise packitFormat("Invalid LZMA lc/lp/pb properties")
  byte((int(pb) * 5 + int(lp)) * 9 + int(lc))

proc lzmaLitContexts*(lc, lp: int): int =
  0x300 shl (lc + lp)

proc lzmaStateAfterLiteral*(state: uint32): uint32 {.inline.} =
  if state < 4'u32: 0'u32
  elif state < 10'u32: state - 3'u32
  else: state - 6'u32

proc lzmaStateAfterMatch*(state: uint32): uint32 {.inline.} =
  if state < 7'u32: 7'u32 else: 10'u32

proc lzmaStateAfterRep*(state: uint32): uint32 {.inline.} =
  if state < 7'u32: 8'u32 else: 11'u32

proc lzmaStateAfterShortRep*(state: uint32): uint32 {.inline.} =
  if state < 7'u32: 9'u32 else: 11'u32

proc lzmaLenToPosState*(lenSymbol: uint32): uint32 {.inline.} =
  ## ``lenSymbol`` is the decoded length symbol (actual length - 2).
  if lenSymbol < 3'u32: lenSymbol else: 3'u32
