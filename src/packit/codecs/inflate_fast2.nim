## Experimental fast DEFLATE inflate (plan v3.1, Task 1d).
##
## Parallel to `inflate_fast.nim`: zero-padded input, 64-bit LSB bit
## buffer refilled without per-byte bounds checks in the hot loop,
## overread detected once per block boundary / at end. Untrusted input:
## all validation failures raise PackitCodecError/PackitLimitError
## (never assert).
##
## Fast loop follows libdeflate: table entries carry extra-bit counts
## and exceptional/literal flags, the next litlen entry is preloaded,
## up to three fast literals are emitted per refill, and matches use
## unrolled word copies (`dist == 1` RLE, stepped copies for 2..7).
## Decode tables are reusable across blocks (preallocated storage).
## API: `inflateFast2` / `inflateFast2Into` (known output size).
## Not wired as default until integration and the remaining tests/benches
## pass.

import ../errors
import ./codec_base

# All untrusted-input checks in this module are explicit Packit errors.
# Disable Nim's implicit bound/overflow checks so the hot decode loop is
# not penalized by compiler-generated traps on validated arithmetic.
{.push boundChecks: off, overflowChecks: off, rangeChecks: off.}

const
  LitFlag* = 1'u32 shl 31
  ExcFlag* = 1'u32 shl 15
  SubFlag* = 1'u32 shl 14
  EobFlag* = 1'u32 shl 13
  InvalidFlag* = 1'u32 shl 12
  InvalidEntry* = ExcFlag or InvalidFlag
  LitBits* = 11
  DistBits* = 8
  PreBits* = 7
  LitEnough = 2048 + 288 * 16
  DistEnough = 256 + 32 * 128
  PreEnough = 128
  LBase* = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258]
  LExt*  = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
  DBase* = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577]
  DExt*  = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]
  CodeLenOrder* = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]
  BitMasks* = block:
    var a: array[32, uint32]
    for i in 0 .. 31:
      a[i] = uint32((1'u64 shl i) - 1'u64)
    a
  Reverse8 = block:
    var a: array[256, uint8]
    for i in 0 .. 255:
      var r = 0'u8
      for b in 0 .. 7:
        if (i and (1 shl b)) != 0:
          r = r or (1'u8 shl (7 - b))
      a[i] = r
    a

type
  Fast2Table* = object
    bits*: int
    entries*: seq[uint32]   # main table followed by subtables
    empty*: bool

  Fast2Tables* = object
    lit*: Fast2Table
    dist*: Fast2Table
    pre*: Fast2Table

  BR2 = object
    pos: int      # next byte to load
    buf: uint64
    cnt: int      # bits in buf
    inEnd: int    # real input length (without padding)

proc makePaddedInput(input: openArray[byte]): seq[byte] =
  ## Copy the input and append 64 zero bytes for unchecked 8-byte refills.
  if input.len > high(int) - 64:
    raise packitCodec("Input too large")
  result = newSeqUninit[byte](input.len + 64)
  if input.len > 0:
    copyMem(addr result[0], unsafeAddr input[0], input.len)
  zeroMem(addr result[input.len], 64)

template refill(br: var BR2; ip: ptr UncheckedArray[byte]) =
  # Refill from zero-padded input (+64 bytes allocated by caller).
  # Unconditional 8-byte load is safe while pos is within the padded
  # region; past it we feed zero bytes. Real overread is detected by
  # checkOverread() at block/end boundaries (explicit PackitCodecError,
  # never assert).
  var w: uint64
  let p = br.pos
  if p + 8 <= br.inEnd + 64:
    copyMem(addr w, addr ip[p], 8)
  else:
    w = 0'u64
  br.buf = br.buf or (w shl br.cnt)
  br.pos = p + ((63 - br.cnt) shr 3)
  br.cnt = br.cnt or 56

template drop(br: var BR2; n: int) =
  br.buf = br.buf shr n
  br.cnt -= n

proc takeBits(br: var BR2; n: int): int {.inline.} =
  result = int(br.buf and ((1'u64 shl n) - 1'u64))
  drop(br, n)

proc need(br: var BR2; ip: ptr UncheckedArray[byte]; n: int) {.inline.} =
  if br.cnt < n:
    refill(br, ip)
    if br.cnt < n:
      raise packitCodec("Unexpected end of deflate stream")

proc checkOverread(br: BR2) {.inline.} =
  # After refill, pos may be up to inEnd+8; consumed real bytes are
  # pos - (cnt div 8). More than inEnd means we read past real input.
  let consumed = br.pos - (br.cnt div 8)
  if consumed > br.inEnd:
    raise packitCodec("Unexpected end of deflate stream")

proc payload(kind, s: int): uint32 =
  # Static entry part before the codeword length is added. Length and
  # distance entries keep their extra-bit count in the low byte so
  # makeEntry() can turn it into codeLen+extra with the codeword length
  # in bits 8..11.
  if kind == 0:
    if s < 256: LitFlag or (uint32(s) shl 16)
    elif s == 256: ExcFlag or EobFlag
    elif s <= 285:
      let i = s - 257
      (uint32(LBase[i]) shl 16) or uint32(LExt[i])
    else: InvalidEntry
  elif kind == 1:
    if s < 30:
      (uint32(DBase[s]) shl 16) or uint32(DExt[s])
    else: InvalidEntry
  else:
    uint32(s) shl 16

proc makeEntry(p: uint32; codeLen: int): uint32 {.inline.} =
  # Low byte: codeLen + extra bits (bits consumed for the whole entry).
  # Bits 8..11: codeword length (used as the shift for extra bits).
  p + (uint32(codeLen) shl 8) + uint32(codeLen)

proc reverseCode(c, l: int): int {.inline.} =
  ((int(Reverse8[c and 0xff]) shl 8) or
   int(Reverse8[(c shr 8) and 0x7f])) shr (16 - l)

proc initTables*(tabs: var Fast2Tables) =
  tabs.lit.bits = LitBits
  tabs.lit.entries = newSeqUninit[uint32](LitEnough)
  tabs.lit.empty = false
  tabs.dist.bits = DistBits
  tabs.dist.entries = newSeqUninit[uint32](DistEnough)
  tabs.dist.empty = false
  tabs.pre.bits = PreBits
  tabs.pre.entries = newSeqUninit[uint32](PreEnough)
  tabs.pre.empty = false

proc buildTable*(t: var Fast2Table; lens: openArray[int]; tableBits, kind: int) =
  if lens.len == 0:
    raise packitCodec("Empty Huffman alphabet")
  if lens.len > 320:
    raise packitCodec("Huffman alphabet too large")
  if tableBits < 1 or tableBits > 12:
    raise packitCodec("Invalid Huffman table width")
  let mainLen = 1 shl tableBits
  if t.entries.len < mainLen:
    raise packitCodec("Huffman table storage too small")
  var count: array[16, int]
  var maxLen = 0
  var nonZero = 0
  for l in lens:
    if l < 0 or l > 15:
      raise packitCodec("Invalid Huffman code length")
    inc count[l]
    if l > maxLen: maxLen = l
    if l > 0: inc nonZero
  count[0] = 0
  t.bits = tableBits
  t.empty = false
  if maxLen == 0:
    for i in 0 ..< mainLen:
      t.entries[i] = InvalidEntry
    t.empty = true
    return
  var nextc: array[16, int]
  var code = 0
  for bits in 1..15:
    code = (code + count[bits - 1]) shl 1
    nextc[bits] = code
  var left = 1 shl 15
  for bits in 1..15:
    left -= count[bits] shl (15 - bits)
  if left < 0:
    raise packitCodec("Oversubscribed Huffman tree")
  if left != 0 and nonZero > 1:
    raise packitCodec("Incomplete Huffman tree")
  if nonZero == 1 and left != (1 shl 14):
    raise packitCodec("Incomplete Huffman tree")
  if nonZero == 1:
    # Single 1-bit code covers only half of the primary table.
    for i in 0 ..< mainLen:
      t.entries[i] = InvalidEntry
    var singleSym = 0
    while singleSym < lens.len and lens[singleSym] == 0:
      inc singleSym
    if singleSym >= lens.len or lens[singleSym] != 1:
      raise packitCodec("Invalid Huffman code")
    let fill = makeEntry(payload(kind, singleSym), 1)
    var i = 0
    while i < mainLen:
      t.entries[i] = fill
      i += 2
    return
  # Sort nonzero symbols by length, then symbol value. Within each length
  # this matches the canonical code assignment order from nextc[].
  var sorted {.noinit.}: array[320, int]
  var start: array[16, int]
  var acc = 0
  for l in 1..15:
    start[l] = acc
    acc += count[l]
  var cur = start
  for sym in 0 ..< lens.len:
    let l = lens[sym]
    if l > 0:
      sorted[cur[l]] = sym
      inc cur[l]
  # Fill the primary table by incrementally doubling it as the codeword
  # length grows; each short codeword writes one entry, and the doubling
  # copies replicate it for all longer prefixes.
  var sortedIdx = 0
  var tableSize = 1
  let shortMax = min(maxLen, tableBits)
  for l in 1..shortMax:
    let target = 1 shl l
    while tableSize < target:
      copyMem(addr t.entries[tableSize], addr t.entries[0],
              tableSize * sizeof(uint32))
      tableSize = tableSize shl 1
    for _ in 0 ..< count[l]:
      let sym = sorted[sortedIdx]; inc sortedIdx
      let c = nextc[l]
      if c >= (1 shl l):
        raise packitCodec("Invalid Huffman code assignment")
      inc nextc[l]
      let r = reverseCode(c, l)
      t.entries[r] = makeEntry(payload(kind, sym), l)
  while tableSize < mainLen:
    copyMem(addr t.entries[tableSize], addr t.entries[0],
            tableSize * sizeof(uint32))
    tableSize = tableSize shl 1
  let subBits = maxLen - tableBits
  var used = mainLen
  var subPrefix {.noinit.}: array[320, int]
  var subBaseArr {.noinit.}: array[320, int]
  var numSub = 0
  for k in sortedIdx ..< nonZero:
    let sym = sorted[k]
    let l = lens[sym]
    let c = nextc[l]
    if c >= (1 shl l):
      raise packitCodec("Invalid Huffman code assignment")
    inc nextc[l]
    let r = reverseCode(c, l)
    let p = payload(kind, sym)
    if subBits < 1 or subBits > 7:
      raise packitCodec("Huffman subtable too large")
    let pre = r and (mainLen - 1)
    var base = -1
    var subIdx = 0
    while subIdx < numSub:
      if subPrefix[subIdx] == pre:
        base = subBaseArr[subIdx]
        break
      inc subIdx
    if base < 0:
      if numSub >= subPrefix.len:
        raise packitCodec("Huffman subtable too large")
      base = used
      if base < 0 or base > 0xffff or base + (1 shl subBits) > t.entries.len:
        raise packitCodec("Huffman subtable too large")
      used = base + (1 shl subBits)
      subPrefix[numSub] = pre
      subBaseArr[numSub] = base
      inc numSub
      t.entries[pre] = SubFlag or ExcFlag or
                       (uint32(base) shl 16) or
                       (uint32(subBits) shl 8) or uint32(tableBits)
    else:
      if subBits < 1 or subBits > 7 or base < 0 or
         base + (1 shl subBits) > used:
        raise packitCodec("Invalid Huffman subtable")
    let rem = l - tableBits
    if rem < 1 or rem > subBits:
      raise packitCodec("Huffman code exceeds subtable")
    let top = (r shr tableBits) and ((1 shl subBits) - 1)
    let fill = makeEntry(p, rem)
    let step = 1 shl rem
    var i = top
    let limit = 1 shl subBits
    while i < limit:
      let idx = base + i
      if idx < 0 or idx >= used:
        raise packitCodec("Huffman subtable index out of range")
      t.entries[idx] = fill
      i += step

proc buildFixedTables*(tabs: var Fast2Tables) =
  var litLens: array[288, int]
  for i in 0 ..< 144: litLens[i] = 8
  for i in 144 ..< 256: litLens[i] = 9
  for i in 256 ..< 280: litLens[i] = 7
  for i in 280 ..< 288: litLens[i] = 8
  var distLens: array[32, int]
  for i in 0 ..< 32: distLens[i] = 5
  buildTable(tabs.lit, litLens, LitBits, 0)
  buildTable(tabs.dist, distLens, DistBits, 1)

proc decodeSym(br: var BR2; ip: ptr UncheckedArray[byte]; t: Fast2Table; what: string): uint32 {.inline.} =
  ## Decode one symbol, consuming only its codeword bits. The returned
  ## entry keeps its extra-bit count in (lowByte - codeLen); the extra
  ## bits themselves remain at the low end of br.buf.
  if t.empty:
    raise packitCodec("Empty Huffman tree (" & what & ")")
  if br.cnt < t.bits:
    refill(br, ip)
  var e = t.entries[int(br.buf and ((1'u64 shl t.bits) - 1'u64))]
  if (e and ExcFlag) != 0'u32:
    if (e and SubFlag) != 0'u32:
      let tb = int(e and 0xff'u32)
      if tb < 1 or tb > 12 or tb != t.bits:
        raise packitCodec("Invalid Huffman subtable (" & what & ")")
      drop(br, tb)
      let sb = int((e shr 8) and 0xf'u32)
      if sb < 1 or sb > 7:
        raise packitCodec("Invalid Huffman subtable (" & what & ")")
      if br.cnt < sb:
        refill(br, ip)
      let base = int(e shr 16)
      let subIdx = base + int(br.buf and ((1'u64 shl sb) - 1'u64))
      if base < 0 or subIdx < 0 or subIdx >= t.entries.len:
        raise packitCodec("Invalid Huffman subtable index (" & what & ")")
      e = t.entries[subIdx]
      if (e and ExcFlag) != 0'u32:
        if (e and SubFlag) != 0'u32:
          raise packitCodec("Invalid Huffman subtable (" & what & ")")
        if (e and InvalidFlag) != 0'u32 or (e and EobFlag) == 0'u32:
          raise packitCodec("Invalid Huffman code (" & what & ")")
        let cl = int((e shr 8) and 0xf'u32)
        let n = int(e and 0xff'u32)
        if cl < 1 or cl > 15 or n != cl:
          raise packitCodec("Invalid Huffman code (" & what & ")")
        drop(br, n)
        return e
      let codeLen = int((e shr 8) and 0xf'u32)
      let total = int(e and 0xff'u32)
      if codeLen < 1 or codeLen > sb or total < codeLen:
        raise packitCodec("Invalid Huffman code (" & what & ")")
      drop(br, codeLen)
      return e
    if (e and InvalidFlag) != 0'u32 or (e and EobFlag) == 0'u32:
      raise packitCodec("Invalid Huffman code (" & what & ")")
    let cl = int((e shr 8) and 0xf'u32)
    let n = int(e and 0xff'u32)
    if cl < 1 or cl > 15 or n != cl:
      raise packitCodec("Invalid Huffman code (" & what & ")")
    drop(br, n)
    return e
  let codeLen = int((e shr 8) and 0xf'u32)
  let total = int(e and 0xff'u32)
  if codeLen < 1 or codeLen > t.bits or total < codeLen:
    raise packitCodec("Invalid Huffman code length (" & what & ")")
  drop(br, codeLen)
  e

proc buildDynamicTables(br: var BR2; ip: ptr UncheckedArray[byte];
                        tabs: var Fast2Tables) =
  need(br, ip, 14)
  let hlit = takeBits(br, 5) + 257
  let hdist = takeBits(br, 5) + 1
  let hclen = takeBits(br, 4) + 4
  if hlit > 288 or hdist > 32:
    raise packitCodec("Invalid dynamic Huffman header")
  var clLens: array[19, int]
  for i in 0 ..< hclen:
    need(br, ip, 3)
    clLens[CodeLenOrder[i]] = takeBits(br, 3)
  buildTable(tabs.pre, clLens, PreBits, 2)
  var lens {.noinit.}: array[320, int]
  let numLens = hlit + hdist
  var i = 0
  while i < numLens:
    if br.cnt < 15:
      refill(br, ip)
    let e = decodeSym(br, ip, tabs.pre, "code-length")
    let s = int(e shr 16)
    if s <= 15:
      lens[i] = s; inc i
    elif s == 16:
      if i == 0:
        raise packitCodec("Invalid deflate code length repeat")
      need(br, ip, 2)
      let rep = 3 + takeBits(br, 2)
      if i + rep > numLens:
        raise packitCodec("Code length repeat exceeds alphabet")
      let prev = lens[i - 1]
      for _ in 0 ..< rep:
        lens[i] = prev; inc i
    elif s == 17:
      need(br, ip, 3)
      let rep = 3 + takeBits(br, 3)
      if i + rep > numLens:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0; inc i
    elif s == 18:
      need(br, ip, 7)
      let rep = 11 + takeBits(br, 7)
      if i + rep > numLens:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0; inc i
    else:
      raise packitCodec("Invalid code length symbol")
  buildTable(tabs.lit, lens.toOpenArray(0, hlit - 1), LitBits, 0)
  buildTable(tabs.dist, lens.toOpenArray(hlit, numLens - 1), DistBits, 1)

proc copyMatchFast*(op: ptr UncheckedArray[byte]; o: int;
                   dist, length: int): int {.inline.} =
  # Fast-loop match copy. Unrolls word copies like libdeflate and may
  # write past the match end; the caller's 320-byte output margin keeps
  # every overrun inside the logical buffer and it is overwritten before
  # becoming output. Preconditions: 1 <= dist <= o, length >= 3.
  var s = o - dist
  var q = o
  let stop = o + length
  if dist >= 8:
    var w: uint64
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += 8; q += 8
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += 8; q += 8
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += 8; q += 8
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += 8; q += 8
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += 8; q += 8
    while q < stop:
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += 8; q += 8
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += 8; q += 8
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += 8; q += 8
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += 8; q += 8
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += 8; q += 8
  elif dist == 1:
    let v = uint64(op[s]) * 0x0101010101010101'u64
    copyMem(addr op[q], unsafeAddr v, 8); q += 8
    copyMem(addr op[q], unsafeAddr v, 8); q += 8
    copyMem(addr op[q], unsafeAddr v, 8); q += 8
    copyMem(addr op[q], unsafeAddr v, 8); q += 8
    while q < stop:
      copyMem(addr op[q], unsafeAddr v, 8); q += 8
      copyMem(addr op[q], unsafeAddr v, 8); q += 8
      copyMem(addr op[q], unsafeAddr v, 8); q += 8
      copyMem(addr op[q], unsafeAddr v, 8); q += 8
  else:
    # dist 2..7: step by `dist` so each store's first `dist` bytes
    # are already valid pattern bytes.
    var w: uint64
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += dist; q += dist
    copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
    s += dist; q += dist
    while q < stop:
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += dist; q += dist
      copyMem(addr w, addr op[s], 8); copyMem(addr op[q], addr w, 8)
      s += dist; q += dist
  stop

proc copyMatch(op: ptr UncheckedArray[byte]; o: var int; dist, length, outLimit: int) {.inline.} =
  if dist <= 0 or dist > o:
    raise packitCodec("Invalid back-reference distance")
  if o + length > outLimit:
    raise packitCodec("Deflate output size mismatch")
  var s = o - dist
  let stop = o + length
  if dist >= 8:
    while o + 8 <= stop:
      var w: uint64
      copyMem(addr w, addr op[s], 8)
      copyMem(addr op[o], addr w, 8)
      o += 8; s += 8
    while o < stop:
      op[o] = op[s]; inc o; inc s
  else:
    # RLE-style small distances: byte copy is fine (dist<8 rare-ish).
    while o < stop:
      op[o] = op[s]; inc o; inc s

proc inflateStored(br: var BR2; ip: ptr UncheckedArray[byte];
                   op: ptr UncheckedArray[byte]; o: var int; outLimit: int) =
  # Discard bits to byte boundary.
  let dropBits = br.cnt and 7
  drop(br, dropBits)
  # Move pos back to next unread byte.
  br.pos = br.pos - (br.cnt div 8)
  br.buf = 0; br.cnt = 0
  if br.pos + 4 > br.inEnd:
    raise packitCodec("Truncated stored deflate block")
  let nlen = int(ip[br.pos]) or (int(ip[br.pos + 1]) shl 8)
  let ncompl = int(ip[br.pos + 2]) or (int(ip[br.pos + 3]) shl 8)
  if (nlen xor 0xffff) != ncompl:
    raise packitCodec("Invalid stored block length")
  br.pos += 4
  if br.pos + nlen > br.inEnd:
    raise packitCodec("Truncated stored block data")
  if o + nlen > outLimit:
    raise packitCodec("Deflate output size mismatch")
  if nlen > 0:
    copyMem(addr op[o], addr ip[br.pos], nlen)
  br.pos += nlen
  o += nlen

proc decodeBlock(br: var BR2; ip: ptr UncheckedArray[byte];
                 op: ptr UncheckedArray[byte]; o: var int;
                 outLimit: int; tabs: Fast2Tables) =
  let litMask = (1'u64 shl LitBits) - 1'u64
  let distMask = (1'u64 shl DistBits) - 1'u64
  # Keep the bit reader and output position in locals so the hot loop
  # does not reload/store them through the caller's BR2/o pointers.
  var buf = br.buf
  var cnt = br.cnt
  var inPos = br.pos
  var outPos = o
  let inEnd = br.inEnd
  template refillFast() =
    var w: uint64
    copyMem(addr w, addr ip[inPos], 8)
    buf = buf or (w shl cnt)
    inPos += (63 - cnt) shr 3
    cnt = cnt or 56
  template commitFast() =
    br.buf = buf
    br.cnt = cnt
    br.pos = inPos
    o = outPos
  # Fast loop: libdeflate-style preloaded litlen entry, unconditional
  # refill, and loop-condition bounds. Output margin 320 covers a max
  # match plus the copy overrun; input reads stay within the 64-byte
  # zero padding because the loop stops when pos reaches inEnd.
  let outFastEnd = outLimit - 320
  if not tabs.lit.empty and outPos <= outFastEnd and inPos < inEnd:
    refillFast()
    let litTab = cast[ptr UncheckedArray[uint32]](addr tabs.lit.entries[0])
    let distTab = cast[ptr UncheckedArray[uint32]](addr tabs.dist.entries[0])
    let litLen = tabs.lit.entries.len
    let distLen = tabs.dist.entries.len
    var e = litTab[int(buf and litMask)]
    while outPos <= outFastEnd and inPos < inEnd:
      var saved = uint32(buf)
      var total = int(e and 0xff'u32)
      buf = buf shr total
      cnt -= total
      if (e and LitFlag) != 0'u32:
        # Emit up to 3 fast literals per iteration; each next entry is
        # consumed speculatively and saved/total keep it usable if it
        # turns out to be a match or end-of-block.
        let litA = byte(e shr 16)
        e = litTab[int(buf and litMask)]
        saved = uint32(buf)
        total = int(e and 0xff'u32)
        buf = buf shr total
        cnt -= total
        op[outPos] = litA; inc outPos
        if (e and LitFlag) != 0'u32:
          let litB = byte(e shr 16)
          e = litTab[int(buf and litMask)]
          saved = uint32(buf)
          total = int(e and 0xff'u32)
          buf = buf shr total
          cnt -= total
          op[outPos] = litB; inc outPos
          if (e and LitFlag) != 0'u32:
            op[outPos] = byte(e shr 16); inc outPos
            e = litTab[int(buf and litMask)]
            refillFast()
            continue
      var length: int
      if (e and ExcFlag) != 0'u32:
        if (e and SubFlag) == 0'u32:
          if (e and EobFlag) != 0'u32:
            commitFast()
            return
          raise packitCodec("Invalid literal/length code")
        let sb = int((e shr 8) and 0xf'u32)
        if sb < 1 or sb > 7:
          raise packitCodec("Invalid Huffman subtable")
        let base = int(e shr 16)
        let idx = base + int(buf and ((1'u64 shl sb) - 1'u64))
        if base < 0 or idx < 0 or idx >= litLen:
          raise packitCodec("Invalid Huffman subtable index")
        e = litTab[idx]
        let subSaved = uint32(buf)
        let subTotal = int(e and 0xff'u32)
        let subCodeLen = int((e shr 8) and 0xf'u32)
        if subCodeLen < 1 or subCodeLen > 15 or subTotal < subCodeLen:
          raise packitCodec("Invalid Huffman code")
        buf = buf shr subTotal
        cnt -= subTotal
        if (e and LitFlag) != 0'u32:
          op[outPos] = byte(e shr 16); inc outPos
          e = litTab[int(buf and litMask)]
          refillFast()
          continue
        if (e and EobFlag) != 0'u32:
          commitFast()
          return
        if (e and ExcFlag) != 0'u32:
          raise packitCodec("Invalid literal/length code")
        length = int(e shr 16) +
          int((subSaved and BitMasks[subTotal]) shr subCodeLen)
      else:
        let codeLen = int((e shr 8) and 0xf'u32)
        length = int(e shr 16) +
          int((saved and BitMasks[total]) shr codeLen)
      # Keep enough real bits for the worst distance (subtable pointer +
      # 15-bit code + 13 extra bits) plus the next litlen table preload.
      if cnt < 38:
        refillFast()
      let d = distTab[int(buf and distMask)]
      var dist: int
      if (d and ExcFlag) == 0'u32:
        let dsaved = uint32(buf)
        let dtotal = int(d and 0xff'u32)
        let dcodeLen = int((d shr 8) and 0xf'u32)
        dist = int(d shr 16) +
          int((dsaved and BitMasks[dtotal]) shr dcodeLen)
        buf = buf shr dtotal
        cnt -= dtotal
      else:
        if (d and SubFlag) == 0'u32:
          raise packitCodec("Invalid distance code")
        let dsb = int((d shr 8) and 0xf'u32)
        if dsb < 1 or dsb > 7:
          raise packitCodec("Invalid Huffman subtable")
        let dtb = int(d and 0xff'u32)
        buf = buf shr dtb
        cnt -= dtb
        let dbase = int(d shr 16)
        let didx = dbase + int(buf and ((1'u64 shl dsb) - 1'u64))
        if dbase < 0 or didx < 0 or didx >= distLen:
          raise packitCodec("Invalid Huffman subtable index")
        let d2 = distTab[didx]
        if (d2 and ExcFlag) != 0'u32:
          raise packitCodec("Invalid distance code")
        let dsaved = uint32(buf)
        let dtotal = int(d2 and 0xff'u32)
        let dcodeLen = int((d2 shr 8) and 0xf'u32)
        if dcodeLen < 1 or dcodeLen > 15 or dtotal < dcodeLen:
          raise packitCodec("Invalid distance code")
        dist = int(d2 shr 16) +
          int((dsaved and BitMasks[dtotal]) shr dcodeLen)
        buf = buf shr dtotal
        cnt -= dtotal
      if dist <= 0 or dist > outPos:
        raise packitCodec("Invalid back-reference distance")
      e = litTab[int(buf and litMask)]
      refillFast()
      outPos = copyMatchFast(op, outPos, dist, length)
    commitFast()

  # Checked tail loop (output limit reached, secondary tables after the
  # fast loop, or near end of input).
  while true:
    need(br, ip, 1)
    let e = decodeSym(br, ip, tabs.lit, "literal/length")
    if (e and LitFlag) != 0'u32:
      if o >= outLimit:
        raise packitCodec("Deflate output size mismatch")
      op[o] = byte(e shr 16); inc o
      continue
    if (e and EobFlag) != 0'u32:
      return
    if (e and ExcFlag) != 0'u32:
      raise packitCodec("Invalid literal/length code")
    let total = int(e and 0xff'u32)
    let codeLen = int((e shr 8) and 0xf'u32)
    let extra = total - codeLen
    if extra < 0 or extra > 5:
      raise packitCodec("Invalid literal/length code")
    need(br, ip, extra)
    let length = int(e shr 16) + takeBits(br, extra)
    let d = decodeSym(br, ip, tabs.dist, "distance")
    if (d and ExcFlag) != 0'u32:
      raise packitCodec("Invalid distance code")
    let dtotal = int(d and 0xff'u32)
    let dcodeLen = int((d shr 8) and 0xf'u32)
    let dextra = dtotal - dcodeLen
    if dextra < 0 or dextra > 13:
      raise packitCodec("Invalid distance code")
    need(br, ip, dextra)
    let dist = int(d shr 16) + takeBits(br, dextra)
    copyMatch(op, o, dist, length, outLimit)

proc inflateFast2*(input: openArray[byte]; expectedSize: int;
                    maxOut: uint64 = 0'u64): seq[byte] =
  ## Decompress raw DEFLATE into a buffer of known size.
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateFast2 requires a little-endian host")
  if expectedSize < 0:
    raise packitCodec("Invalid expected output size")
  if expectedSize > high(int) - 320:
    raise packitLimit("Decompressed size exceeds limit")
  if maxOut > 0'u64 and uint64(expectedSize) > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
  if uint64(expectedSize) > maxDeflateExpandedSize(input.len):
    raise packitCodec("Declared decompressed size exceeds maximum DEFLATE expansion for input")
  var padded = makePaddedInput(input)
  let ip = cast[ptr UncheckedArray[byte]](addr padded[0])
  var outBuf = newSeqUninit[byte](expectedSize + 320)
  let op = cast[ptr UncheckedArray[byte]](addr outBuf[0])
  var br = BR2(pos: 0, buf: 0'u64, cnt: 0, inEnd: input.len)
  var o = 0
  var tabs: Fast2Tables
  initTables(tabs)
  var tabsKind = -1
  var finalBlock = false
  while not finalBlock:
    refill(br, ip)
    finalBlock = takeBits(br, 1) == 1
    let btype = takeBits(br, 2)
    case btype
    of 0:
      inflateStored(br, ip, op, o, expectedSize)
    of 1:
      if tabsKind != 0:
        buildFixedTables(tabs)
        tabsKind = 0
      decodeBlock(br, ip, op, o, expectedSize, tabs)
      checkOverread(br)
    of 2:
      buildDynamicTables(br, ip, tabs)
      tabsKind = 1
      decodeBlock(br, ip, op, o, expectedSize, tabs)
      checkOverread(br)
    else:
      raise packitCodec("Invalid deflate block type")
  checkOverread(br)
  if o != expectedSize:
    raise packitCodec("Deflate output size mismatch")
  outBuf.setLen(o)
  outBuf

proc inflateFast2Into*(input: openArray[byte]; dst: var seq[byte];
                       expectedSize: int; maxOut: uint64 = 0'u64): int =
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateFast2 requires a little-endian host")
  if expectedSize < 0:
    raise packitCodec("Invalid expected output size")
  if expectedSize > high(int) - 320:
    raise packitLimit("Decompressed size exceeds limit")
  if maxOut > 0'u64 and uint64(expectedSize) > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
  if uint64(expectedSize) > maxDeflateExpandedSize(input.len):
    raise packitCodec("Declared decompressed size exceeds maximum DEFLATE expansion for input")
  if dst.len == 0:
    dst = newSeqUninit[byte](max(expectedSize, 1))
  elif dst.len < expectedSize:
    dst.setLen(expectedSize)
  var padded = makePaddedInput(input)
  let ip = cast[ptr UncheckedArray[byte]](addr padded[0])
  let op = cast[ptr UncheckedArray[byte]](addr dst[0])
  var br = BR2(pos: 0, buf: 0'u64, cnt: 0, inEnd: input.len)
  var o = 0
  var tabs: Fast2Tables
  initTables(tabs)
  var tabsKind = -1
  var finalBlock = false
  while not finalBlock:
    refill(br, ip)
    finalBlock = takeBits(br, 1) == 1
    let btype = takeBits(br, 2)
    case btype
    of 0:
      inflateStored(br, ip, op, o, expectedSize)
    of 1:
      if tabsKind != 0:
        buildFixedTables(tabs)
        tabsKind = 0
      decodeBlock(br, ip, op, o, expectedSize, tabs)
      checkOverread(br)
    of 2:
      buildDynamicTables(br, ip, tabs)
      tabsKind = 1
      decodeBlock(br, ip, op, o, expectedSize, tabs)
      checkOverread(br)
    else:
      raise packitCodec("Invalid deflate block type")
  checkOverread(br)
  if o != expectedSize:
    raise packitCodec("Deflate output size mismatch")
  dst.setLen(o)
  o

{.pop.}
