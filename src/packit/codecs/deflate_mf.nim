## Lempel-Ziv match finders for the own DEFLATE compressor.
##
## * `HtMatchfinder`: hash table with 2 entries per bucket, min match
##   length 4 (compression level 1).
## * `HcMatchfinder`: hash chains for length-4+ matches plus a
##   single-entry table for length-3 matches (levels 2..9).
##
## The designs (16-bit positions relative to a base that slides by the
## 32 KiB window, saturating rebase, last-bytes-first candidate check,
## hash multiplier) follow libdeflate's `hc_matchfinder.h`,
## `ht_matchfinder.h` and `matchfinder_common.h` (MIT license,
## Copyright 2016 Eric Biggers). This is an independent Nim
## implementation; no C code is linked.
##
## Memory safety: positions are only dereferenced after they were
## stored by this module for an input index < the current one and
## are within the 32 KiB window (`node > cutoff`). Table entries start
## at -32768 which is always <= cutoff, so they are never dereferenced.
## Every multi-byte load is covered by the caller's `maxLen` (>= 5
## where a 4-byte load at `inNext + 1` is made), so the hot paths run
## with runtime checks disabled.


const
  WindowSize* = 32768
  HtHashOrder = 15
  HtBucketSize = 2
  Hash3Order = 15
  Hash4Order = 16
  HtRequiredBytes* = 5
  InitVal = int16(-32768)

type
  Bytes* = ptr UncheckedArray[byte]
  PosTab = ptr UncheckedArray[int16]

  HtMatchfinder* = object
    ## Tables live inside the object (one base register in the hot loops).
    tab: array[(1 shl HtHashOrder) * HtBucketSize, int16]
    base*: int

  HcMatchfinder* = object
    ## h3, h4 and nx must stay contiguous and in this order (rebase).
    h3: array[1 shl Hash3Order, int16]
    h4: array[1 shl Hash4Order, int16]
    nx: array[WindowSize, int16]
    base*: int

{.push checks: off, boundChecks: off, overflowChecks: off, raises: [].}

when defined(gcc) or defined(clang):
  {.pragma: forceInline, inline, codegenDecl: "static inline __attribute__((always_inline)) $# $#$#".}
else:
  {.pragma: forceInline, inline.}

when defined(gcc) or defined(clang):
  proc ctz64(x: uint64): cint {.importc: "__builtin_ctzll", nodecl, noSideEffect, raises: [].}
  proc clz64(x: uint64): cint {.importc: "__builtin_clzll", nodecl, noSideEffect, raises: [].}
else:
  import std/bitops
  proc ctz64(x: uint64): cint {.inline, raises: [].} = cint(countTrailingZeroBits(x))
  proc clz64(x: uint64): cint {.inline, raises: [].} = cint(63 - fastLog2(x))

proc fastLog2Pos*(x: uint64): int {.inline, raises: [].} =
  ## Index of the highest set bit; x must be non-zero.
  63 - int(clz64(x))

proc builtinPrefetch(p: pointer; rw: cint = 0; locality: cint = 3)
  {.importc: "__builtin_prefetch", nodecl.}

template prefetchw(p: untyped) =
  builtinPrefetch(cast[pointer](addr p), 1, 3)

proc load32(p: Bytes; i: int): uint32 {.forceInline.} =
  copyMem(addr result, addr p[i], 4)

proc load64(p: Bytes; i: int): uint64 {.forceInline.} =
  copyMem(addr result, addr p[i], 8)

