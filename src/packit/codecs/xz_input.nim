## Sequential byte source used by the XZ decoder.
##
## Supports both an in-memory openArray (zero-copy) and a std/streams Stream
## (bounded internal read buffer). ``consumed`` counts logical bytes actually
## returned to the caller, not bytes read ahead into the stream buffer.

import std/streams
import ../errors

type
  XzByteSource* = ref object
    # Memory mode
    memPtr: ptr UncheckedArray[byte]
    memLen: int
    memPos: int
    # Stream mode
    stream: Stream
    buf: array[64 * 1024, byte]
    bufPos: int
    bufLen: int
    eofFlag: bool
    # Common counters / diagnostics
    consumed*: uint64
    label*: string

proc initMemSource*(data: openArray[byte];
                    label: string = "XZ"): XzByteSource =
  new(result)
  result.label = label
  result.memLen = data.len
  result.memPos = 0
  result.consumed = 0'u64
  if data.len > 0:
    result.memPtr = cast[ptr UncheckedArray[byte]](unsafeAddr data[0])

proc initStreamSource*(s: Stream; label: string = "XZ"): XzByteSource =
  if s.isNil:
    raise packitIO("Input stream is nil")
  new(result)
  result.label = label
  result.stream = s
  result.consumed = 0'u64

proc fill(s: XzByteSource): bool =
  if s.eofFlag:
    return false
  let n = s.stream.readData(addr s.buf[0], s.buf.len)
  if n <= 0:
    s.eofFlag = true
    return false
  s.bufPos = 0
  s.bufLen = n
  true

proc peekByte*(s: XzByteSource): int =
  ## Return the next byte without consuming it, or -1 at EOF.
  if s.stream.isNil:
    if s.memPos >= s.memLen:
      return -1
    return int(s.memPtr[s.memPos])
  if s.bufPos >= s.bufLen:
    if not s.fill():
      return -1
  int(s.buf[s.bufPos])

proc atEnd*(s: XzByteSource): bool =
  s.peekByte() < 0

proc readByte*(s: XzByteSource): byte =
  if s.stream.isNil:
    if s.memPos >= s.memLen:
      raise packitFormat("Unexpected end of " & s.label & " data")
    result = s.memPtr[s.memPos]
    inc s.memPos
    inc s.consumed
    return
  if s.bufPos >= s.bufLen:
    if not s.fill():
      raise packitFormat("Unexpected end of " & s.label & " stream")
  result = s.buf[s.bufPos]
  inc s.bufPos
  inc s.consumed

proc readExact*(s: XzByteSource; n: int): seq[byte] =
  if n < 0:
    raise packitFormat("Negative " & s.label & " read size")
  if n == 0:
    return @[]
  result = newSeq[byte](n)
  if s.stream.isNil:
    if n > s.memLen - s.memPos:
      raise packitFormat("Unexpected end of " & s.label & " data")
    copyMem(addr result[0], addr s.memPtr[s.memPos], n)
    inc s.memPos, n
    s.consumed += uint64(n)
    return
  var done = 0
  while done < n:
    if s.bufPos >= s.bufLen:
      if not s.fill():
        raise packitFormat("Unexpected end of " & s.label & " stream")
    let take = min(n - done, s.bufLen - s.bufPos)
    copyMem(addr result[done], addr s.buf[s.bufPos], take)
    inc s.bufPos, take
    inc done, take
  s.consumed += uint64(n)
