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

  LzmaAloneHeader* = object
    ## Parsed LZMA_Alone (`.lzma`) 13-byte header.
    props*: LzmaProperties
    uncompressedSize*: uint64
    sizeKnown*: bool

  LzmaOptions* = object
    ## Options for standalone `.lzma` compression.
    ##
    ## ``uncompressedSize == LzmaAloneUnknownSize`` writes an unknown-size
    ## header and emits the end-of-stream marker (the common streaming
    ## layout). Set it to an exact value to write a known-size header and
    ## omit the end marker.
    level*: int
    dictionarySize*: uint32
    lc*, lp*, pb*: int
    uncompressedSize*: uint64
    maxMemoryUsage*: uint64

  LzmaDecodeOptions* = object
    ## Safety limits for standalone `.lzma` decompression.
    maxDecompressedSize*: uint64
    maxMemoryUsage*: uint64
    maxCompressionRatio*: float64

  LzmaState* = object
    ## Symbol state and the four recent-distance registers (zero-based).
    state*: uint32
    rep0*: uint32
    rep1*: uint32
    rep2*: uint32
    rep3*: uint32

when defined(gcc) or defined(clang):
  proc lzmaBuiltinClz32(x: uint32): cint
    {.importc: "__builtin_clz", nodecl, raises: [].}
  proc lzmaBuiltinCtz64(x: uint64): cint
    {.importc: "__builtin_ctzll", nodecl, raises: [].}

proc lzmaCtz64*(x: uint64): int {.inline, raises: [].} =
  ## Trailing zero count for a non-zero 64-bit value (compiler intrinsic on
  ## GCC/Clang, portable bit loop elsewhere). Safety: callers prove x != 0;
  ## the fallback returns 64 only for x == 0 so it never loops forever.
  when defined(gcc) or defined(clang):
    int(lzmaBuiltinCtz64(x))
  else:
    var v = x
    var n = 0
    while (v and 1'u64) == 0'u64 and n < 64:
      v = v shr 1
      inc n
    n

proc lzmaIlog2*(x: uint32): int {.inline, raises: [].} =
  ## Floor of log2 for a positive 32-bit value.
  when defined(gcc) or defined(clang):
    int(31'u32 - uint32(lzmaBuiltinClz32(x)))
  else:
    var v = x
    var n = 0'u32
    while v > 1'u32:
      v = v shr 1
      inc n
    int(n)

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

const
  LzmaAloneHeaderSize* = 13
  LzmaAloneUnknownSize* = high(uint64)
  LzmaDefaultMaxMemoryUsage* = 256'u64 * 1024'u64 * 1024'u64
  LzmaMinDictionarySize* = 4096'u32
  LzmaMaxDictionarySize* = 1024'u32 * 1024'u32 * 1024'u32

proc defaultLzmaOptions*(): LzmaOptions =
  LzmaOptions(
    level: 6,
    dictionarySize: 0'u32,
    lc: 3,
    lp: 0,
    pb: 2,
    uncompressedSize: LzmaAloneUnknownSize,
    maxMemoryUsage: LzmaDefaultMaxMemoryUsage)

proc defaultLzmaDecodeOptions*(): LzmaDecodeOptions =
  LzmaDecodeOptions(
    maxDecompressedSize: 0'u64,
    maxMemoryUsage: LzmaDefaultMaxMemoryUsage,
    maxCompressionRatio: 0.0)

proc lzmaDefaultDictionarySize*(level: int): uint32 =
  ## Default LZMA dictionary size for compression levels 0..9.
  case level
  of 0: 4096'u32
  of 1: 1024'u32 * 1024'u32
  of 2: 2'u32 * 1024'u32 * 1024'u32
  of 3, 4: 4'u32 * 1024'u32 * 1024'u32
  of 5, 6: 8'u32 * 1024'u32 * 1024'u32
  of 7, 8: 16'u32 * 1024'u32 * 1024'u32
  else: 32'u32 * 1024'u32 * 1024'u32

proc parseLzmaAloneHeader*(data: openArray[byte]): LzmaAloneHeader =
  ## Parse the 13-byte LZMA_Alone header: properties byte, 32-bit
  ## little-endian dictionary size and 64-bit little-endian uncompressed size
  ## (all ones means unknown size + end marker).
  if data.len < LzmaAloneHeaderSize:
    raise packitFormat("LZMA header too small")
  let (lc, lp, pb) = parseLzmaPropsByte(data[0])
  let dictSize = uint32(data[1]) or (uint32(data[2]) shl 8) or
                 (uint32(data[3]) shl 16) or (uint32(data[4]) shl 24)
  if dictSize == 0'u32:
    raise packitFormat("LZMA dictionary size cannot be zero")
  var size = 0'u64
  for i in countdown(7, 0):
    size = (size shl 8) or uint64(data[5 + i])
  result.props = LzmaProperties(lc: lc, lp: lp, pb: pb,
                                dictionarySize: dictSize)
  result.sizeKnown = size != LzmaAloneUnknownSize
  result.uncompressedSize = size

proc encodeLzmaAloneHeader*(props: LzmaProperties;
                            uncompressedSize: uint64): array[LzmaAloneHeaderSize, byte] =
  ## Encode a 13-byte LZMA_Alone header. ``uncompressedSize`` equal to
  ## ``LzmaAloneUnknownSize`` marks an unknown-size stream.
  let propsByte = encodeLzmaPropsByte(props.lc, props.lp, props.pb)
  if props.dictionarySize == 0'u32:
    raise packitFormat("LZMA dictionary size cannot be zero")
  result[0] = propsByte
  for i in 0 .. 3:
    result[1 + i] = byte((props.dictionarySize shr (8 * i)) and 0xFF'u32)
  for i in 0 .. 7:
    result[5 + i] = byte((uncompressedSize shr (8 * i)) and 0xFF'u64)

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
