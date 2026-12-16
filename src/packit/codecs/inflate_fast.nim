## Fast DEFLATE inflate (Task A).
##
## Table-driven decoder: 64-bit LSB-first bit buffer, 9-bit literal/
## length lookup table and 8-bit distance lookup table (codes longer
## than the table width go through ONE secondary level sized by the
## true max code length). Fixes over the annex prototype:
##
## * Huffman validation: lengths 0..15, oversubscribed rejected,
##   incomplete rejected except the DEFLATE degenerate cases
##   (no codes / exactly one code); secondary table size bounded.
## * Dynamic-header repeats validated (16/17/18 bounds, previous
##   length exists).
## * No `doAssert`, no endianness or exact-size assumptions: input is
##   padded with 8 zero bytes, output is a growable seq guarded by
##   `maxOut`, every back-reference is range-checked before copying.
## * Two modes: a fast path used only while at least 64 bits are
##   buffered and at least 258 bytes of output margin remain, and a
##   safe tail path that refill-checks before every step. Both raise
##   PackitCodecError/PackitLimitError on corrupt input.
##
## Exposed API mirrors `deflate_inflate` so callers can swap:
## `inflateFastConsumed`, `inflateFastToSinkConsumed`, plus helpers
## `buildFastPair`/`FastBlockTables` for the incremental decoder.
## Not the default backend yet (until fuzzing + thresholds pass).

import ../errors
import ./codec_base

const
  InvalidFlag = 1'u32 shl 12
  LitFlag = 1'u32 shl 13
  EobFlag = 1'u32 shl 14
  SubFlag = 1'u32 shl 15
  LitBits = 9
  DistBits = 8
  PreBits = 7
  LBaseF = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
            35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
  LExtF = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
           3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
  DBaseF = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
            257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145,
            8193, 12289, 16385, 24577]
  DExtF = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
           7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
  CodeLenOrderF = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]

type
  FastTable* = object
    bits: int
    entries: seq[uint32]   # payload | nbits; SubFlag -> secondary
    sub: seq[uint32]
    empty: bool

  FastBlockTables* = object
    lit*: FastTable
    dist*: FastTable

proc payloadFast(kind, s: int): uint32 =
  if kind == 0:
    if s < 256:
      LitFlag or (uint32(s) shl 16)
    elif s == 256:
      EobFlag
    elif s <= 285:
      (uint32(LBaseF[s - 257]) shl 16) or (uint32(LExtF[s - 257]) shl 8)
    else:
      # 286/287 exist in the fixed code space but are not valid
      # length symbols; decoding one must fail, not crash table build.
      InvalidFlag
  elif kind == 1:
    if s < 30:
      (uint32(DBaseF[s]) shl 16) or (uint32(DExtF[s]) shl 8)
    else:
      # Distance codes 30/31 are reserved/invalid.
      InvalidFlag
  else:
    uint32(s) shl 16