template lzHash(v: uint32; bits: int): int =
  int((v * 0x1E35A7BD'u32) shr uint32(32 - bits))

proc lzExtend*(p: Bytes; strIdx, matchIdx: int; startLen, maxLen: int): int {.forceInline.} =
  ## Length of the common prefix of `p[strIdx..]` and `p[matchIdx..]`,
  ## capped at `maxLen`, given that the first `startLen` bytes match.
  var len = startLen
  while len + 8 <= maxLen:
    let v = load64(p, matchIdx + len) xor load64(p, strIdx + len)
    if v != 0'u64:
      return len + (int(ctz64(v)) shr 3)
    len += 8
  while len < maxLen and p[matchIdx + len] == p[strIdx + len]:
    inc len
  len

proc rebase(t: PosTab; n: int) =
  ## Subtract the window size with saturation at -WindowSize. In 16-bit
  ## arithmetic: v >= 0 -> v - 32768 == v xor 0x8000, v < 0 -> 0x8000.
  let u = cast[ptr UncheckedArray[uint16]](t)
  for i in 0 ..< n:
    let v = u[i]
    let neg = uint16(0) - (v shr 15)
    u[i] = (v and not neg) xor 0x8000'u16

# ------------------------------------------------------------------
# Hash table match finder (level 1).
# ------------------------------------------------------------------

proc init*(mf: var HtMatchfinder) =
  for i in 0 ..< mf.tab.len:
    mf.tab[i] = InitVal
  mf.base = 0

proc htSlide(mf: var HtMatchfinder) {.inline.} =
  rebase(cast[PosTab](addr mf.tab[0]), mf.tab.len)
  mf.base += WindowSize

proc htLongestMatch*(mf: var HtMatchfinder; p: Bytes; inNext, maxLen, niceLen: int;
                     nextHash: var int; offsetRet: var int): int {.forceInline.} =
  ## Requires maxLen >= HtRequiredBytes. Returns 0 if there is no match.
  var bestLen = 0
  var bestMatch = inNext
  var curPos = inNext - mf.base
  if curPos == WindowSize:
    htSlide(mf)
    curPos = 0
  let base = mf.base
  let cutoff = curPos - WindowSize
  let hash = nextHash
  nextHash = lzHash(load32(p, inNext + 1), HtHashOrder)
  let seq4 = load32(p, inNext)
  let t = cast[PosTab](addr mf.tab[0])
  let b = hash * HtBucketSize
  prefetchw(t[nextHash * HtBucketSize])
  block search:
    var node = int(t[b])
    t[b] = int16(curPos)
    if node <= cutoff:
      break search
    var matchIdx = base + node
    let toInsert = node
    node = int(t[b + 1])
    t[b + 1] = int16(toInsert)
    if load32(p, matchIdx) == seq4:
      bestLen = lzExtend(p, inNext, matchIdx, 4, maxLen)
      bestMatch = matchIdx
      if node <= cutoff or bestLen >= niceLen:
        break search
      matchIdx = base + node
      if load32(p, matchIdx) == seq4 and
          load32(p, matchIdx + bestLen - 3) == load32(p, inNext + bestLen - 3):
        let len = lzExtend(p, inNext, matchIdx, 4, maxLen)
        if len > bestLen:
          bestLen = len
          bestMatch = matchIdx
    else:
      if node <= cutoff:
        break search
      matchIdx = base + node
      if load32(p, matchIdx) == seq4:
        bestLen = lzExtend(p, inNext, matchIdx, 4, maxLen)
        bestMatch = matchIdx
  offsetRet = inNext - bestMatch
  bestLen

proc htSkipBytes*(mf: var HtMatchfinder; p: Bytes; inNext, inEnd, count: int;
                  nextHash: var int) {.forceInline.} =
  if count + HtRequiredBytes > inEnd - inNext:
    return
  var curPos = inNext - mf.base
  if curPos + count - 1 >= WindowSize:
    htSlide(mf)
    curPos -= WindowSize
  var hash = nextHash
  var idx = inNext
  var remaining = count
  let t = cast[PosTab](addr mf.tab[0])
  while remaining > 0:
    let b = hash * HtBucketSize
    t[b + 1] = t[b]
    t[b] = int16(curPos)
    inc idx
    hash = lzHash(load32(p, idx), HtHashOrder)
    inc curPos
    dec remaining
  prefetchw(t[hash * HtBucketSize])
  nextHash = hash

# ------------------------------------------------------------------
# Hash chains match finder (levels 2..9).
# ------------------------------------------------------------------

proc init*(mf: var HcMatchfinder) =
  # nx entries are always written before they can be read for an
  # in-window node, so only the two hash tables need initialising.
  for i in 0 ..< mf.h3.len:
    mf.h3[i] = InitVal
  for i in 0 ..< mf.h4.len:
    mf.h4[i] = InitVal
  mf.base = 0

proc hcSlide(mf: var HcMatchfinder) {.inline.} =
  rebase(cast[PosTab](addr mf.h3[0]), mf.h3.len + mf.h4.len + mf.nx.len)
  mf.base += WindowSize

proc hcLongestMatch*(mf: var HcMatchfinder; p: Bytes; inNext: int;
                     bestLen0, maxLen, niceLen, maxDepth: int;
                     nextHashes: var array[2, int];
                     offsetRet: var int): int {.forceInline.} =
  ## Longest match longer than `bestLen0` (else returns `bestLen0` and
  ## `offsetRet` = 0). Requires 0 <= bestLen0 < niceLen <= maxLen.
  var depth = maxDepth
  var bestLen = bestLen0
  var bestMatch = inNext
  var curPos = inNext - mf.base
  if curPos == WindowSize:
    hcSlide(mf)
    curPos = 0
  let base = mf.base
  let cutoff = curPos - WindowSize
  let h3 = cast[PosTab](addr mf.h3[0])
  let h4 = cast[PosTab](addr mf.h4[0])
  let nx = cast[PosTab](addr mf.nx[0])
  block search:
    if unlikely(maxLen < 5):
      break search
    let hash3 = nextHashes[0]
    let hash4 = nextHashes[1]
    var node3 = int(h3[hash3])
    var node4 = int(h4[hash4])
    h3[hash3] = int16(curPos)
    h4[hash4] = int16(curPos)
    nx[curPos] = int16(node4)
    let nextSeq = load32(p, inNext + 1)
    nextHashes[0] = lzHash(nextSeq and 0xFFFFFF'u32, Hash3Order)
    nextHashes[1] = lzHash(nextSeq, Hash4Order)
    prefetchw(h3[nextHashes[0]])
    prefetchw(h4[nextHashes[1]])
    if bestLen < 4:
      if node3 <= cutoff:
        break search
      let seq4 = load32(p, inNext)
      if bestLen < 3:
        let m = base + node3
        if (load32(p, m) and 0xFFFFFF'u32) == (seq4 and 0xFFFFFF'u32):
          bestLen = 3
          bestMatch = m
      if node4 <= cutoff:
        break search
      var matchIdx = 0
      while true:
        matchIdx = base + node4
        if load32(p, matchIdx) == seq4:
          break
        node4 = int(nx[node4 and (WindowSize - 1)])
        dec depth
        if node4 <= cutoff or depth == 0:
          break search
      bestMatch = matchIdx
      bestLen = lzExtend(p, inNext, matchIdx, 4, maxLen)
      if bestLen >= niceLen:
        break search
      node4 = int(nx[node4 and (WindowSize - 1)])
      dec depth
      if node4 <= cutoff or depth == 0:
        break search
    else:
      if node4 <= cutoff or bestLen >= niceLen:
        break search
    # Matches of length >= 5.
    while true:
      var matchIdx = 0
      while true:
        matchIdx = base + node4
        if load32(p, matchIdx + bestLen - 3) == load32(p, inNext + bestLen - 3) and
            load32(p, matchIdx) == load32(p, inNext):
          break
        node4 = int(nx[node4 and (WindowSize - 1)])
        dec depth
        if node4 <= cutoff or depth == 0:
          break search
      let len = lzExtend(p, inNext, matchIdx, 4, maxLen)
      if len > bestLen:
        bestLen = len
        bestMatch = matchIdx
        if bestLen >= niceLen:
          break search
      node4 = int(nx[node4 and (WindowSize - 1)])
      dec depth
      if node4 <= cutoff or depth == 0:
        break search
  offsetRet = inNext - bestMatch
  bestLen

proc hcSkipBytes*(mf: var HcMatchfinder; p: Bytes; inNext, inEnd, count: int;
                  nextHashes: var array[2, int]) {.forceInline.} =
  ## Advance over `count` > 0 positions without searching.
  if count + 5 > inEnd - inNext:
    return
  var curPos = inNext - mf.base
  var hash3 = nextHashes[0]
  var hash4 = nextHashes[1]
  var idx = inNext
  var remaining = count
  while remaining > 0:
    if curPos == WindowSize:
      hcSlide(mf)
      curPos = 0
    mf.h3[hash3] = int16(curPos)
    mf.nx[curPos] = mf.h4[hash4]
    mf.h4[hash4] = int16(curPos)
    inc idx
    let s = load32(p, idx)
    hash3 = lzHash(s and 0xFFFFFF'u32, Hash3Order)
    hash4 = lzHash(s, Hash4Order)
    inc curPos
    dec remaining
  prefetchw(mf.h3[hash3])
  prefetchw(mf.h4[hash4])
  nextHashes[0] = hash3
  nextHashes[1] = hash4

{.pop.}
