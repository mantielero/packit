## One-shot DEFLATE compressor with size-aware block choice (Task B).
##
## Pipeline per block (input chunk <= 65535 bytes, so a stored block
## is always an exact candidate):
##
## 1. Tokenize with the existing greedy hash-chain matcher (levels
##    1: short chain; >=2: lazy 1-step deferral when a longer match
##    starts at the next position).
## 2. Build length-limited (<=15 bits) optimal Huffman lengths for
##    the literal/length and distance alphabets with boundary
##    package-merge.
## 3. Price stored / fixed / dynamic in exact bits (dynamic price
##    includes its header with run-length coding of the code-length
##    sequence) and emit the cheapest.
##
## The streaming `DeflateCompressor` in `deflate_compress` still
## emits fixed blocks; it is ported in Task C.
import ../errors
import ./deflate_common
import ./deflate_compress

const
  DynBlockMax* = 262144       # bytes of input per block; stored winners
                              # are re-chunked to <=65535 at emission
  LitAlphabet = 288
  DistAlphabet = 30
  CodeLenAlphabet = 19
  MaxHuffBits = 15
  CodeLenOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

proc maxChainForLevelDyn(level: int): int {.gcsafe.} =
  # With hash4 the chains contain far fewer false hits, so shorter
  # walks keep size (measured) at a fraction of the time.
  case level
  of 1: 8
  of 2: 8
  of 3: 12
  of 4: 16
  of 5: 24
  of 6: 32
  of 7: 64
  of 8: 128
  else: 256

type
  Token = uint64
  ## Compact packed token (perf: the old object was ~80 bytes and the
  ## token passes dominated cache misses).
  ##
  ## bit 63 = match flag. Literal: low byte is the literal value.
  ## Match fields (fixed widths):
  ##   len 9 | dist 15 | lenCode 5 | lenExtra 3 | distCode 5 | distExtra 4
  ## Codes and extra-bit widths are derivable from len/dist with the
  ## O(1) tables, so only the extra *values* widths are stored.

const
  TokMatchBit = 1'u64 shl 63
  TokLenShift = 54
  TokDistShift = 39
  TokLenCodeShift = 34
  TokLenExtraShift = 31
  TokDistCodeShift = 26
  TokDistExtraShift = 22

proc makeTokenLit(b: byte): Token {.gcsafe.} =
  Token(b)

proc makeTokenMatch(length, dist: int): Token {.gcsafe.} =
  let (lc, leb, _) = findLengthCode(length)
  let (dc, deb, _) = findDistCode(dist)
  # dist is 1..32768: store dist-1 so 32768 fits in 15 bits.
  TokMatchBit or
    (uint64(length) shl TokLenShift) or
    (uint64(dist - 1) shl TokDistShift) or
    (uint64(lc - 257) shl TokLenCodeShift) or
    (uint64(leb) shl TokLenExtraShift) or
    (uint64(dc) shl TokDistCodeShift) or
    (uint64(deb) shl TokDistExtraShift)

