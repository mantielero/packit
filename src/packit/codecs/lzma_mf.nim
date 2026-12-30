## LZMA BT4-style binary-tree match finder with a bounded history window.
##
## Positions are global stream offsets (int64). The ``ring`` holds bytes from
## completed chunks (indexed by ``pos and ringMask``); bytes of the chunk
## currently being encoded are read directly from the caller's input slice.
## ``left``/``right`` store, for each node position, the distance in bytes to
## its older lexicographic child (0 = no child), so tree links never need
## 64-bit positions and automatically expire when they leave the window.
##
## Short matches (length 2 and 3) are found through dedicated latest-position
## tables: an exact 16-bit table for pairs and a hashed table for triples.
## ``findMatches`` returns the Pareto frontier of matches as the minimum
## distance for every match length up to the best length, which is what the
## optimal parser consumes.

import std/bitops
import ../errors
import ./lzma_common

const
  LzmaHash2Bits* = 16
  LzmaHash2Size* = 1 shl LzmaHash2Bits
  LzmaHash3Bits* = 18
  LzmaHash3Size* = 1 shl LzmaHash3Bits

type
  MatchResult* = object
    length*: int
    distance*: uint32   # 1-based byte distance (0 when no match)

  LzmaMatchFinder* = object
    dictSize*: uint32
    windowSize*: uint32     # effective search window (<= dictSize)
    niceLen*: int           # tree comparison / shortcut length limit
    ringCap*: int
    ringMask*: int
    ring*: seq[byte]
    left*: seq[uint32]      # distance to smaller child (0 = none)
    right*: seq[uint32]     # distance to larger child (0 = none)
    prev*: seq[uint32]      # fast hash-chain link (level <= 1)
    fastMode*: bool
    head*: seq[int64]
    hash2*: seq[int64]
    hash3*: seq[int64]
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
  of 1: 16
  of 2: 24
  of 3: 32
  of 4: 32
  of 5: 40
  of 6: 48
  of 7: 64
  of 8: 96
  else: 128

proc niceLenForLevel(level: int): int =
  if level >= 4: 64
  elif level <= 1: 64
  else: 128

proc hashBitsForCap(cap: int): int =
  if cap >= 16 * 1024 * 1024: 22
  elif cap >= 8 * 1024 * 1024: 21
  elif cap >= 1024 * 1024: 18
  elif cap >= 64 * 1024: 16
  elif cap >= 4096: 14
  else: 12

proc matchFinderEstimate(cap: int; fastMode: bool): uint64 =
  let hashBits = hashBitsForCap(cap)
  let headCount = 1'u64 shl hashBits
  let perCap = if fastMode: 5'u64 else: 9'u64
  uint64(cap) * perCap + headCount * 8'u64 +
    uint64(LzmaHash2Size + LzmaHash3Size) * 8'u64 + 64'u64 * 1024'u64

proc initLzmaMatchFinder*(dictSize: uint32; level: int;
                          maxMemoryUsage: uint64): LzmaMatchFinder =
  if dictSize == 0'u32:
    raise packitFormat("LZMA dictionary size cannot be zero")
  if uint64(dictSize) > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  let requestedCap64 = nextPowerOfTwo(uint64(dictSize))
  if requestedCap64 > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  let requestedCap = int(requestedCap64)
  let minCap = min(requestedCap, 4096)
  let fastMode = level <= 1

  var cap = requestedCap
  if maxMemoryUsage > 0'u64:
    while cap > minCap and matchFinderEstimate(cap, fastMode) > maxMemoryUsage:
      cap = max(minCap, cap div 2)
    let estimate = matchFinderEstimate(cap, fastMode)
    if estimate > maxMemoryUsage:
      raise packitLimit("LZMA encoder memory estimate (" & $estimate &
        " bytes) exceeds maxMemoryUsage (" & $maxMemoryUsage & " bytes)")

  let hashBits = hashBitsForCap(cap)
  let headCount = 1'u64 shl hashBits
  let window = min(uint64(dictSize), uint64(cap - 1))
  result.dictSize = dictSize
  result.windowSize = uint32(window)
  result.niceLen = niceLenForLevel(level)
  result.ringCap = cap
  result.ringMask = cap - 1
  result.hashBits = hashBits
  result.maxChain = chainDepthForLevel(level)
  result.fastMode = fastMode
  result.ring = newSeq[byte](cap)
  if fastMode:
    result.prev = newSeq[uint32](cap)
  else:
    result.left = newSeq[uint32](cap)
    result.right = newSeq[uint32](cap)
  result.head = newSeq[int64](int(headCount))
  result.hash2 = newSeq[int64](LzmaHash2Size)
  result.hash3 = newSeq[int64](LzmaHash3Size)
  # Tables store global position + 1 so a zeroed sequence means "empty".
  result.chunkStart = 0'i64
  result.nextInsert = 0

