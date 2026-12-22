## LZMA sliding dictionary.
##
## The dictionary grows lazily up to the declared window size and switches
## to circular mode once it is full. Match copies handle overlap byte-by-byte
## and validate distances before emitting any output.

import ../errors

type
  LzmaDictionary* = object
    data*: seq[byte]
    maxCapacity*: uint32
    pos*: uint32          # next write index
    totalProduced*: uint64

proc initLzmaDictionary*(dictionarySize: uint32): LzmaDictionary =
  let cap = if dictionarySize == 0'u32: 1'u32 else: dictionarySize
  if uint64(cap) > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  result.maxCapacity = cap
  result.pos = 0'u32
  result.totalProduced = 0'u64
  result.data = @[]

proc reset*(d: var LzmaDictionary) =
  ## Reset dictionary history (LZMA2 dictionary reset).
  d.pos = 0'u32
  d.totalProduced = 0'u64
  if d.data.len > 0:
    d.data.setLen(0)

proc ensureLinear(d: var LzmaDictionary; need: uint64) =
  if uint64(d.data.len) >= need:
    return
  var target = uint64(d.data.len)
  if target == 0'u64:
    target = 4096'u64
  while target < need:
    target = min(uint64(d.maxCapacity), target * 2'u64)
  if target < need:
    target = need
  d.data.setLen(int(target))

proc available*(d: LzmaDictionary): uint32 {.inline.} =
  let n = min(d.totalProduced, uint64(d.maxCapacity))
  uint32(n)

proc putByte*(d: var LzmaDictionary; b: byte; output: var seq[byte]) =
  if d.totalProduced < uint64(d.maxCapacity):
    let idx = int(d.totalProduced)
    if idx >= d.data.len:
      d.ensureLinear(uint64(idx) + 1'u64)
    d.data[idx] = b
    d.pos = uint32(idx + 1)
    if d.pos == d.maxCapacity:
      d.pos = 0'u32
  else:
    d.data[int(d.pos)] = b
    inc d.pos
    if d.pos == d.maxCapacity:
      d.pos = 0'u32
  inc d.totalProduced
  output.add(b)

proc writeRaw*(d: var LzmaDictionary; data: openArray[byte]) =
  ## Append raw bytes to the dictionary history (no output copy).
  let n = data.len
  if n == 0:
    return
  var i = 0
  if d.totalProduced < uint64(d.maxCapacity):
    let room = uint64(d.maxCapacity) - d.totalProduced
    let linear = int(min(uint64(n), room))
    let start = int(d.totalProduced)
    if linear > 0:
      d.ensureLinear(uint64(start + linear))
      copyMem(addr d.data[start], unsafeAddr data[0], linear)
      d.totalProduced += uint64(linear)
      d.pos = uint32(start + linear)
      if d.pos == d.maxCapacity:
        d.pos = 0'u32
      i = linear
  while i < n:
    let room = int(d.maxCapacity - d.pos)
    let take = min(room, n - i)
    if take > 0:
      copyMem(addr d.data[int(d.pos)], unsafeAddr data[i], take)
      inc i, take
      d.pos += uint32(take)
      if d.pos == d.maxCapacity:
        d.pos = 0'u32
      d.totalProduced += uint64(take)

proc getByteAtDistance*(d: LzmaDictionary; distance: uint32): byte =
  ## Read the byte at 1-based ``distance`` (1 = most recent byte).
  let avail = uint64(d.available())
  if distance == 0'u32 or uint64(distance) > avail:
    raise packitCodec("Invalid LZMA match distance " & $distance &
      " (available " & $avail & ")")
  if d.totalProduced <= uint64(d.maxCapacity):
    result = d.data[int(d.totalProduced) - int(distance)]
  else:
    let cap = d.maxCapacity
    let idx =
      if d.pos >= distance: d.pos - distance
      else: cap - (distance - d.pos)
    result = d.data[int(idx)]

proc lastByte*(d: LzmaDictionary): byte {.inline.} =
  if d.totalProduced == 0'u64:
    0'u8
  else:
    d.getByteAtDistance(1'u32)

proc copyMatch*(d: var LzmaDictionary; distance, length: uint32;
                output: var seq[byte]) =
  ## Copy a match of ``length`` bytes at 1-based ``distance`` (overlap-safe).
  if length == 0'u32:
    return
  let avail = uint64(d.available())
  if distance == 0'u32 or uint64(distance) > avail:
    raise packitCodec("Invalid LZMA match distance " & $distance &
      " (available " & $avail & ")")
  # Ensure output capacity up front; the copy loop itself is byte-wise to
  # support overlapping matches (distance < length).
  let oldLen = output.len
  output.setLen(oldLen + int(length))
  var outPos = oldLen
  for _ in 0'u32 ..< length:
    let b = d.getByteAtDistance(distance)
    if d.totalProduced < uint64(d.maxCapacity):
      let idx = int(d.totalProduced)
      if idx >= d.data.len:
        d.ensureLinear(uint64(idx) + 1'u64)
      d.data[idx] = b
      d.pos = uint32(idx + 1)
      if d.pos == d.maxCapacity:
        d.pos = 0'u32
    else:
      d.data[int(d.pos)] = b
      inc d.pos
      if d.pos == d.maxCapacity:
        d.pos = 0'u32
    inc d.totalProduced
    output[outPos] = b
    inc outPos
