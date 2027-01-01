## LZMA range coder (decoder and encoder).
##
## The decoder reads from an immutable byte slice; the encoder appends to a
## caller-owned byte buffer. Truncated input always raises a PackitCodecError.

import ../errors
import ./lzma_common
import ./xz_input

type
  RangeDecoder* = object
    range*: uint32
    code*: uint32
    buf: ptr UncheckedArray[byte]
    len*: int
    pos*: int
    streaming*: bool
    stream*: XzByteSource

  RangeEncoder* = object
    low*: uint64
    range*: uint32
    cache: byte
    cacheSize: uint64
    output*: seq[byte]

proc initRangeDecoder*(data: openArray[byte]): RangeDecoder =
  ## Initialize a range decoder. The first byte must be zero and at least
  ## five bytes are required for the initial code word.
  if data.len < 5:
    raise packitCodec("Truncated LZMA range coder stream")
  if data[0] != 0'u8:
    raise packitFormat("LZMA range coder must start with a zero byte")
  result.range = 0xFFFF_FFFF'u32
  result.code = (uint32(data[1]) shl 24) or (uint32(data[2]) shl 16) or
                (uint32(data[3]) shl 8) or uint32(data[4])
  result.pos = 5
  result.len = data.len
  result.streaming = false
  if data.len > 0:
    result.buf = cast[ptr UncheckedArray[byte]](unsafeAddr data[0])

proc initStreamRangeDecoder*(src: XzByteSource): RangeDecoder =
  ## Initialize a range decoder reading compressed bytes lazily from
  ## ``src``. Truncated input raises ``PackitFormatError`` through the source.
  if src.isNil:
    raise packitFormat("LZMA range coder source is nil")
  let first = src.readByte()
  if first != 0'u8:
    raise packitFormat("LZMA range coder must start with a zero byte")
  result.range = 0xFFFF_FFFF'u32
  var code = 0'u32
  for _ in 0 ..< 4:
    code = (code shl 8) or uint32(src.readByte())
  result.code = code
  result.streaming = true
  result.stream = src
  result.len = 0
  result.pos = 0

proc normalize*(rc: var RangeDecoder) {.inline.} =
  if rc.range < LzmaTopValue:
    rc.range = rc.range shl 8
    if rc.streaming:
      rc.code = (rc.code shl 8) or uint32(rc.stream.readByte())
    else:
      if rc.pos >= rc.len:
        raise packitCodec("Truncated LZMA range coder data")
      rc.code = (rc.code shl 8) or uint32(rc.buf[rc.pos])
      inc rc.pos

proc decodeBit*(rc: var RangeDecoder; prob: var LzmaProb): uint32 =
  ## Decode one adaptive bit and update its probability.
  let p = uint32(prob)
  let bound = (rc.range shr 11) * p
  if rc.code < bound:
    rc.range = bound
    prob = LzmaProb(p + ((uint32(LzmaBitModelTotal) - p) shr LzmaMoveBits))
    result = 0'u32
  else:
    rc.range -= bound
    rc.code -= bound
    prob = LzmaProb(p - (p shr LzmaMoveBits))
    result = 1'u32
  if rc.range < LzmaTopValue:
    normalize(rc)

proc decodeBitTree*(rc: var RangeDecoder; probs: var seq[LzmaProb];
                    base, numBits: int): uint32 =
  ## Decode a normal (MSB-first) bit tree; ``base`` is the slot before the
  ## tree root (slot base+0 is unused, base+1 is root).
  var m = 1
  for _ in 0 ..< numBits:
    let bit = rc.decodeBit(probs[base + m])
    m = (m shl 1) or int(bit)
  uint32(m - (1 shl numBits))

proc decodeReverseBitTree*(rc: var RangeDecoder; probs: var seq[LzmaProb];
                           base, numBits: int): uint32 =
  ## Decode a reverse (LSB-first) bit tree; slot base+0 is unused.
  var m = 1
  var symbol = 0'u32
  for i in 0 ..< numBits:
    let bit = rc.decodeBit(probs[base + m])
    m = (m shl 1) or int(bit)
    symbol = symbol or (bit shl i)
  symbol