proc hash4At(input: openArray[byte]; li: int; hashBits: int): int {.inline.} =
  let v = uint32(input[li]) or (uint32(input[li + 1]) shl 8) or
          (uint32(input[li + 2]) shl 16) or (uint32(input[li + 3]) shl 24)
  int((v * 2654435761'u32) shr (32 - hashBits))

proc hash3At(input: openArray[byte]; li: int): int {.inline.} =
  let v = uint32(input[li]) or (uint32(input[li + 1]) shl 8) or
          (uint32(input[li + 2]) shl 16)
  int((v * 2654435761'u32) shr (32 - LzmaHash3Bits))

proc hash2At(input: openArray[byte]; li: int): int {.inline.} =
  int(input[li]) or (int(input[li + 1]) shl 8)

proc byteAtGlobal*(mf: LzmaMatchFinder; input: openArray[byte];
                   pos: int64): byte {.inline.} =
  if pos >= mf.chunkStart:
    let idx = int(pos - mf.chunkStart)
    if idx < 0 or idx >= input.len:
      raise packitCodec("LZMA history position outside input")
    input[idx]
  else:
    mf.ring[int(pos and int64(mf.ringMask))]

{.push checks: off.}

proc plusPtr(p: ptr UncheckedArray[byte]; off: int): ptr UncheckedArray[byte]
             {.inline.} =
  cast[ptr UncheckedArray[byte]](addr p[off])

proc commonPrefixN(a, b: ptr UncheckedArray[byte]; maxLen: int): int
                   {.inline.} =
  ## Common prefix of two validated byte ranges up to ``maxLen`` bytes.
  ## Alignment-safe word loads with a single bit-scan on the first differing
  ## word, followed by a bounded byte tail for the final < 8 bytes.
  if maxLen <= 0:
    return 0
  var l = 0
  while l + 8 <= maxLen:
    var wa, wb: uint64
    copyMem(addr wa, addr a[l], 8)
    copyMem(addr wb, addr b[l], 8)
    let diff = wa xor wb
    if diff != 0'u64:
      when cpuEndian == littleEndian:
        return l + (lzmaCtz64(diff) shr 3)
      else:
        var n = 0
        while n < 8 and ((diff shr (56 - n * 8)) and 0xFF'u64) == 0'u64:
          inc n
        return l + n
    l += 8
  if l < maxLen:
    if maxLen >= 8:
      # The last 8 bytes are already in bounds and bytes before ``l`` are
      # known equal, so an overlapping load finds the first differing byte
      # in [l, maxLen) without a byte loop.
      let base = maxLen - 8
      var wa, wb: uint64
      copyMem(addr wa, addr a[base], 8)
      copyMem(addr wb, addr b[base], 8)
      let diff = wa xor wb
      if diff == 0'u64:
        return maxLen
      when cpuEndian == littleEndian:
        return base + (lzmaCtz64(diff) shr 3)
      else:
        var n = 0
        while n < 8 and ((diff shr (56 - n * 8)) and 0xFF'u64) == 0'u64:
          inc n
        return base + n
    while l < maxLen and a[l] == b[l]:
      inc l
  l

proc matchLenFrom(mf: LzmaMatchFinder;
                  inputPtr, ringPtr: ptr UncheckedArray[byte];
                  li: int; cand: int64; startLen, maxLen: int): int {.inline.} =
  ## Compare ``input[li..]`` with global history at ``cand`` starting after
  ## ``startLen`` already-proven equal bytes, up to ``maxLen``.
  ##
  ## Safety: ``cand`` is validated by the caller to lie in the current window
  ## (``0 <= cand < chunkStart + li`` and ``cur - cand <= windowSize <
  ## ringCap``), ``li + maxLen <= input.len`` and ``startLen <= maxLen``.
  ## Thus bytes at/after ``chunkStart`` map to input offsets inside
  ## ``[0, input.len)``, and older bytes map to ring slots still holding that
  ## global position because its distance is below ``ringCap``.
  if startLen >= maxLen:
    return maxLen
  if cand >= mf.chunkStart:
    let candIdx = int(cand - mf.chunkStart)
    let n = commonPrefixN(plusPtr(inputPtr, candIdx + startLen),
                          plusPtr(inputPtr, li + startLen),
                          maxLen - startLen)
    return startLen + n
  var l = startLen
  while l < maxLen:
    let gp = cand + int64(l)
    if gp >= mf.chunkStart:
      let inIdx = int(gp - mf.chunkStart)
      l += commonPrefixN(plusPtr(inputPtr, inIdx),
                         plusPtr(inputPtr, li + l), maxLen - l)
      return l
    let ringPos = int(gp and int64(mf.ringMask))
    let toChunk = int(mf.chunkStart - gp)
    let toRingEnd = mf.ringCap - ringPos
    let avail = min(maxLen - l, min(toChunk, toRingEnd))
    let n = commonPrefixN(plusPtr(ringPtr, ringPos),
                          plusPtr(inputPtr, li + l), avail)
    l += n
    if n < avail:
      return l
  l

proc readGlobalByte(inputPtr, ringPtr: ptr UncheckedArray[byte];
                    chunkStart: int64; ringMask: int;
                    gp: int64): byte {.inline.} =
  ## Safety: caller proved ``gp >= 0``; bytes at/after chunkStart are in the
  ## current input range and older bytes are within the ring window.
  if gp >= chunkStart:
    inputPtr[int(gp - chunkStart)]
  else:
    ringPtr[int(gp and int64(ringMask))]

proc load16LE(p: ptr UncheckedArray[byte]; li: int): uint32 {.inline.} =
  ## Safety: all callers prove at least two readable bytes at ``p[li..]``.
  when cpuEndian == littleEndian:
    var v: uint16
    copyMem(addr v, addr p[li], 2)
    uint32(v)
  else:
    uint32(p[li]) or (uint32(p[li + 1]) shl 8)

proc load32LE(p: ptr UncheckedArray[byte]; li: int): uint32 {.inline.} =
  ## Safety: all callers prove at least four readable bytes at ``p[li..]``.
  when cpuEndian == littleEndian:
    var v: uint32
    copyMem(addr v, addr p[li], 4)
    v
  else:
    uint32(p[li]) or (uint32(p[li + 1]) shl 8) or
      (uint32(p[li + 2]) shl 16) or (uint32(p[li + 3]) shl 24)

proc hash2Ptr(p: ptr UncheckedArray[byte]; li: int): int {.inline.} =
  ## Safety: called only with ``li + 2 <= inputLen``.
  int(load16LE(p, li))

proc hash3Ptr(p: ptr UncheckedArray[byte]; li: int): int {.inline.} =
  ## Safety: called only with ``li + 3 <= inputLen``.
  let v = load16LE(p, li) or (uint32(p[li + 2]) shl 16)
  int((v * 2654435761'u32) shr (32 - LzmaHash3Bits))

proc hash4Ptr(p: ptr UncheckedArray[byte]; li, hashBits: int): int {.inline.} =
  ## Safety: called only with ``li + 4 <= inputLen``.
  let v = load32LE(p, li)
  int((v * 2654435761'u32) shr (32 - hashBits))

proc setLink(mf: var LzmaMatchFinder; parentPos: int64; slot: int;
             isRight: bool; childPos: int64) {.inline.} =
  ## Store ``childPos`` as a child of the node at ``parentPos``/``slot``.
  ## Safety: ``slot`` is a masked ring slot (0 <= slot < ringCap). Children
  ## outside the bounded window are dropped (0) so links are never stale.
  var d = 0'u32
  if childPos >= 0'i64:
    let delta = parentPos - childPos
    if delta > 0'i64 and delta <= int64(mf.windowSize):
      d = uint32(delta)
  if isRight:
    mf.right[slot] = d
  else:
    mf.left[slot] = d

proc setLinkKnown(mf: var LzmaMatchFinder; parentPos: int64; slot: int;
                  isRight: bool; childPos: int64) {.inline.} =
  ## Store a child link whose distance is known to be in (0, windowSize].
  ## Safety: callers only use this for a parent newer than ``childPos`` and
  ## ``parentPos - childPos <= windowSize`` (validated candidates); the slot
  ## is a masked ring index inside ``left``/``right``.
  let d = uint32(parentPos - childPos)
  if isRight:
    mf.right[slot] = d
  else:
    mf.left[slot] = d

proc btProcess(mf: var LzmaMatchFinder; input: openArray[byte];
               li: int; maxLenLimit: int; collect: bool;
               distPtr: ptr UncheckedArray[uint32]): int =
  ## BT4-style search and insertion of local position ``li``. When
  ## ``collect`` is true, fills ``distPtr[2..result]`` with the minimum
  ## 1-based distance for every match length up to the result.
  ##
  ## Unchecked section safety: ``li`` is validated by callers (0 <= li <
  ## input.len), ``maxLen`` is capped to input.len - li and 273 (inside the
  ## 274-entry distForLen output), hash indices are shifts bounded by the
  ## allocated power-of-two tables, tree nodes are masked ring slots, and
  ## every candidate position is validated against
  ## ``[cur - windowSize, cur)`` before any byte access. Child links store
  ## positive distances <= windowSize < ringCap, so following a link always
  ## reaches an older non-negative global position inside the ring window.
  let inputLen = input.len
  if li < 0 or li >= inputLen:
    return 0
  let remaining = inputLen - li
  let treeLimit = min(mf.niceLen, remaining)
  let fullMax = min(maxLenLimit, min(LzmaMatchMaxLen, remaining))
  let inputPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let ringPtr = cast[ptr UncheckedArray[byte]](addr mf.ring[0])
  let cur = mf.chunkStart + int64(li)
  let slotCur = int(cur and int64(mf.ringMask))
  let windowSize = int64(mf.windowSize)
  let windowStart = cur - windowSize

  mf.left[slotCur] = 0'u32
  mf.right[slotCur] = 0'u32

  var covered = 0
  if collect and fullMax >= 2:
    let h2 = hash2Ptr(inputPtr, li)
    let cand2Raw = mf.hash2[h2]
    let cand2 = cand2Raw - 1'i64
    if cand2Raw > 0'i64 and cand2 < cur and cur - cand2 <= windowSize:
      let l = mf.matchLenFrom(inputPtr, ringPtr, li, cand2, 2, fullMax)
      if l >= 2:
        let d = uint32(cur - cand2)
        for k in 2 .. l:
          distPtr[k] = d
        covered = l

  if collect and covered < fullMax and remaining >= 3:
    let h3 = hash3Ptr(inputPtr, li)
    let cand3Raw = mf.hash3[h3]
    let cand3 = cand3Raw - 1'i64
    if cand3Raw > 0'i64 and cand3 < cur and cur - cand3 <= windowSize:
      let l = mf.matchLenFrom(inputPtr, ringPtr, li, cand3, 0, fullMax)
      if l > covered and l >= 3:
        let d = uint32(cur - cand3)
        for k in max(2, covered + 1) .. l:
          distPtr[k] = d
        covered = l

  if remaining >= 2:
    mf.hash2[hash2Ptr(inputPtr, li)] = cur + 1'i64
  if remaining >= 3:
    mf.hash3[hash3Ptr(inputPtr, li)] = cur + 1'i64

  var treeDone = false
  if remaining >= 4 and mf.niceLen >= 4:
    let h = hash4Ptr(inputPtr, li, mf.hashBits)
    var cand = mf.head[h] - 1'i64
    mf.head[h] = cur + 1'i64

    var smallParent = cur
    var smallSlot = slotCur
    var smallRight = false
    var largeParent = cur
    var largeSlot = slotCur
    var largeRight = true
    var lenSmall = 0
    var lenLarge = 0
    var steps = 0

    let minCand = max(0'i64, windowStart)
    while cand >= minCand and cand < cur and steps < mf.maxChain:
      let dist64 = cur - cand
      let cSlot = int(cand and int64(mf.ringMask))
      let startLen = if lenSmall < lenLarge: lenSmall else: lenLarge
      var mlen = mf.matchLenFrom(inputPtr, ringPtr, li, cand, startLen,
                                 treeLimit)
      if collect and mlen > covered:
        let upto = min(mlen, fullMax)
        if upto > covered:
          let d = uint32(dist64)
          for k in covered + 1 .. upto:
            distPtr[k] = d
          covered = upto
      if mlen == treeLimit:
        let oldLeftD = mf.left[cSlot]
        let oldRightD = mf.right[cSlot]
        let oldLeftPos =
          if oldLeftD == 0'u32: -1'i64 else: cand - int64(oldLeftD)
        let oldRightPos =
          if oldRightD == 0'u32: -1'i64 else: cand - int64(oldRightD)
        mf.setLink(smallParent, smallSlot, smallRight, oldLeftPos)
        mf.setLink(largeParent, largeSlot, largeRight, oldRightPos)
        if collect and covered == treeLimit and fullMax > treeLimit:
          let ext = mf.matchLenFrom(inputPtr, ringPtr, li, cand, treeLimit,
                                    fullMax)
          if ext > treeLimit:
            let d = uint32(dist64)
            for k in treeLimit + 1 .. ext:
              distPtr[k] = d
            covered = ext
        treeDone = true
        break
      let curByte = inputPtr[li + mlen]
      let candByte = readGlobalByte(inputPtr, ringPtr, mf.chunkStart,
                                    mf.ringMask, cand + int64(mlen))
      if curByte < candByte:
        mf.setLinkKnown(largeParent, largeSlot, largeRight, cand)
        let d = mf.left[cSlot]
        largeParent = cand
        largeSlot = cSlot
        largeRight = false
        lenLarge = mlen
        cand = if d == 0'u32: -1'i64 else: cand - int64(d)
      else:
        mf.setLinkKnown(smallParent, smallSlot, smallRight, cand)
        let d = mf.right[cSlot]
        smallParent = cand
        smallSlot = cSlot
        smallRight = true
        lenSmall = mlen
        cand = if d == 0'u32: -1'i64 else: cand - int64(d)
      inc steps

    if not treeDone:
      mf.setLink(smallParent, smallSlot, smallRight, -1'i64)
      mf.setLink(largeParent, largeSlot, largeRight, -1'i64)

  if collect:
    result = covered
  else:
    result = 0

proc hcProcess(mf: var LzmaMatchFinder; input: openArray[byte];
               li: int; maxLenLimit: int; collect: bool;
               distPtr: ptr UncheckedArray[uint32]): int =
  ## Hash-chain (HC4) search and O(1) insertion used by the fast parser.
  ## Safety mirrors ``btProcess``: positions, offsets, hash indices and
  ## chain links are validated/bounded before memory access; all candidate
  ## positions lie in the bounded window and ring slots are masked.
  let inputLen = input.len
  if li < 0 or li >= inputLen:
    return 0
  let remaining = inputLen - li
  let treeLimit = min(mf.niceLen, remaining)
  let fullMax = min(maxLenLimit, min(LzmaMatchMaxLen, remaining))
  let inputPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let ringPtr = cast[ptr UncheckedArray[byte]](addr mf.ring[0])
  let cur = mf.chunkStart + int64(li)
  let slotCur = int(cur and int64(mf.ringMask))
  let windowSize = int64(mf.windowSize)
  let windowStart = cur - windowSize

  var covered = 0
  if collect and fullMax >= 2:
    let h2 = hash2Ptr(inputPtr, li)
    let cand2Raw = mf.hash2[h2]
    let cand2 = cand2Raw - 1'i64
    if cand2Raw > 0'i64 and cand2 < cur and cur - cand2 <= windowSize:
      let l = mf.matchLenFrom(inputPtr, ringPtr, li, cand2, 2, fullMax)
      if l >= 2:
        let d = uint32(cur - cand2)
        for k in 2 .. l:
          distPtr[k] = d
        covered = l

  if collect and covered < fullMax and remaining >= 3:
    let h3 = hash3Ptr(inputPtr, li)
    let cand3Raw = mf.hash3[h3]
    let cand3 = cand3Raw - 1'i64
    if cand3Raw > 0'i64 and cand3 < cur and cur - cand3 <= windowSize:
      let l = mf.matchLenFrom(inputPtr, ringPtr, li, cand3, 0, fullMax)
      if l > covered and l >= 3:
        let d = uint32(cur - cand3)
        for k in max(2, covered + 1) .. l:
          distPtr[k] = d
        covered = l

  if remaining >= 2:
    mf.hash2[hash2Ptr(inputPtr, li)] = cur + 1'i64
  if remaining >= 3:
    mf.hash3[hash3Ptr(inputPtr, li)] = cur + 1'i64

  if remaining >= 4 and mf.niceLen >= 4:
    let h = hash4Ptr(inputPtr, li, mf.hashBits)
    let headRaw = mf.head[h]
    var cand = headRaw - 1'i64
    mf.head[h] = cur + 1'i64
    var oldDelta = 0'u32
    if headRaw > 0'i64 and cand < cur and cur - cand <= windowSize:
      oldDelta = uint32(cur - cand)
    mf.prev[slotCur] = oldDelta

    if collect and headRaw > 0'i64:
      var steps = 0
      let minCand = max(0'i64, windowStart)
      while cand >= minCand and cand < cur and steps < mf.maxChain:
        let dist64 = cur - cand
        let mlen = mf.matchLenFrom(inputPtr, ringPtr, li, cand, 0, treeLimit)
        if mlen > covered:
          let upto = min(mlen, fullMax)
          if upto > covered:
            let d = uint32(dist64)
            for k in covered + 1 .. upto:
              distPtr[k] = d
            covered = upto
        if mlen == treeLimit:
          if covered == treeLimit and fullMax > treeLimit:
            let ext = mf.matchLenFrom(inputPtr, ringPtr, li, cand, treeLimit,
                                      fullMax)
            if ext > treeLimit:
              let d = uint32(dist64)
              for k in treeLimit + 1 .. ext:
                distPtr[k] = d
              covered = ext
          break
        let cSlot = int(cand and int64(mf.ringMask))
        let d = mf.prev[cSlot]
        if d == 0'u32:
          break
        cand -= int64(d)
        inc steps

  if collect:
    result = covered
  else:
    result = 0

proc matchLengthAt*(mf: LzmaMatchFinder; inputPtr, ringPtr: ptr UncheckedArray[byte];
                    inputLen, li: int; distance: uint64; maxLen: int): int
                    {.inline.} =
  ## Internal unchecked match length for a validated repeat distance.
  let globalPos = mf.chunkStart + int64(li)
  if distance == 0'u64 or distance > uint64(globalPos) or
      distance > uint64(mf.windowSize):
    return 0
  let cap = min(maxLen, min(LzmaMatchMaxLen, inputLen - li))
  if cap <= 0:
    return 0
  mf.matchLenFrom(inputPtr, ringPtr, li, globalPos - int64(distance), 0, cap)

{.pop.}

proc matchLengthAt*(mf: LzmaMatchFinder; input: openArray[byte];
                    li: int; distance: uint64; maxLen: int): int =
  ## Length of the match at ``li`` against ``li - distance`` (validated by
  ## the caller against the dictionary window and produced bytes).
  if li < 0 or li >= input.len:
    return 0
  let inputPtr = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  let ringPtr = cast[ptr UncheckedArray[byte]](addr mf.ring[0])
  mf.matchLengthAt(inputPtr, ringPtr, input.len, li, distance, maxLen)

proc ensureInserted*(mf: var LzmaMatchFinder; input: openArray[byte];
                     upto: int)

proc findMatches*(mf: var LzmaMatchFinder; input: openArray[byte];
                  li: int; maxLenLimit: int;
                  distForLen: var array[LzmaMatchMaxLen + 1, uint32]): int =
  ## Find matches at local offset ``li`` and insert that position.
  ## ``distForLen[l]`` is filled with the minimum 1-based distance of a match
  ## of length at least ``l`` for every 2 <= l <= result. Returns the best
  ## match length (0 when no match of length >= 2 exists).
  mf.ensureInserted(input, li)
  if li < 0 or li >= input.len:
    return 0
  if li + 2 > input.len:
    mf.nextInsert = li + 1
    return 0
  let maxLen = min(maxLenLimit, min(LzmaMatchMaxLen, input.len - li))
  if maxLen < 2:
    # Still insert the position for future chunks/positions.
    let nilPtr = cast[ptr UncheckedArray[uint32]](nil)
    if mf.fastMode:
      discard mf.hcProcess(input, li, LzmaMatchMaxLen, false, nilPtr)
    else:
      discard mf.btProcess(input, li, LzmaMatchMaxLen, false, nilPtr)
    mf.nextInsert = li + 1
    return 0
  let distPtr = cast[ptr UncheckedArray[uint32]](addr distForLen[0])
  if mf.fastMode:
    result = mf.hcProcess(input, li, maxLen, true, distPtr)
  else:
    result = mf.btProcess(input, li, maxLen, true, distPtr)
  mf.nextInsert = li + 1

proc insertPosition(mf: var LzmaMatchFinder; input: openArray[byte];
                    li: int) =
  if li < 0 or li >= input.len:
    return
  if li + 2 > input.len:
    return
  let nilPtr = cast[ptr UncheckedArray[uint32]](nil)
  if mf.fastMode:
    discard mf.hcProcess(input, li, LzmaMatchMaxLen, false, nilPtr)
  else:
    discard mf.btProcess(input, li, LzmaMatchMaxLen, false, nilPtr)

proc ensureInserted*(mf: var LzmaMatchFinder; input: openArray[byte];
                     upto: int) =
  ## Insert every position in [nextInsert, upto) into the hash tables/tree.
  if upto > input.len:
    raise packitCodec("LZMA match finder insertion out of range")
  while mf.nextInsert < upto:
    let p = mf.nextInsert
    insertPosition(mf, input, p)
    inc mf.nextInsert

proc findAndInsert*(mf: var LzmaMatchFinder; input: openArray[byte];
                    li: int): MatchResult =
  ## Compatibility helper returning only the longest match.
  var distForLen: array[LzmaMatchMaxLen + 1, uint32]
  let l = mf.findMatches(input, li, LzmaMatchMaxLen, distForLen)
  result.length = l
  if l >= 2:
    result.distance = distForLen[l]
  else:
    result.distance = 0'u32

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