proc buildFastTable(lens: openArray[int]; tableBits, kind: int): FastTable =
  ## Build primary (+ one secondary level when needed). Rejects
  ## oversubscribed and (non-degenerate) incomplete trees.
  if lens.len == 0:
    raise packitCodec("Empty Huffman alphabet")
  if tableBits < 1 or tableBits > 12:
    raise packitCodec("Invalid Huffman table width")
  var count: array[16, int]
  var maxLen = 0
  var nonZero = 0
  for l in lens:
    if l < 0 or l > 15:
      raise packitCodec("Invalid Huffman code length")
    inc count[l]
    if l > maxLen:
      maxLen = l
    if l > 0:
      inc nonZero
  count[0] = 0
  result.bits = tableBits
  result.entries = newSeq[uint32](1 shl tableBits)
  if maxLen == 0:
    result.empty = true
    return result
  var nextc: array[16, int]
  var code = 0
  for bits in 1 .. 15:
    code = (code + count[bits - 1]) shl 1
    nextc[bits] = code
  var left = 1 shl 15
  for bits in 1 .. 15:
    left -= count[bits] shl (15 - bits)
  if left < 0:
    raise packitCodec("Oversubscribed Huffman tree")
  if left != 0 and nonZero > 1:
    raise packitCodec("Incomplete Huffman tree")
  if nonZero == 1 and left != (1 shl 14):
    # Single 1-bit code: one half of the space is dead, legal in
    # DEFLATE (distance trees). Anything else is malformed.
    raise packitCodec("Incomplete Huffman tree")

  for sym in 0 ..< lens.len:
    let l = lens[sym]
    if l == 0:
      continue
    let c = nextc[l]
    if c >= (1 shl l):
      raise packitCodec("Invalid Huffman code assignment")
    inc nextc[l]
    var r = 0
    for i in 0 ..< l:
      r = r or (((c shr i) and 1) shl (l - 1 - i))
    let p = payloadFast(kind, sym)
    if l <= tableBits:
      let fill = p or uint32(l)
      let step = 1 shl l
      var i = r
      let limit = 1 shl tableBits
      while i < limit:
        result.entries[i] = fill
        i += step
    else:
      let subBits = maxLen - tableBits
      if subBits < 1 or subBits > 7:
        raise packitCodec("Huffman subtable too large")
      let pre = r and ((1 shl tableBits) - 1)
      var base: int
      var subBits2: int
      if (result.entries[pre] and SubFlag) == 0'u32:
        base = result.sub.len
        subBits2 = subBits
        # One secondary table per prefix, sized by the global max:
        # codes of different lengths sharing this prefix all fit.
        result.entries[pre] = SubFlag or (uint32(base) shl 16) or
                              (uint32(subBits2) shl 8) or uint32(tableBits)
        result.sub.setLen(base + (1 shl subBits2))
      else:
        base = int(result.entries[pre] shr 16)
        subBits2 = int((result.entries[pre] shr 8) and 0x1f'u32)
        if subBits2 < 1 or subBits2 > 7 or base < 0 or
           base + (1 shl subBits2) > result.sub.len:
          raise packitCodec("Invalid Huffman subtable")
      let rem = l - tableBits
      if rem < 1 or rem > subBits2:
        raise packitCodec("Huffman code exceeds subtable")
      let top = (r shr tableBits) and ((1 shl subBits2) - 1)
      let fill = p or uint32(rem)
      let step = 1 shl rem
      var i = top
      let limit = 1 shl subBits2
      while i < limit:
        let idx = base + i
        if idx < 0 or idx >= result.sub.len:
          raise packitCodec("Huffman subtable index out of range")
        result.sub[idx] = fill
        i += step
  result

proc buildFixedFastPair(): FastBlockTables =
  var litLens = newSeq[int](288)
  for i in 0 ..< 144:
    litLens[i] = 8
  for i in 144 ..< 256:
    litLens[i] = 9
  for i in 256 ..< 280:
    litLens[i] = 7
  for i in 280 ..< 288:
    litLens[i] = 8
  var distLens = newSeq[int](32)
  for i in 0 ..< 32:
    distLens[i] = 5
  FastBlockTables(lit: buildFastTable(litLens, LitBits, 0),
                  dist: buildFastTable(distLens, DistBits, 1))

let FixedFastPair* = buildFixedFastPair()

# ------------------------------------------------------------------
# 64-bit LSB-first bit reader over plain bytes (safe at the tail).
# ------------------------------------------------------------------

type
  FastBR = object
    data: seq[byte]        # padded copy (real bytes + 8 zero bytes)
    realLen: int           # unpadded input length
    pos: int               # next byte NOT yet loaded into `buf`
    buf: uint64            # valid bits, LSB-first (real bits only)
    cnt: int               # number of valid bits in `buf`

proc initFastBR(data: openArray[byte]): FastBR =
  # Pad with 8 zero bytes so the 8-byte load never overruns the
  # allocation; `realLen` bounds how many bytes are real.
  result.realLen = data.len
  result.data = newSeq[byte](data.len + 8)
  if data.len > 0:
    copyMem(addr result.data[0], unsafeAddr data[0], data.len)

template refill(br: var FastBR) =
  # Top up `buf` to >=57 bits using only REAL bytes: `cnt` never counts
  # padding, so the persistent reader state is exact across blocks.
  # The 8-byte load is masked to the bytes actually added.
  while br.cnt <= 56 and br.pos < br.realLen:
    var w: uint64
    copyMem(addr w, addr br.data[br.pos], 8)
    var added = (64 - br.cnt) div 8
    if added > br.realLen - br.pos:
      added = br.realLen - br.pos
    let mask = if added >= 8: 0xffffffffffffffff'u64
               else: (1'u64 shl (added * 8)) - 1'u64
    br.buf = br.buf or ((w and mask) shl br.cnt)
    br.pos += added
    br.cnt += added * 8

template dropN(br: var FastBR; n: int) =
  br.buf = br.buf shr n
  br.cnt -= n

proc availReal(br: FastBR): int =
  ## Real bits not yet consumed (buffered + still loadable).
  br.cnt + (br.realLen - br.pos) * 8

proc need(br: var FastBR; n: int) =
  ## Ensure `n` bits are available for a lookahead.
  if br.cnt < n:
    refill(br)
    if br.cnt < n:
      raise packitCodec("Unexpected end of deflate stream")

proc needValue(br: var FastBR; n: int) =
  ## Ensure `n` *real* bits are available for a value read.
  ## Fast path: with >=32 bits buffered and the cursor still more
  ## than 4 bytes before `realLen`, the next <=15 bits are real.
  ## (availReal stays the exact slow-path authority at the tail.)
  if br.cnt >= 32 and br.pos - (br.cnt div 8) + 4 < br.realLen:
    return
  if br.availReal() < n:
    raise packitCodec("Unexpected end of deflate stream")

proc readN(br: var FastBR; n: int): int =
  if n == 0:
    return 0
  if br.cnt < n:
    refill(br)
  needValue(br, n)
  result = int(br.buf and ((1'u64 shl n) - 1'u64))
  dropN(br, n)

proc consumedBytes(br: FastBR; realLen: int): int =
  # Whole bytes fully consumed: loaded bytes minus the unread ones that
  # still form whole bytes. `cnt` only counts real bits, so no clamp
  # beyond the input length is needed.
  let c = br.pos - (br.cnt div 8)
  max(0, min(c, realLen))

proc alignByte(br: var FastBR) =
  dropN(br, br.cnt and 7)

proc decodeEntry(br: var FastBR; t: FastTable; what: string): uint32 =
  if t.empty:
    raise packitCodec("Empty Huffman tree (" & what & ")")
  # Peek may read past the last real bit (zero-filled): the symbol is
  # only valid if the bits it actually consumes are real, checked
  # below. This mirrors the old padded reader without fabricating
  # consumable bits.
  if br.cnt < t.bits:
    refill(br)
  var e = t.entries[int(br.buf and ((1'u64 shl t.bits) - 1'u64))]
  if e == 0'u32:
    raise packitCodec("Invalid Huffman code (" & what & ")")
  if (e and SubFlag) != 0'u32:
    let sb = int((e shr 8) and 0x1f'u32)
    if sb < 1 or sb > 8:
      raise packitCodec("Invalid Huffman subtable (" & what & ")")
    needValue(br, t.bits)
    dropN(br, t.bits)
    if br.cnt < sb:
      refill(br)
    let base = int(e shr 16)
    let subIdx = base + int(br.buf and ((1'u64 shl sb) - 1'u64))
    if subIdx < 0 or subIdx >= t.sub.len:
      raise packitCodec("Invalid Huffman subtable index (" & what & ")")
    let sub = t.sub[subIdx]
    if sub == 0'u32:
      raise packitCodec("Invalid Huffman code (" & what & ")")
    let rem = int(sub and 0xff'u32)
    if rem < 1 or rem > 15:
      raise packitCodec("Invalid Huffman code length (" & what & ")")
    needValue(br, rem)
    let total = t.bits + rem
    dropN(br, rem)
    return (sub and not 0xff'u32) or uint32(total)
  let nbits = int(e and 0xff'u32)
  if nbits < 1 or nbits > 15:
    raise packitCodec("Invalid Huffman code length (" & what & ")")
  needValue(br, nbits)
  dropN(br, nbits)
  e

proc decodeCodeLenLengthsInto(br: var FastBR; lens: var openArray[int]) =
  ## Fill `lens` (length+distance alphabet) using the fast code-length
  ## table; validates repeats.
  var clLens: array[19, int]
  let nc = br.readN(4) + 4
  for i in 0 ..< nc:
    clLens[CodeLenOrderF[i]] = br.readN(3)
  let clt = buildFastTable(clLens, PreBits, 2)
  var i = 0
  while i < lens.len:
    let e = decodeEntry(br, clt, "code-length")
    let s = int(e shr 16)
    if s <= 15:
      lens[i] = s
      inc i
    elif s == 16:
      if i == 0:
        raise packitCodec("Invalid deflate code length repeat")
      let rep = 3 + br.readN(2)
      if i + rep > lens.len:
        raise packitCodec("Code length repeat exceeds alphabet")
      let prev = lens[i - 1]
      for _ in 0 ..< rep:
        lens[i] = prev
        inc i
    elif s == 17:
      let rep = 3 + br.readN(3)
      if i + rep > lens.len:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0
        inc i
    elif s == 18:
      let rep = 11 + br.readN(7)
      if i + rep > lens.len:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0
        inc i
    else:
      raise packitCodec("Invalid code length symbol")

proc buildFastPair*(br: var FastBR): FastBlockTables =
  ## Dynamic block header: HLIT/HDIST/HCLEN + code lengths.
  let hlit = br.readN(5) + 257
  let hdist = br.readN(5) + 1
  var lens = newSeq[int](hlit + hdist)
  decodeCodeLenLengthsInto(br, lens)
  let litLens = lens[0 ..< hlit]
  let distLens = lens[hlit ..< lens.len]
  result.lit = buildFastTable(litLens, LitBits, 0)
  result.dist = buildFastTable(distLens, DistBits, 1)

# ------------------------------------------------------------------
# Output helpers (shared by whole-buffer and sink variants).
# ------------------------------------------------------------------

type
  GrowBuf* = object
    ## Output buffer with logical length kept separately from
    ## `seq.len`: avoids `setLen` zero-filling on every match
    ## (perf: ~43% of repetitive-case time). `data` is allocated
    ## uninitialised with spare capacity; `len` is the written
    ## prefix. Published once at the end via `setLen(len)`.
    data*: seq[byte]
    len*: int

proc ensureCap(b: var GrowBuf; need: int) =
  if need <= b.data.len:
    return
  let cap = max(need, max(b.data.len * 2, 4096))
  var nd = newSeqUninit[byte](cap)
  if b.len > 0:
    copyMem(addr nd[0], addr b.data[0], b.len)
  # move: assigning a seq copies in ORC and showed up as ~30% of the
  # incremental profile (eqcopy_); a move transfers ownership instead.
  b.data = move(nd)

proc appendByteGB(b: var GrowBuf; x: byte) =
  ensureCap(b, b.len + 1)
  b.data[b.len] = x
  inc b.len

proc checkOut(curLen: int; add: int; maxOut: uint64) =
  if maxOut > 0'u64 and uint64(curLen) + uint64(add) > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")

template copyMatchBody(outBuf: var GrowBuf; start, oldLen, length, dist: int) =
  ## Raw match copy. Caller must have validated dist/length and
  ## ensured `oldLen + length <= outBuf.data.len`.
  let stop = oldLen + length
  outBuf.len = stop
  if dist >= 8 and length >= 8:
    var s = start
    var q = oldLen
    while q + 8 <= stop:
      var w: uint64
      copyMem(addr w, addr outBuf.data[s], 8)
      copyMem(addr outBuf.data[q], addr w, 8)
      q += 8
      s += 8
    while q < stop:
      outBuf.data[q] = outBuf.data[s]
      inc q
      inc s
  else:
    var q = oldLen
    if dist < length and length >= 16:
      var tmpl: array[32, byte]
      let per = min(dist, 32)
      for i in 0 ..< per:
        tmpl[i] = outBuf.data[start + i]
      var done = 0
      while done < length:
        let chunk = min(per, length - done)
        copyMem(addr outBuf.data[q], addr tmpl[0], chunk)
        q += chunk
        done += chunk
      while q < stop:
        outBuf.data[q] = outBuf.data[start + ((q - oldLen) mod dist)]
        inc q
    else:
      var s = start
      while q < stop:
        outBuf.data[q] = outBuf.data[s]
        inc q
        inc s

proc copyMatchInto(outBuf: var GrowBuf; dist, length: int; maxOut: uint64) =
  if dist <= 0 or dist > outBuf.len:
    raise packitCodec("Invalid back-reference distance")
  checkOut(outBuf.len, length, maxOut)
  let start = outBuf.len - dist
  let oldLen = outBuf.len
  let need = oldLen + length
  if need > outBuf.data.len:
    ensureCap(outBuf, need)
  copyMatchBody(outBuf, start, oldLen, length, dist)

proc inflateStoredInto(br: var FastBR; outBuf: var GrowBuf; maxOut: uint64) =
  alignByte(br)
  # Honour the padding: real bytes end at data.len-8.
  let realEnd = br.data.len - 8
  # After aligning, `pos - cnt/8` is the next unread byte.
  let at = br.pos - (br.cnt div 8)
  if at + 4 > realEnd:
    raise packitCodec("Truncated stored deflate block")
  let blen = int(br.data[at]) or (int(br.data[at + 1]) shl 8)
  let nlen = int(br.data[at + 2]) or (int(br.data[at + 3]) shl 8)
  if (blen xor 0xffff) != nlen:
    raise packitCodec("Invalid stored block length")
  if at + 4 + blen > realEnd:
    raise packitCodec("Truncated stored block data")
  checkOut(outBuf.len, blen, maxOut)
  let oldLen = outBuf.len
  ensureCap(outBuf, oldLen + blen)
  outBuf.len = oldLen + blen
  if blen > 0:
    copyMem(addr outBuf.data[oldLen], addr br.data[at + 4], blen)
  # Advance the bit reader past header+payload (exact reset: the
  # payload was consumed bytewise, nothing past it is buffered).
  br.pos = at + 4 + blen
  br.cnt = 0
  br.buf = 0

proc inflateBlockInto(br: var FastBR; outBuf: var GrowBuf;
                      tabs: FastBlockTables; maxOut: uint64) =
  # Hot loop: peek the 9-bit literal entry directly (no per-symbol
  # refill/needValue calls while the buffer is comfortably full).
  # Reserve output margin so literal stores avoid per-byte ensureCap.
  # Falls into decodeEntry for secondary/invalid entries & the tail.
  let litMask = (1'u64 shl LitBits) - 1'u64
  let distMask = (1'u64 shl DistBits) - 1'u64
  while true:
    # Reserve margin for one full symbol (literal or 258-byte match +
    # overlap tail). The common case skips ensureCap/copyMatchInto.
    if outBuf.data.len - outBuf.len < 280:
      let want = outBuf.len + 280
      if maxOut > 0'u64 and uint64(want) > maxOut:
        # Near the limit: grow only to the allowed max (+0 slack for
        # literal; matches will still go through checkOut).
        let allowed = int(maxOut)
        if outBuf.data.len < allowed:
          ensureCap(outBuf, allowed)
      else:
        ensureCap(outBuf, want)
    if br.cnt < 24:
      refill(br)
    if br.cnt >= LitBits:
      let e = tabs.lit.entries[int(br.buf and litMask)]
      if e != 0'u32 and (e and SubFlag) == 0'u32:
        let nbits = int(e and 0xff'u32)
        if nbits >= 1 and nbits <= 15 and
           (br.cnt >= 40 or br.availReal() >= nbits):
          dropN(br, nbits)
          if (e and InvalidFlag) != 0'u32:
            raise packitCodec("Invalid literal/length code")
          if (e and LitFlag) != 0'u32:
            checkOut(outBuf.len, 1, maxOut)
            outBuf.data[outBuf.len] = byte(e shr 16)
            inc outBuf.len
            # Emit a second literal in the same reload when possible.
            if br.cnt >= LitBits and outBuf.data.len - outBuf.len >= 1:
              let eLit2 = tabs.lit.entries[int(br.buf and litMask)]
              if eLit2 != 0'u32 and (eLit2 and SubFlag) == 0'u32 and
                 (eLit2 and LitFlag) != 0'u32 and (eLit2 and InvalidFlag) == 0'u32:
                let n2 = int(eLit2 and 0xff'u32)
                if n2 >= 1 and n2 <= 15 and (br.cnt >= 40 or br.availReal() >= n2):
                  dropN(br, n2)
                  checkOut(outBuf.len, 1, maxOut)
                  outBuf.data[outBuf.len] = byte(eLit2 shr 16)
                  inc outBuf.len
            continue
          if (e and EobFlag) != 0'u32:
            break
          # length match: extra bits + distance (fast peek too)
          let length = int(e shr 16) + br.readN(int((e shr 8) and 0xff'u32))
          if br.cnt < 24:
            refill(br)
          let d = tabs.dist.entries[int(br.buf and distMask)]
          if d != 0'u32 and (d and SubFlag) == 0'u32:
            let dbits = int(d and 0xff'u32)
            if dbits >= 1 and dbits <= 15 and
               (br.cnt >= 40 or br.availReal() >= dbits):
              dropN(br, dbits)
              if (d and InvalidFlag) != 0'u32:
                raise packitCodec("Invalid distance code")
              let dist = int(d shr 16) + br.readN(int((d shr 8) and 0xff'u32))
              if dist <= 0 or dist > outBuf.len:
                raise packitCodec("Invalid back-reference distance")
              checkOut(outBuf.len, length, maxOut)
              let start = outBuf.len - dist
              let oldLen = outBuf.len
              if oldLen + length <= outBuf.data.len:
                copyMatchBody(outBuf, start, oldLen, length, dist)
              else:
                copyMatchInto(outBuf, dist, length, maxOut)
              continue
          # fall through to the checked decoder for distances
          let d2 = decodeEntry(br, tabs.dist, "distance")
          if (d2 and InvalidFlag) != 0'u32:
            raise packitCodec("Invalid distance code")
          let dist2 = int(d2 shr 16) + br.readN(int((d2 shr 8) and 0xff'u32))
          copyMatchInto(outBuf, dist2, length, maxOut)
          continue
    # Slow/checked path (tail, secondary tables, invalid entries).
    let e2 = decodeEntry(br, tabs.lit, "literal/length")
    if (e2 and InvalidFlag) != 0'u32:
      raise packitCodec("Invalid literal/length code")
    if (e2 and LitFlag) != 0'u32:
      checkOut(outBuf.len, 1, maxOut)
      if outBuf.len >= outBuf.data.len:
        ensureCap(outBuf, outBuf.len + 1)
      outBuf.data[outBuf.len] = byte(e2 shr 16)
      inc outBuf.len
    elif (e2 and EobFlag) != 0'u32:
      break
    elif e2 == 0'u32:
      raise packitCodec("Invalid literal/length code")
    else:
      let length = int(e2 shr 16) + br.readN(int((e2 shr 8) and 0xff'u32))
      let d = decodeEntry(br, tabs.dist, "distance")
      if (d and InvalidFlag) != 0'u32:
        raise packitCodec("Invalid distance code")
      let dist = int(d shr 16) + br.readN(int((d shr 8) and 0xff'u32))
      copyMatchInto(outBuf, dist, length, maxOut)

proc inflateFastConsumed*(input: openArray[byte];
                          maxOut: uint64 = 0'u64): tuple[output: seq[byte], consumed: int] {.gcsafe.} =
  ## Decompress a raw DEFLATE stream (fast tables, safe checks).
  if input.len == 0:
    return (@[], 0)
  # The 8-byte load trick assumes a little-endian host.
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateFast requires a little-endian host")
  var br = initFastBR(input)
  var gb = GrowBuf(data: @[], len: 0)
  if input.len > 4096:
    # ~290:1 worst-case expansion is unrealistic for real data;
    # 32x input (capped 64 MiB) removes nearly all reallocations.
    gb.data = newSeqUninit[byte](min(input.len * 32, 1 shl 26))
  var finalBlock = false
  var fixedPair: FastBlockTables
  var haveFixed = false
  while not finalBlock:
    finalBlock = br.readN(1) == 1
    let btype = br.readN(2)
    case btype
    of 0:
      inflateStoredInto(br, gb, maxOut)
    of 1:
      if not haveFixed:
        fixedPair = buildFixedFastPair()
        haveFixed = true
      inflateBlockInto(br, gb, fixedPair, maxOut)
    of 2:
      let tabs = buildFastPair(br)
      inflateBlockInto(br, gb, tabs, maxOut)
    else:
      raise packitCodec("Invalid deflate block type")
  if gb.data.len == 0:
    gb.data = newSeqUninit[byte](gb.len)
  gb.data.setLen(gb.len)
  (gb.data, consumedBytes(br, input.len))

type
  FastBlockState* = object
    ## Persistent decoder state across blocks: one bit-reader and one
    ## output window, shared by every caller (no duplicate buffer
    ## contracts). Meaning is exact:
    ##   pos: next byte NOT yet loaded into `buf`
    ##   buf: valid bits, LSB-first (DEFLATE order), real bits only
    ##   cnt: number of valid bits in `buf`
    ##   window: decompressed bytes; the tail beyond 32 KiB is the
    ##           current block's output, the head is match history.
    ## After a block, unread bits stay in `buf` and the next block
    ## keeps reading from this same state (no byte rounding).
    pos*: int
    buf*: uint64
    cnt*: int
    window*: GrowBuf

proc initFastBlockState*(): FastBlockState {.gcsafe.} =
  FastBlockState(pos: 0, buf: 0'u64, cnt: 0,
                 window: GrowBuf(data: @[], len: 0))

proc compactWindow*(state: var FastBlockState; keep: int) {.gcsafe.} =
  ## Keep only the last `keep` output bytes (match history) in place.
  if state.window.len > keep:
    let drop = state.window.len - keep
    copyMem(addr state.window.data[0], addr state.window.data[drop], keep)
    state.window.len = keep

proc inflateFastBlock*(input: openArray[byte]; state: var FastBlockState;
                       maxOut: uint64 = 0'u64):
    tuple[producedStart: int, isFinal: bool] {.gcsafe.} =
  ## Decode exactly ONE deflate block from `input` continuing at
  ## `state` (bit-reader cursor + window). Output is appended to
  ## `state.window`; `producedStart` is its first new byte so the
  ## caller can consume `window[producedStart ..< window.len]`.
  ## `isFinal` is BFINAL. The caller owns history trimming
  ## (`compactWindow`).
  ##
  ## Raises PackitCodecError on truncated/corrupt input, so callers
  ## can retry with more input (the incremental stream contract).
  ## On error `state` may be partially advanced: callers must
  ## snapshot it before the attempt and restore on retry.
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateFast requires a little-endian host")
  if state.pos < 0 or state.pos > input.len:
    raise packitCodec("Invalid inflate position")
  var br = initFastBR(input)
  br.pos = state.pos
  br.buf = state.buf
  br.cnt = state.cnt
  result.producedStart = state.window.len
  let isFinal = br.readN(1) == 1
  let btype = br.readN(2)
  case btype
  of 0:
    inflateStoredInto(br, state.window, maxOut)
  of 1:
    inflateBlockInto(br, state.window, buildFixedFastPair(), maxOut)
  of 2:
    let tabs = buildFastPair(br)
    inflateBlockInto(br, state.window, tabs, maxOut)
  else:
    raise packitCodec("Invalid deflate block type")
  # Persist the reader and window state for the next block.
  state.pos = br.pos
  state.buf = br.buf
  state.cnt = br.cnt
  result.isFinal = isFinal

proc inflateFast*(input: openArray[byte]; maxOut: uint64 = 0'u64): seq[byte] {.gcsafe.} =
  ## Decompress a raw DEFLATE stream (fast tables, safe checks).
  inflateFastConsumed(input, maxOut).output

# ------------------------------------------------------------------
# Sink variant: same core, output streamed through `sink` with a
# 32 KiB history window (mirrors deflate_inflate.InflateState
# semantics without importing it — keeps this module standalone).
# ------------------------------------------------------------------

proc inflateFastToSinkConsumed*(input: openArray[byte]; sink: DataSink;
                                maxOut: uint64 = 0'u64): tuple[written: uint64, consumed: int] =
  ## Decompress to `sink`, reporting consumed input bytes. Only a
  ## 32 KiB history window and a small pending buffer are retained.
  if input.len == 0:
    return (0'u64, 0)
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateFast requires a little-endian host")
  var all: seq[byte] = @[]   # history window (last 32 KiB + pending)
  var pending: seq[byte] = @[]
  var total: uint64 = 0
  proc emitChunk(data: openArray[byte]) =
    if data.len == 0:
      return
    if maxOut > 0'u64 and total + uint64(data.len) > maxOut:
      raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
    pending.add(data)
    inc total, uint64(data.len)
    if pending.len >= 16 * 1024:
      sink(pending)
      pending.setLen(0)

  var br = initFastBR(input)
  var finalBlock = false
  # Block decoder writing into `pending`/`total` via a local outBuf
  # that backs the match window: reuse `all` as the window source.
  proc blockInto(tabs: FastBlockTables) =
    while true:
      let e = decodeEntry(br, tabs.lit, "literal/length")
      if (e and InvalidFlag) != 0'u32:
        raise packitCodec("Invalid literal/length code")
      if (e and LitFlag) != 0'u32:
        if maxOut > 0'u64 and total + 1'u64 > maxOut:
          raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
        all.add(byte(e shr 16))
        pending.add(byte(e shr 16))
        inc total
        if pending.len >= 16 * 1024:
          sink(pending)
          pending.setLen(0)
        if all.len > 32 * 1024 * 8:
          all = all[all.len - 32 * 1024 ..< all.len]
      elif (e and EobFlag) != 0'u32:
        break
      elif e == 0'u32:
        raise packitCodec("Invalid literal/length code")
      else:
        let length = int(e shr 16) + br.readN(int((e shr 8) and 0xff'u32))
        let d = decodeEntry(br, tabs.dist, "distance")
        if (d and InvalidFlag) != 0'u32:
          raise packitCodec("Invalid distance code")
        let dist = int(d shr 16) + br.readN(int((d shr 8) and 0xff'u32))
        if dist <= 0 or dist > all.len:
          raise packitCodec("Invalid back-reference distance")
        if maxOut > 0'u64 and total + uint64(length) > maxOut:
          raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
        var m = newSeq[byte](length)
        let start = all.len - dist
        if dist >= length:
          copyMem(addr m[0], addr all[start], length)
        else:
          # Overlapping match: bytes past `dist` come from `m` itself.
          for i in 0 ..< length:
            m[i] = if i < dist: all[start + i] else: m[i - dist]
        all.add(m)
        emitChunk(m)
        if all.len > 32 * 1024 * 8:
          all = all[all.len - 32 * 1024 ..< all.len]

  while not finalBlock:
    finalBlock = br.readN(1) == 1
    let btype = br.readN(2)
    case btype
    of 0:
      # Stored: materialise into `all`/`pending` like appendOutput.
      alignByte(br)
      let realEnd = br.data.len - 8
      let at = br.pos - (br.cnt div 8)
      if at + 4 > realEnd:
        raise packitCodec("Truncated stored deflate block")
      let blen = int(br.data[at]) or (int(br.data[at + 1]) shl 8)
      let nlen = int(br.data[at + 2]) or (int(br.data[at + 3]) shl 8)
      if (blen xor 0xffff) != nlen:
        raise packitCodec("Invalid stored block length")
      if at + 4 + blen > realEnd:
        raise packitCodec("Truncated stored block data")
      if maxOut > 0'u64 and total + uint64(blen) > maxOut:
        raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
      let chunk = br.data[at + 4 ..< at + 4 + blen]
      all.add(chunk)
      emitChunk(chunk)
      br.pos = at + 4 + blen
      br.cnt = 0
      br.buf = 0
    of 1:
      blockInto(FixedFastPair)
    of 2:
      blockInto(buildFastPair(br))
    else:
      raise packitCodec("Invalid deflate block type")
  if pending.len > 0:
    sink(pending)
  (total, consumedBytes(br, input.len))

proc inflateFastToSink*(input: openArray[byte]; sink: DataSink;
                        maxOut: uint64 = 0'u64): uint64 =
  ## Decompress to `sink` (fast tables, safe checks).
  inflateFastToSinkConsumed(input, sink, maxOut).written
