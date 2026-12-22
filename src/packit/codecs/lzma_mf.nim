## LZMA hash-chain match finder with a bounded circular history window.
##
## Positions are global stream offsets (int64). The ``ring`` holds bytes from
## completed chunks (indexed by ``pos and ringMask``); bytes of the chunk
## currently being encoded are read directly from the caller's input slice.
## ``prevDist`` stores the distance to the previous position with the same
## hash, allowing chain traversal inside the dictionary window.

import ../errors

type
  MatchResult* = object
    length*: int
    distance*: uint32   # 1-based byte distance (0 when no match)

  LzmaMatchFinder* = object
    dictSize*: uint32
    ringCap*: int
    ringMask*: int
    ring*: seq[byte]
    head*: seq[int64]
    prevDist*: seq[uint32]
    hashBits*: int
    maxChain*: int
    # Context valid while processing the current input slice.
    chunkStart*: int64
    nextInsert*: int

proc nextPowerOfTwo(n: uint64): uint64 =
  result = 1'u64
  while result < n:
    if result > high(uint64) shr 1:
      raise packitLimit("LZMA dictionary size is too large")
    result = result shl 1

proc chainDepthForLevel(level: int): int =
  case level
  of 0: 0
  of 1: 4
  of 2: 8
  of 3: 16
  of 4: 24
  of 5: 32
  of 6: 48
  of 7: 64
  of 8: 96
  else: 128

proc hashBitsForDict(dictSize: uint32): int =
  if dictSize >= 16'u32 * 1024'u32 * 1024'u32: 20
  elif dictSize >= 1024'u32 * 1024'u32: 18
  else: 14

proc initLzmaMatchFinder*(dictSize: uint32; level: int;
                          maxMemoryUsage: uint64): LzmaMatchFinder =
  if dictSize == 0'u32:
    raise packitFormat("LZMA dictionary size cannot be zero")
  if uint64(dictSize) > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  let cap64 = nextPowerOfTwo(uint64(dictSize))
  if cap64 > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  let hashBits = hashBitsForDict(dictSize)
  let headCount = 1'u64 shl hashBits
  let estimate = cap64 + cap64 * 4'u64 + headCount * 8'u64 + 64'u64 * 1024'u64
  if maxMemoryUsage > 0'u64 and estimate > maxMemoryUsage:
    raise packitLimit("LZMA encoder memory estimate (" & $estimate &
      " bytes) exceeds maxMemoryUsage (" & $maxMemoryUsage & " bytes)")
  result.dictSize = dictSize
  result.ringCap = int(cap64)
  result.ringMask = result.ringCap - 1
  result.hashBits = hashBits
  result.maxChain = chainDepthForLevel(level)
  result.ring = newSeq[byte](result.ringCap)
  result.prevDist = newSeq[uint32](result.ringCap)
  result.head = newSeq[int64](int(headCount))
  for i in 0 ..< result.head.len:
    result.head[i] = -1'i64
  result.chunkStart = 0'i64
  result.nextInsert = 0

proc hashAt(input: openArray[byte]; li: int; hashBits: int): int {.inline.} =
  let v = uint32(input[li]) or (uint32(input[li + 1]) shl 8) or
          (uint32(input[li + 2]) shl 16) or (uint32(input[li + 3]) shl 24)
  int((v * 2654435761'u32) shr (32 - hashBits))

proc byteAtGlobal*(mf: LzmaMatchFinder; input: openArray[byte];
                   pos: int64): byte {.inline.} =
  if pos >= mf.chunkStart:
    let idx = int(pos - mf.chunkStart)
    if idx < 0 or idx >= input.len:
      raise packitCodec("LZMA history position outside input")
    input[idx]
  else:
    mf.ring[int(pos and int64(mf.ringMask))]

proc insertPosition(mf: var LzmaMatchFinder; input: openArray[byte];
                    li: int) =
  if li < 0 or li + 4 > input.len:
    return
  let h = hashAt(input, li, mf.hashBits)
  let cur = mf.chunkStart + int64(li)
  let prev = mf.head[h]
  if prev >= 0'i64 and cur > prev and cur - prev <= int64(mf.dictSize):
    mf.prevDist[int(cur and int64(mf.ringMask))] = uint32(cur - prev)
  else:
    mf.prevDist[int(cur and int64(mf.ringMask))] = 0'u32
  mf.head[h] = cur

proc ensureInserted*(mf: var LzmaMatchFinder; input: openArray[byte];
                     upto: int) =
  ## Insert every position in [nextInsert, upto) into the hash chains.
  if upto > input.len:
    raise packitCodec("LZMA match finder insertion out of range")
  while mf.nextInsert < upto:
    let p = mf.nextInsert
    insertPosition(mf, input, p)
    inc mf.nextInsert

proc findAndInsert*(mf: var LzmaMatchFinder; input: openArray[byte];
                    li: int): MatchResult =
  ## Search for the longest match at local offset ``li`` and insert that
  ## position into the hash chains. Positions skipped by previous matches
  ## are inserted lazily before the search.
  mf.ensureInserted(input, li)
  if li < 0 or li >= input.len:
    return
  if li + 4 > input.len:
    mf.nextInsert = li + 1
    return

  let h = hashAt(input, li, mf.hashBits)
  let cur = mf.chunkStart + int64(li)
  let maxLen = min(273, input.len - li)
  let windowStart = cur - int64(mf.dictSize)
  var cand = mf.head[h]
  var steps = 0
  var bestLen = 0
  var bestDist = 0'u32

  while cand >= 0'i64 and cand >= windowStart and steps < mf.maxChain:
    let dist64 = cur - cand
    if dist64 <= 0'i64 or dist64 > int64(mf.dictSize):
      break
    var l = 0
    while l < maxLen and
        mf.byteAtGlobal(input, cand + int64(l)) == input[li + l]:
      inc l
    if l >= 2 and (l > bestLen or
        (l == bestLen and uint32(dist64) < bestDist)):
      bestLen = l
      bestDist = uint32(dist64)
      if l == maxLen:
        break
    let d = mf.prevDist[int(cand and int64(mf.ringMask))]
    if d == 0'u32:
      break
    cand = cand - int64(d)
    inc steps

  # Insert the current position after searching so the chain starts older.
  insertPosition(mf, input, li)
  mf.nextInsert = li + 1
  result.length = bestLen
  result.distance = bestDist

proc beginChunk*(mf: var LzmaMatchFinder; startPos: int64) =
  mf.chunkStart = startPos
  mf.nextInsert = 0

proc finishChunk*(mf: var LzmaMatchFinder; input: openArray[byte]) =
  ## Insert remaining positions and copy the tail of the chunk into the ring.
  mf.ensureInserted(input, input.len)
  if input.len > 0:
    let startIdx = max(0, input.len - mf.ringCap)
    for j in startIdx ..< input.len:
      let pos = mf.chunkStart + int64(j)
      mf.ring[int(pos and int64(mf.ringMask))] = input[j]
  mf.nextInsert = 0