proc decodeDirectBits*(rc: var RangeDecoder; numBits: int): uint32 =
  ## Decode ``numBits`` equiprobable bits (MSB first).
  result = 0'u32
  for _ in 0 ..< numBits:
    rc.range = rc.range shr 1
    if rc.code >= rc.range:
      rc.code -= rc.range
      result = (result shl 1) or 1'u32
    else:
      result = result shl 1
    if rc.range < LzmaTopValue:
      normalize(rc)

proc finishChunk*(rc: var RangeDecoder) =
  ## Validate the end of a known-size LZMA stream (LZMA2 chunk).
  ## Mirrors liblzma's final normalize + ``code == 0`` check.
  if rc.range < LzmaTopValue:
    if rc.pos >= rc.len:
      raise packitCodec("Truncated LZMA range coder stream")
    rc.range = rc.range shl 8
    rc.code = (rc.code shl 8) or uint32(rc.buf[rc.pos])
    inc rc.pos
  if rc.code != 0'u32:
    raise packitCodec("Corrupt LZMA range coder stream (non-zero final code)")
  if rc.pos != rc.len:
    raise packitCodec("LZMA range coder has unconsumed trailing bytes")

proc finishStream*(rc: var RangeDecoder) =
  ## Validate the end of a stream-backed LZMA range coder.
  if rc.range < LzmaTopValue:
    rc.range = rc.range shl 8
    rc.code = (rc.code shl 8) or uint32(rc.stream.readByte())
  if rc.code != 0'u32:
    raise packitFormat("Corrupt LZMA range coder stream (non-zero final code)")

# --- Encoder ---------------------------------------------------------------

proc initRangeEncoder*(): RangeEncoder =
  result.low = 0'u64
  result.range = 0xFFFF_FFFF'u32
  result.cache = 0'u8
  result.cacheSize = 1'u64
  result.output = @[]

# Safety proof for the unchecked encoder section below:
# - Probability values are maintained within [1, LzmaBitModelTotal], so the
#   range-coder products and additions stay inside uint32/uint64 (unsigned
#   wrap is well-defined regardless).
# - Every emitted byte appends to a normal Nim seq; no untrusted indexing or
#   input-sized arithmetic happens here, and output limit checks remain at the
#   callers (``tryEncodeChunk``/stream writers).
{.push checks: off.}

proc shiftLow(rc: var RangeEncoder) {.inline.} =
  if uint32(rc.low) < 0xFF00_0000'u32 or (rc.low shr 32) != 0'u64:
    let carry = byte(rc.low shr 32)
    var temp = rc.cache
    while true:
      rc.output.add(byte(uint16(temp) + uint16(carry)))
      temp = 0xFF'u8
      dec rc.cacheSize
      if rc.cacheSize == 0'u64:
        break
    rc.cache = byte((rc.low shr 24) and 0xFF'u64)
  inc rc.cacheSize
  rc.low = (rc.low and 0x00FF_FFFF'u64) shl 8

proc encodeBit*(rc: var RangeEncoder; prob: var LzmaProb; bit: uint32)
               {.inline.} =
  let p = uint32(prob)
  let bound = (rc.range shr 11) * p
  if bit == 0'u32:
    rc.range = bound
    prob = LzmaProb(p + ((uint32(LzmaBitModelTotal) - p) shr LzmaMoveBits))
  else:
    rc.low += uint64(bound)
    rc.range -= bound
    prob = LzmaProb(p - (p shr LzmaMoveBits))
  if rc.range < LzmaTopValue:
    rc.range = rc.range shl 8
    shiftLow(rc)

proc encodeDirectBits*(rc: var RangeEncoder; value: uint32; numBits: int)
                       {.inline.} =
  for i in countdown(numBits - 1, 0):
    rc.range = rc.range shr 1
    if ((value shr i) and 1'u32) != 0'u32:
      rc.low += uint64(rc.range)
    if rc.range < LzmaTopValue:
      rc.range = rc.range shl 8
      shiftLow(rc)

proc drainOutput*(rc: var RangeEncoder): seq[byte] =
  ## Remove and return bytes emitted so far while preserving coder state.
  ## Used by streaming LZMA writers to keep memory bounded.
  result = rc.output
  rc.output = @[]

proc finishRangeEncoder*(rc: var RangeEncoder): seq[byte] =
  ## Flush the range coder and return the bytes emitted by the flush.
  for _ in 0 .. 4:
    shiftLow(rc)
  result = rc.output

{.pop.}