template isMatchTok(t: Token): bool = (t and TokMatchBit) != 0'u64
template litOf(t: Token): byte = byte(t and 0xff'u64)
template lenOf(t: Token): int = int((t shr TokLenShift) and 0x1ff'u64)
template distOf(t: Token): int = int((t shr TokDistShift) and 0x7fff'u64) + 1
template lenCodeOf(t: Token): int = int((t shr TokLenCodeShift) and 0x1f'u64) + 257
template lenExtraBitsOf(t: Token): int = int((t shr TokLenExtraShift) and 0x7'u64)
template distCodeOf(t: Token): int = int((t shr TokDistCodeShift) and 0x1f'u64)
template distExtraBitsOf(t: Token): int = int((t shr TokDistExtraShift) and 0xf'u64)
template lenExtraValOf(t: Token): int = lenOf(t) - LengthTable[lenCodeOf(t) - 257].baseLen
template distExtraValOf(t: Token): int = distOf(t) - DistTable[distCodeOf(t)].baseDist

# ------------------------------------------------------------------
# Length-limited Huffman lengths (boundary package-merge).
# ------------------------------------------------------------------

type
  PMItem = object
    weight: uint64
    members: seq[int]   # positions in weight-sorted leaf order

proc limitedLengths(freqs: openArray[int]; maxBits: int): seq[int] {.gcsafe.} =
  ## Optimal length-limited code lengths for `freqs` (0 = unused).
  ## Degenerate alphabets: none -> all zero; one -> length 1.
  result = newSeq[int](freqs.len)
  var syms: seq[int] = @[]
  for i, f in freqs:
    if f > 0:
      syms.add(i)
  let m = syms.len
  if m == 0:
    return result
  if m == 1:
    result[syms[0]] = 1
    return result
  # Sort symbols by frequency ascending (stable by index).
  var order = syms
  for i in 1 ..< order.len:
    let x = order[i]
    var j = i - 1
    while j >= 0 and freqs[order[j]] > freqs[x]:
      order[j + 1] = order[j]
      dec j
    order[j + 1] = x
  var leaves: seq[PMItem] = @[]
  for pos, s in order:
    leaves.add(PMItem(weight: uint64(freqs[s]), members: @[pos]))
  var cur = leaves
  for _ in 1 ..< maxBits:
    var pkgs: seq[PMItem] = @[]
    var i = 0
    while i + 1 < cur.len:
      pkgs.add(PMItem(weight: cur[i].weight + cur[i + 1].weight,
                      members: cur[i].members & cur[i + 1].members))
      i += 2
    var merged: seq[PMItem] = @[]
    var a = 0
    var b = 0
    while a < leaves.len or b < pkgs.len:
      if b >= pkgs.len or (a < leaves.len and leaves[a].weight <= pkgs[b].weight):
        merged.add(leaves[a])
        inc a
      else:
        merged.add(pkgs[b])
        inc b
    cur = merged
  let takeN = min(2 * m - 2, cur.len)
  var counts = newSeq[int](m)
  for t in 0 ..< takeN:
    for pos in cur[t].members:
      inc counts[pos]
  for pos, s in order:
    result[s] = counts[pos]

type
  RevCode = object
    rev: uint32   # canonical code pre-reversed for LSB-first emission
    len: int

proc canonicalCodes(lens: openArray[int]): seq[RevCode] {.gcsafe.} =
  ## Canonical codes with the bit-reversed form precomputed, so the
  ## emitter never calls `reverseBits` per symbol (perf: emission
  ## was ~11% in `writeBitsReversed`).
  result = newSeq[RevCode](lens.len)
  var count: array[16, int]
  for l in lens:
    if l > 0:
      inc count[l]
  var nextCode: array[16, uint32]
  var code: uint32 = 0
  for bits in 1 .. 15:
    code = (code + uint32(count[bits - 1])) shl 1
    nextCode[bits] = code
  for sym, l in lens:
    if l > 0:
      result[sym] = RevCode(rev: reverseBits(nextCode[l], l), len: l)
      inc nextCode[l]

proc fixedLitLen(sym: int): int {.gcsafe.} =
  if sym <= 143: 8
  elif sym <= 255: 9
  elif sym <= 279: 7
  else: 8

# ------------------------------------------------------------------
# Tokenizer (whole-buffer matcher over `input`, window = input itself).
# ------------------------------------------------------------------

template hash4Ptr(dp: ptr UncheckedArray[byte]; pos: int): int =
  # Same mixing as deflate_compress.hash4, without openArray bounds.
  var v: uint32
  copyMem(addr v, addr dp[pos], 4)
  int(((v * 2654435761'u32) shr 17) and uint32(HashSize - 1))

proc matchLenWordsPtr(input: ptr UncheckedArray[byte]; cand, pos, maxM: int): int {.gcsafe.} =
  ## Length of match between `input[cand..]` and `input[pos..]`,
  ## capped at `maxM`. Word-at-a-time on little-endian hosts with a
  ## bytewise tail; always within input bounds (maxM respects `pos`,
  ## and cand+maxM <= cand+(n-pos) <= n iff dist = pos-cand, ensured
  ## by callers only probing overlapping-safe ranges... note: for
  ## overlapping matches cand+mm may pass pos, which is fine since
  ## both reads stay below n by the maxM cap on the pos side and
  ## cand < pos).
  var mm = 0
  when cpuEndian == littleEndian:
    while mm + 8 <= maxM:
      var a, b: uint64
      copyMem(addr a, addr input[cand + mm], 8)
      copyMem(addr b, addr input[pos + mm], 8)
      let x = a xor b
      if x != 0:
        # trailing zero bytes of x = matching prefix bytes
        var t = x
        var k = 0
        while (t and 0xff'u64) == 0'u64:
          t = t shr 8
          inc k
        return mm + k
      mm += 8
  while mm < maxM and input[cand + mm] == input[pos + mm]:
    inc mm
  mm

proc matchLenWords(input: openArray[byte]; cand, pos, maxM: int): int {.gcsafe.} =
  ## openArray wrapper (kept for callers outside the hot loop).
  matchLenWordsPtr(cast[ptr UncheckedArray[byte]](unsafeAddr input[0]), cand, pos, maxM)

proc findMatchAtPtr(input: ptr UncheckedArray[byte]; n: int; pos: int;
                    head, prev: var seq[int32]; maxChain: int;
                    doInsert: bool = true): (int, int) {.gcsafe.} =
  ## Longest match at `pos` (inserts `pos` into the hash first,
  ## unless `doInsert` is false for sparse-insertion stretches).
  ## Returns (length, dist); length 0 if none >= MinMatch.
  if pos + MinMatch > n:
    return (0, 0)
  let h = hash4Ptr(input, pos)
  var candidate = int(head[h])
  if doInsert:
    prev[pos and (MaxWindow - 1)] = int32(candidate)
    head[h] = int32(pos)
  let maxM = min(MaxMatch, n - pos)
  var bestLen = 0
  var bestDist = 0
  var tries = 0
  var sinceImprovement = 0
  var precheckMisses = 0
  while candidate >= 0 and (pos - candidate) <= MaxWindow and tries < maxChain:
    # Early exits (perf, measured): a 16-byte match is "good enough"
    # (zlib-style); stop after long non-improving runs or when the
    # 1-byte precheck keeps failing (incompressible stretches).
    if bestLen >= 16:
      break
    if sinceImprovement >= 64 and bestLen == 0:
      break
    if precheckMisses >= 16:
      break
    if bestLen < maxM and candidate + bestLen < n and
       input[candidate + bestLen] == input[pos + bestLen]:
      precheckMisses = 0
      let mm = matchLenWordsPtr(input, candidate, pos, maxM)
      if mm > bestLen:
        bestLen = mm
        bestDist = pos - candidate
        sinceImprovement = 0
        if bestLen == MaxMatch:
          break
      else:
        inc sinceImprovement
    elif bestLen == 0:
      inc precheckMisses
      let mm = matchLenWordsPtr(input, candidate, pos, maxM)
      if mm > bestLen:
        bestLen = mm
        bestDist = pos - candidate
        sinceImprovement = 0
        if bestLen == MaxMatch:
          break
      else:
        inc sinceImprovement
    else:
      inc sinceImprovement
      inc precheckMisses
    candidate = int(prev[candidate and (MaxWindow - 1)])
    inc tries
  if bestLen >= MinMatch:
    (bestLen, bestDist)
  else:
    (0, 0)

proc findMatchAt(input: openArray[byte]; pos: int; head, prev: var seq[int32];
                 maxChain: int; doInsert: bool = true): (int, int) {.gcsafe.} =
  ## openArray wrapper (kept for callers outside the hot loop).
  findMatchAtPtr(cast[ptr UncheckedArray[byte]](unsafeAddr input[0]),
                 input.len, pos, head, prev, maxChain, doInsert)

proc peekMatchAt(input: openArray[byte]; pos: int; head, prev: openArray[int32];
                 maxChain: int): (int, int) {.gcsafe.} =
  ## Like findMatchAt but does not insert `pos` (for lazy lookahead).
  ## Uses a snapshot head: candidate chain head is the last inserted
  ## position for this hash (pos-1 chain after insertion by caller).
  let n = input.len
  if pos + MinMatch > n:
    return (0, 0)
  let h = hash4(input, pos)
  var candidate = int(head[h])
  let maxM = min(MaxMatch, n - pos)
  var bestLen = 0
  var bestDist = 0
  var tries = 0
  while candidate >= 0 and candidate < pos and (pos - candidate) <= MaxWindow and tries < maxChain:
    if bestLen < maxM and candidate + bestLen < n and
       input[candidate + bestLen] == input[pos + bestLen]:
      let mm = matchLenWords(input, candidate, pos, maxM)
      if mm > bestLen:
        bestLen = mm
        bestDist = pos - candidate
        if bestLen == MaxMatch:
          break
    elif bestLen == 0:
      let mm = matchLenWords(input, candidate, pos, maxM)
      if mm > bestLen:
        bestLen = mm
        bestDist = pos - candidate
        if bestLen == MaxMatch:
          break
    candidate = int(prev[candidate and (MaxWindow - 1)])
    inc tries
  if bestLen >= MinMatch:
    (bestLen, bestDist)
  else:
    (0, 0)

proc tokenizeBlock(input: openArray[byte]; startPos: int; level: int;
                   head, prev: var seq[int32]; endPos: int = -1): seq[Token] {.gcsafe.} =
  ## Tokenize input[startPos ..< end) where end is min(len, start+DynBlockMax)
  ## but matches may extend to input end only within the block slice:
  ## we tokenize the slice [startPos, blockEnd) using matches inside
  ## the full input restricted so tokens never cross blockEnd.
  let blockEnd =
    if endPos >= 0: min(input.len, endPos)
    else: min(input.len, startPos + DynBlockMax)
  let maxChain = maxChainForLevelDyn(level)
  # Lazy stays off: both the length-only rule (Task B) and the
  # narrow "short match + clearly longer next" rule (Task C) measured
  # worse in size (3685 -> 3722 on text). Cost-aware lazy needs real
  # per-block code prices; tracked in PERFORMANCE.md.
  let lazy = false
  # Reserve token capacity upfront (perf: repeated `add` growth on
  # literal-heavy blocks was ~10% + libc churn).
  result = newSeqOfCap[Token](min((blockEnd - startPos) div 2 + 16, 1 shl 20))
  var pos = startPos
  # Pending match deferred by lazy evaluation.
  var pendLen = 0
  var pendDist = 0
  var pendPos = -1
  var litRun = 0
  let ip = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  if level == 1:
    # ht_matchfinder design (Task C): 2-way bucket table, no chains,
    # no interior insertion after a match. Fast; size is validated by
    # tests/test_deflate_dyn against libdeflate level 1.
    let bucketMask = (HashSize div 2) - 1
    # Only reset at the start of the stream: tokenizeBlock is called once
    # per block, and positions are absolute, so keeping the table across
    # calls is both correct and required for sub-block decision schemes.
    if startPos == 0:
      for i in 0 ..< head.len:
        head[i] = -1
    while pos < blockEnd:
      var (mLen, mDist) = (0, 0)
      if pos + MinMatch <= blockEnd:
        let h = (hash4Ptr(ip, pos) and bucketMask) * 2
        let s0 = head[h]
        let s1 = head[h + 1]
        head[h + 1] = s0
        head[h] = int32(pos)
        let maxM = min(MaxMatch, blockEnd - pos)
        if s0 >= 0 and pos - s0 <= MaxWindow:
          mLen = matchLenWordsPtr(ip, s0, pos, maxM)
          mDist = pos - s0
        if s1 >= 0 and pos - s1 <= MaxWindow:
          let l1 = matchLenWordsPtr(ip, s1, pos, maxM)
          if l1 > mLen:
            mLen = l1
            mDist = pos - s1
      if mLen >= MinMatch and mDist > 0:
        result.add(makeTokenMatch(mLen, mDist))
        # Sparse interior insertion (every 4th position) recovers most
        # of the size lost by skipping them, at a fraction of the cost.
        var i = 2
        while i < mLen and pos + i + MinMatch <= blockEnd:
          let q = pos + i
          let hh = (hash4Ptr(ip, q) and bucketMask) * 2
          head[hh + 1] = head[hh]
          head[hh] = int32(q)
          i += 4
        pos += mLen
      else:
        result.add(makeTokenLit(ip[pos]))
        inc pos
    return result
  while pos < blockEnd:
    var (mLen, mDist) = (0, 0)
    if pendPos == pos and pendLen > 0:
      mLen = pendLen
      mDist = pendDist
      # Deferred matches were measured against the full input;
      # clamp strictly to this block before use.
      if pos + mLen > blockEnd:
        mLen = blockEnd - pos
      if mLen < MinMatch:
        mLen = 0
        mDist = 0
      # pos already inserted by the peek path? No: peek does not insert.
      # Insert now for future positions.
      if pos + MinMatch <= blockEnd:
        let h = hash4Ptr(ip, pos)
        prev[pos and (MaxWindow - 1)] = head[h]
        head[h] = int32(pos)
    else:
      # Sparse insertion in long literal runs: keep chains short
      # on incompressible stretches (perf, Task C).
      let doInsert = litRun < 64 or (pos and 3) == 0
      (mLen, mDist) = findMatchAtPtr(ip, input.len, pos, head, prev, maxChain, doInsert)
      # findMatchAt searches against full input; clamp to block.
      if mLen > 0 and pos + mLen > blockEnd:
        mLen = blockEnd - pos
        if mLen < MinMatch:
          mLen = 0
          mDist = 0
    if mLen >= MinMatch and mLen < MaxMatch and lazy and pos + 1 < blockEnd:
      # Lazy: if next position starts a strictly longer (but not
      # already-maximal) match, emit one literal now and defer it.
      # Never defer a 258 match: breaking max-length runs costs size.
      let (nLen, nDist) = peekMatchAt(input, pos + 1, head, prev, maxChain)
      if nLen > mLen and nLen >= MinMatch:
        result.add(makeTokenLit(ip[pos]))
        pendLen = nLen
        pendDist = nDist
        pendPos = pos + 1
        inc pos
        continue
    pendLen = 0
    pendPos = -1
    if mLen >= MinMatch and mDist > 0:
      result.add(makeTokenMatch(mLen, mDist))
      litRun = 0
      # Interior insertion: dense at the head and tail of the match
      # (where the next run usually starts/ends), strided by the match
      # period in the middle. Full-dense was the dominant text cost
      # (~80% by perf); a flat period stride cost 9-15% size, this
      # hybrid is measured in PERFORMANCE.md.
      let denseHead = min(mLen, mDist)
      let denseTailFrom = max(denseHead, mLen - 2 * mDist)
      var i = 1
      while i < mLen and pos + i + MinMatch <= blockEnd:
        let p = pos + i
        if i < denseHead or i >= denseTailFrom:
          let hh = hash4(input, p)
          prev[p and (MaxWindow - 1)] = head[hh]
          head[hh] = int32(p)
          inc i
        else:
          let hh = hash4(input, p)
          prev[p and (MaxWindow - 1)] = head[hh]
          head[hh] = int32(p)
          i += mDist
      pos += mLen
    else:
      result.add(makeTokenLit(ip[pos]))
      inc litRun
      inc pos

# ------------------------------------------------------------------
# Exact bit costing.
# ------------------------------------------------------------------

proc alignPadBits(soFar: int): int {.gcsafe.} =
  ## Bits to byte-align a block header at `soFar` total bits
  ## (stored blocks align after BFINAL+BTYPE).
  (8 - (soFar mod 8)) mod 8

proc fixedCostBits(tokens: openArray[Token]): int {.gcsafe.} =
  var bits = 3 + fixedLitLen(256)   # header + EOB
  for tok in tokens:
    if not isMatchTok(tok):
      bits += fixedLitLen(int(litOf(tok)))
    else:
      bits += fixedLitLen(lenCodeOf(tok)) + lenExtraBitsOf(tok) + 5 + distExtraBitsOf(tok)
  bits

proc storedCostBits(blockLen: int; startBit: int): int {.gcsafe.} =
  ## Exact stored cost: ceil(blockLen/65535) sub-blocks, each paying
  ## 3 header bits + alignment pad + 32 (LEN/NLEN) + payload bits.
  var bits = 0
  var posBits = startBit
  var remaining = blockLen
  while true:
    let chunk = min(remaining, 65535)
    let c = 3 + alignPadBits(posBits + 3) + 32 + chunk * 8
    bits += c
    posBits += c
    remaining -= chunk
    if remaining <= 0:
      break
  bits

proc dynHeaderCost(litLens, distLens: openArray[int]): tuple[bits: int, hlit, hdist, hclen: int] {.gcsafe.} =
  ## Trim trailing zero lengths, RLE the combined sequence, build
  ## code-length code (max 7 bits), and price the header exactly.
  var hlit = litLens.len
  while hlit > 257 and litLens[hlit - 1] == 0:
    dec hlit
  var hdist = distLens.len
  while hdist > 1 and distLens[hdist - 1] == 0:
    dec hdist
  # Combined sequence
  var seqLens: seq[int] = @[]
  for i in 0 ..< hlit:
    seqLens.add(litLens[i])
  for i in 0 ..< hdist:
    seqLens.add(distLens[i])
  # RLE with symbols 16/17/18
  type RleOp = object
    sym: int
    extraBits: int
    extraVal: int
  var ops: seq[RleOp] = @[]
  var i = 0
  while i < seqLens.len:
    let v = seqLens[i]
    var run = 1
    while i + run < seqLens.len and seqLens[i + run] == v:
      inc run
    if v == 0:
      var rem = run
      while rem >= 11:
        let take = min(rem, 138)
        if take < 11:
          break
        ops.add(RleOp(sym: 18, extraBits: 7, extraVal: take - 11))
        rem -= take
        i += take
      while rem >= 3:
        let take = min(rem, 10)
        ops.add(RleOp(sym: 17, extraBits: 3, extraVal: take - 3))
        rem -= take
        i += take
      while rem > 0:
        ops.add(RleOp(sym: 0, extraBits: 0, extraVal: 0))
        dec rem
        inc i
    else:
      # first literal, then repeats via 16 (3..6)
      ops.add(RleOp(sym: v, extraBits: 0, extraVal: 0))
      inc i
      var rem = run - 1
      while rem >= 3:
        let take = min(rem, 6)
        ops.add(RleOp(sym: 16, extraBits: 2, extraVal: take - 3))
        rem -= take
        i += take
      while rem > 0:
        ops.add(RleOp(sym: v, extraBits: 0, extraVal: 0))
        dec rem
        inc i
  # Code-length frequencies (only symbols used in ops)
  var clFreq = newSeq[int](19)
  for op in ops:
    inc clFreq[op.sym]
  let clLens = limitedLengths(clFreq, 7)
  # HCLEN: trim trailing zeros in order, minimum 4.
  var hclen = 19
  while hclen > 4 and clLens[CodeLenOrder[hclen - 1]] == 0:
    dec hclen
  var bits = 3 + 5 + 5 + 4 + hclen * 3
  for op in ops:
    bits += clLens[op.sym] + op.extraBits
  (bits, hlit, hdist, hclen)

proc dynamicCostBits(tokens: openArray[Token]): tuple[bits: int, litLens, distLens: seq[int]] {.gcsafe.} =
  var litFreq = newSeq[int](LitAlphabet)
  var distFreq = newSeq[int](DistAlphabet)
  for tok in tokens:
    if not isMatchTok(tok):
      inc litFreq[int(litOf(tok))]
    else:
      inc litFreq[lenCodeOf(tok)]
      inc distFreq[distCodeOf(tok)]
  inc litFreq[256]
  let litLens = limitedLengths(litFreq, MaxHuffBits)
  var distLens = limitedLengths(distFreq, MaxHuffBits)
  # Degenerate distance alphabet: if no matches, emit one 1-bit code
  # (RFC allows a single distance code of length 1). limitedLengths
  # already yields all-zero for empty; fix to a valid single code.
  var anyDist = false
  for f in distFreq:
    if f > 0:
      anyDist = true
      break
  if not anyDist:
    distLens = newSeq[int](DistAlphabet)
    distLens[0] = 1
  let hdr = dynHeaderCost(litLens, distLens)
  var bits = hdr.bits
  for tok in tokens:
    if not isMatchTok(tok):
      bits += litLens[int(litOf(tok))]
    else:
      bits += litLens[lenCodeOf(tok)] + lenExtraBitsOf(tok) +
              distLens[distCodeOf(tok)] + distExtraBitsOf(tok)
  bits += litLens[256]
  (bits, litLens, distLens)

# ------------------------------------------------------------------
# Emitters.
# ------------------------------------------------------------------

proc emitStoredBlock(bw: var BitWriter; data: openArray[byte]; isFinal: bool) {.gcsafe.} =
  ## Emit `data` as stored sub-blocks of <=65535 bytes; BFINAL only
  ## on the last sub-block (and only if `isFinal`).
  var pos = 0
  while true:
    let chunk = min(data.len - pos, 65535)
    let lastChunk = (pos + chunk) == data.len
    bw.writeBits(if isFinal and lastChunk: 1'u32 else: 0'u32, 1)
    bw.writeBits(0'u32, 2)
    bw.alignToByte()
    bw.data.add(byte(chunk and 0xff))
    bw.data.add(byte((chunk shr 8) and 0xff))
    let nlen = chunk xor 0xffff
    bw.data.add(byte(nlen and 0xff))
    bw.data.add(byte((nlen shr 8) and 0xff))
    for i in 0 ..< chunk:
      bw.data.add(data[pos + i])
    pos += chunk
    if lastChunk:
      break

proc emitFixedTokens(bw: var BitWriter; tokens: openArray[Token]; isFinal: bool) {.gcsafe.} =
  bw.writeBits(if isFinal: 1'u32 else: 0'u32, 1)
  bw.writeBits(1'u32, 2)
  for tok in tokens:
    if not isMatchTok(tok):
      bw.emitLiteral(litOf(tok))
    else:
      bw.emitLengthDistance(lenOf(tok), distOf(tok))
  bw.emitEndOfBlock()

proc emitDynamicBlock(bw: var BitWriter; tokens: openArray[Token];
                      litLens, distLens: openArray[int]; isFinal: bool) {.gcsafe.} =
  let litCodes = canonicalCodes(litLens)
  let distCodes = canonicalCodes(distLens)
  # Header geometry (same trimming as costing).
  var hlit = litLens.len
  while hlit > 257 and litLens[hlit - 1] == 0:
    dec hlit
  var hdist = distLens.len
  while hdist > 1 and distLens[hdist - 1] == 0:
    dec hdist
  var seqLens: seq[int] = @[]
  for i in 0 ..< hlit:
    seqLens.add(litLens[i])
  for i in 0 ..< hdist:
    seqLens.add(distLens[i])
  type RleOp = object
    sym: int
    extraBits: int
    extraVal: int
  var ops: seq[RleOp] = @[]
  var i = 0
  while i < seqLens.len:
    let v = seqLens[i]
    var run = 1
    while i + run < seqLens.len and seqLens[i + run] == v:
      inc run
    if v == 0:
      var rem = run
      while rem >= 11:
        let take = min(rem, 138)
        if take < 11:
          break
        ops.add(RleOp(sym: 18, extraBits: 7, extraVal: take - 11))
        rem -= take
        i += take
      while rem >= 3:
        let take = min(rem, 10)
        ops.add(RleOp(sym: 17, extraBits: 3, extraVal: take - 3))
        rem -= take
        i += take
      while rem > 0:
        ops.add(RleOp(sym: 0, extraBits: 0, extraVal: 0))
        dec rem
        inc i
    else:
      ops.add(RleOp(sym: v, extraBits: 0, extraVal: 0))
      inc i
      var rem = run - 1
      while rem >= 3:
        let take = min(rem, 6)
        ops.add(RleOp(sym: 16, extraBits: 2, extraVal: take - 3))
        rem -= take
        i += take
      while rem > 0:
        ops.add(RleOp(sym: v, extraBits: 0, extraVal: 0))
        dec rem
        inc i
  var clFreq = newSeq[int](19)
  for op in ops:
    inc clFreq[op.sym]
  let clLens = limitedLengths(clFreq, 7)
  let clCodes = canonicalCodes(clLens)
  var hclen = 19
  while hclen > 4 and clLens[CodeLenOrder[hclen - 1]] == 0:
    dec hclen
  bw.writeBits(if isFinal: 1'u32 else: 0'u32, 1)
  bw.writeBits(2'u32, 2)
  bw.writeBits(uint32(hlit - 257), 5)
  bw.writeBits(uint32(hdist - 1), 5)
  bw.writeBits(uint32(hclen - 4), 4)
  for k in 0 ..< hclen:
    bw.writeBits(uint32(clLens[CodeLenOrder[k]]), 3)
  for op in ops:
    bw.writeBits(clCodes[op.sym].rev, clCodes[op.sym].len)
    if op.extraBits > 0:
      bw.writeBits(uint32(op.extraVal), op.extraBits)
  for tok in tokens:
    if not isMatchTok(tok):
      bw.writeBits(litCodes[int(litOf(tok))].rev, litCodes[int(litOf(tok))].len)
    else:
      bw.writeBits(litCodes[lenCodeOf(tok)].rev, litCodes[lenCodeOf(tok)].len)
      if lenExtraBitsOf(tok) > 0:
        bw.writeBits(uint32(lenExtraValOf(tok)), lenExtraBitsOf(tok))
      bw.writeBits(distCodes[distCodeOf(tok)].rev, distCodes[distCodeOf(tok)].len)
      if distExtraBitsOf(tok) > 0:
        bw.writeBits(uint32(distExtraValOf(tok)), distExtraBitsOf(tok))
  bw.writeBits(litCodes[256].rev, litCodes[256].len)

proc sampleIncompressible(input: openArray[byte]; startPos, sampleLen: int): bool {.gcsafe.} =
  ## One-window probe: near-uniform byte histogram and few repeated
  ## trigrams => stored likely wins for that window.
  if sampleLen < 512:
    return false
  var seenByte: array[256, bool]
  var nDistinct = 0
  # Fixed open-addressing set for 24-bit trigram keys (no hash-table alloc).
  # 4096 slots for <= ~1022 trigrams keeps load < 0.25.
  var seenTri: array[4096, uint32] # stores key+1, 0 = empty
  var repeats = 0
  let endPos = startPos + sampleLen
  for i in startPos ..< endPos:
    let b = input[i]
    if not seenByte[b]:
      seenByte[b] = true
      inc nDistinct
    if i + 2 < endPos:
      let key = (uint32(b) shl 16) or (uint32(input[i + 1]) shl 8) or uint32(input[i + 2])
      let stored = key + 1'u32
      var slot = int((key * 2654435761'u32) and 4095'u32)
      while true:
        let v = seenTri[slot]
        if v == stored:
          inc repeats
          break
        if v == 0'u32:
          seenTri[slot] = stored
          break
        slot = (slot + 1) and 4095
  nDistinct > 200 and repeats * 50 < sampleLen

proc looksIncompressible(input: openArray[byte]; startPos, blockLen: int): bool {.gcsafe.} =
  ## Distributed probe over the whole block: every window must look
  ## random. Mixed-content blocks (text + random stretches) fall
  ## through to normal tokenization, so size never regresses.
  if blockLen < 2048:
    return false
  let win = 1024
  let windows = min(8, blockLen div win)
  if windows < 2:
    return false
  let step = (blockLen - win) div (windows - 1)
  for k in 0 ..< windows:
    if not sampleIncompressible(input, startPos + k * step, win):
      return false
  true

# ------------------------------------------------------------------
# Entry point.
# ------------------------------------------------------------------

proc deflateDynCompress*(input: openArray[byte]; level: int): seq[byte] {.gcsafe.} =
  ## Compress with per-block stored/fixed/dynamic choice (level 1..9).
  let lvl = if level < 1: 1 elif level > 9: 9 else: level
  var bw = initBitWriter()
  if input.len == 0:
    # Single empty final fixed block (cheapest for empty input).
    bw.writeBits(1'u32, 1)
    bw.writeBits(1'u32, 2)
    bw.emitEndOfBlock()
    return bw.finish()
  var head = newSeq[int32](HashSize)
  for i in 0 ..< head.len:
    head[i] = -1
  var prev = newSeq[int32](MaxWindow)
  for i in 0 ..< prev.len:
    prev[i] = -1
  var startPos = 0
  var totalBits = 0   # bits emitted so far (for stored alignment cost)
  while startPos < input.len:
    let blockEnd = min(input.len, startPos + DynBlockMax)
    let isFinal = blockEnd == input.len
    # Stored early-exit probe: count distinct bytes + repeated
    # trigrams in a 4096-byte sample. Near-uniform bytes with few
    # repeated trigrams => incompressible; emit stored without
    # tokenizing the whole block (dominant cost on random data).
    # Hash state is left untouched and remains valid.
    let blockLen0 = blockEnd - startPos
    if blockLen0 > 16384 and looksIncompressible(input, startPos, min(blockLen0, 4096)):
      let costStored0 = storedCostBits(blockLen0, totalBits)
      emitStoredBlock(bw, input[startPos ..< blockEnd], isFinal)
      totalBits += costStored0
      startPos = blockEnd
      continue
    let tokens = tokenizeBlock(input, startPos, lvl, head, prev)
    let blockLen = blockEnd - startPos
    let costStored = storedCostBits(blockLen, totalBits)
    let costFixed = fixedCostBits(tokens)
    let dyn = dynamicCostBits(tokens)
    let costDyn = dyn.bits
    # Emit cheapest; tie-break: stored > fixed > dynamic (stable).
    if costStored <= costFixed and costStored <= costDyn:
      emitStoredBlock(bw, input[startPos ..< blockEnd], isFinal)
      totalBits += costStored
    elif costFixed <= costDyn:
      emitFixedTokens(bw, tokens, isFinal)
      totalBits += costFixed
    else:
      emitDynamicBlock(bw, tokens, dyn.litLens, dyn.distLens, isFinal)
      totalBits += costDyn
    startPos = blockEnd
  bw.finish()
