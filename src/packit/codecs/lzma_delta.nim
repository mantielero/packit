## XZ Delta filter (filter ID 0x03).
##
## Delta coding is stateful and reversible. The history stores original
## (unfiltered) bytes: the encoder subtracts the byte ``distance`` positions
## back and the decoder adds it back. The filter never changes stream size.

import ../errors

type
  DeltaFilter* = object
    distance*: int
    isEncoder*: bool
    pos*: uint64
    history*: array[256, byte]

proc initDeltaFilter*(distance: int; isEncoder: bool): DeltaFilter =
  if distance < 1 or distance > 256:
    raise packitFormat("Delta filter distance must be in 1..256")
  result.distance = distance
  result.isEncoder = isEncoder
  result.pos = 0'u64
  # Nim zero-initializes the history array.

proc processDelta*(f: var DeltaFilter; data: openArray[byte]): seq[byte] =
  if data.len == 0:
    return @[]
  result = newSeq[byte](data.len)
  for i in 0 ..< data.len:
    let b = data[i]
    let histIdx = int((f.pos - uint64(f.distance)) and 0xFF'u64)
    let hist = f.history[histIdx]
    let orig = if f.isEncoder: b else: byte((uint16(b) + uint16(hist)) and 0xFF'u16)
    let outByte =
      if f.isEncoder: byte((uint16(b) - uint16(hist)) and 0xFF'u16)
      else: orig
    result[i] = outByte
    f.history[int(f.pos and 0xFF'u64)] = orig
    inc f.pos
