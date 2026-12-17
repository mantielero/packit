## Pure Nim DEFLATE (RFC 1951) compression.
##
## LZ77 greedy matching with fixed Huffman codes (BTYPE=01), plus stored
## blocks for level 0. `DeflateCompressor` compresses incrementally:
## each `compress` call emits one non-final fixed block, and `finish`
## emits the final block. Only a 32 KiB sliding window plus hash tables
## are retained between calls, so streaming writers never buffer the
## whole entry.

import ../types
import ../errors
import ./codec_base
import ./deflate_common
export deflate_common

# -----------------------------
# Bit writer (LSB-first)
# -----------------------------

type
  BitWriter* = object
    data*: seq[byte]
    outLen*: int         # valid bytes in `data` (capacity may be larger)
    bitBuf*: uint64      # 64-bit accumulator (never holds >= 64 bits)
    bitCount*: int

proc initBitWriter*(): BitWriter {.gcsafe.} =
  BitWriter(data: @[], outLen: 0, bitBuf: 0'u64, bitCount: 0)

proc ensureOutCap(bw: var BitWriter; need: int) {.inline.} =
  let req = bw.outLen + need
  if req <= bw.data.len:
    return
  var cap = bw.data.len
  if cap < 256:
    cap = 256
  while cap < req:
    cap = cap * 2
  bw.data.setLen(cap)

proc putByte*(bw: var BitWriter; b: byte) {.inline.} =
  bw.ensureOutCap(1)
  bw.data[bw.outLen] = b
  inc bw.outLen

proc putBytes*(bw: var BitWriter; src: openArray[byte]) {.inline.} =
  if src.len <= 0:
    return
  bw.ensureOutCap(src.len)
  copyMem(addr bw.data[bw.outLen], unsafeAddr src[0], src.len)
  inc bw.outLen, src.len

proc writeBits*(bw: var BitWriter; value: uint32; count: int) {.gcsafe.} =
  ## Write `count` low bits of `value` LSB-first.
  ##
  ## 64-bit accumulator: `count <= 32` and `bitCount < 8` after the
  ## flush below, so `bitCount + count <= 39 < 64` always.
  if count <= 0:
    return
  bw.bitBuf = bw.bitBuf or ((uint64(value) and ((1'u64 shl count) - 1'u64)) shl bw.bitCount)
  bw.bitCount += count
  if bw.bitCount >= 32:
    # Flush whole bytes in one word store; keep <32 bits buffered so
    # a 32-bit write always fits (bitCount <= 31 + 32 < 64).
    let nBytes = bw.bitCount div 8
    var word = bw.bitBuf
    bw.ensureOutCap(nBytes)
    copyMem(addr bw.data[bw.outLen], addr word, nBytes)
    inc bw.outLen, nBytes
    bw.bitBuf = bw.bitBuf shr (nBytes * 8)
    bw.bitCount -= nBytes * 8

proc reverseBits*(code: uint32; count: int): uint32 {.gcsafe.} =
  ## Reverse `count` bits of `code` (bit 0 <-> bit count-1).
  var v = 0'u32
  for i in 0 ..< count:
    if ((code shr (count - 1 - i)) and 1'u32) != 0'u32:
      v = v or (1'u32 shl i)
  v

proc writeBitsReversed*(bw: var BitWriter; code: uint32; count: int) {.gcsafe.} =
  ## Write a canonical Huffman code given as RFC bit-string integer.
  ## The stream must carry the bit string in left-to-right order, which means
  ## the reversed integer is emitted LSB-first.
  bw.writeBits(reverseBits(code, count), count)

proc alignToByte*(bw: var BitWriter) {.gcsafe.} =
  while bw.bitCount > 0:
    bw.putByte(byte(bw.bitBuf and 0xff'u64))
    bw.bitBuf = bw.bitBuf shr 8
    bw.bitCount = max(0, bw.bitCount - 8)
  bw.bitBuf = 0'u64

proc finish*(bw: var BitWriter): seq[byte] {.gcsafe.} =
  bw.alignToByte()
  bw.data.setLen(bw.outLen)
  bw.data

proc resetBitWriter*(bw: var BitWriter) {.gcsafe.} =
  ## Drop already-emitted bytes, keeping any partial byte in the bit buffer.
  bw.outLen = 0

# -----------------------------
# Fixed Huffman encoding tables
# -----------------------------

type
  HuffCode* = object
    code*: uint32
    len*: int

proc fixedLitCode*(sym: int): HuffCode {.gcsafe.} =
  ## Return canonical Huffman code for literal/length symbol.
  if sym >= 0 and sym <= 143:
    HuffCode(code: uint32(0x30 + sym), len: 8)
  elif sym >= 144 and sym <= 255:
    HuffCode(code: uint32(0x190 + (sym - 144)), len: 9)
  elif sym >= 256 and sym <= 279:
    HuffCode(code: uint32(sym - 256), len: 7)
  elif sym >= 280 and sym <= 287:
    HuffCode(code: uint32(0xC0 + (sym - 280)), len: 8)
  else:
    raise packitCodec("Invalid literal/length symbol: " & $sym)

proc fixedDistCode*(sym: int): HuffCode {.gcsafe.} =
  if sym < 0 or sym > 31:
    raise packitCodec("Invalid distance symbol: " & $sym)
  HuffCode(code: uint32(sym), len: 5)

const LenCodeTab = block:
  var tab: array[259, uint8]
  for L in 3 .. 258:
    var code = 0
    for c in 0 .. 28:
      let e = LengthTable[c]
      let hi = if c == 28: 258 else: e.baseLen + (1 shl e.extraBits) - 1
      if L >= e.baseLen and L <= hi and not (c == 27 and L == 258):
        code = c
    tab[L] = uint8(code)
  tab

const DistCodeTab = block:
  var tab: array[512, uint8]
  for i in 0 .. 511:
    let d = if i < 256: i + 1 else: ((i - 256) shl 7) + 1
    for c in 0 .. 29:
      let e = DistTable[c]
      if d >= e.baseDist and d <= e.baseDist + (1 shl e.extraBits) - 1:
        tab[i] = uint8(c)
  tab

proc findLengthCode*(length: int): (int, int, int) {.gcsafe.} =
  ## Return (code, extraBits, extraValue) for a match length.
  if length < 3 or length > 258:
    raise packitCodec("Invalid match length: " & $length)
  # O(1) lookup (LenCodeTab already maps 258 to the dedicated 285).
  let c = int(LenCodeTab[length])
  let e = LengthTable[c]
  (257 + c, e.extraBits, length - e.baseLen)

proc findDistCode*(dist: int): (int, int, int) {.gcsafe.} =
  ## Return (code, extraBits, extraValue) for a distance.
  if dist < 1 or dist > 32768:
    raise packitCodec("Invalid match distance: " & $dist)
  let c = int(if dist <= 256: DistCodeTab[dist - 1]
              else: DistCodeTab[256 + ((dist - 1) shr 7)])
  let e = DistTable[c]
  (c, e.extraBits, dist - e.baseDist)

proc emitLiteral*(bw: var BitWriter; b: byte) {.gcsafe.} =
  let hc = fixedLitCode(int(b))
  bw.writeBitsReversed(hc.code, hc.len)

proc emitEndOfBlock*(bw: var BitWriter) {.gcsafe.} =
  let hc = fixedLitCode(256)
  bw.writeBitsReversed(hc.code, hc.len)

proc emitLengthDistance*(bw: var BitWriter; length, dist: int) {.gcsafe.} =
  let (lcode, lExtraBits, lExtraVal) = findLengthCode(length)
  let lhc = fixedLitCode(lcode)
  bw.writeBitsReversed(lhc.code, lhc.len)
  if lExtraBits > 0:
    bw.writeBits(uint32(lExtraVal), lExtraBits)
  let (dcode, dExtraBits, dExtraVal) = findDistCode(dist)
  let dhc = fixedDistCode(dcode)
  bw.writeBitsReversed(dhc.code, dhc.len)
  if dExtraBits > 0:
    bw.writeBits(uint32(dExtraVal), dExtraBits)

# -----------------------------
# LZ77 compressor (greedy, hash chains)
# -----------------------------

const
  MaxWindow* = 32768
  MinMatch* = 3
  MaxMatch* = 258
  HashSize* = 1 shl 16 # 65536: fewer false chain collisions
                      # (perf on periodic text at equal size)

proc hash3*(data: openArray[byte]; pos: int): int {.inline, gcsafe.} =
  if pos + 2 >= data.len:
    return 0
  let v = (uint32(data[pos]) shl 16) xor (uint32(data[pos + 1]) shl 8) xor uint32(data[pos + 2])
  # Use high bits of the Knuth multiplicative hash for better 3-byte mixing.
  int(((v * 2654435761'u32) shr 17) and uint32(HashSize - 1))

proc hash4*(data: openArray[byte]; pos: int): int {.inline, gcsafe.} =
  ## 4-byte hash: fewer false chain hits than `hash3` at the same
  ## table size (used by the one-shot dynamic tokenizer).
  if pos + 3 >= data.len:
    return hash3(data, pos)
  var v: uint32
  copyMem(addr v, unsafeAddr data[pos], 4)
  int(((v * 2654435761'u32) shr 17) and uint32(HashSize - 1))

proc maxChainForLevel(level: int): int {.gcsafe.} =
  case level
  of 1: 4
  of 2: 8
  of 3: 16
  of 4: 32
  of 5: 64
  of 6: 128
  of 7: 256
  of 8: 1024
  else: 4096

proc deflateStored*(input: openArray[byte]): seq[byte] {.gcsafe.} =
  ## Emit stored (BTYPE=00) deflate blocks.
  var bw = initBitWriter()
  var pos = 0
  if input.len == 0:
    # One empty final stored block.
    bw.writeBits(1'u32, 1) # BFINAL
    bw.writeBits(0'u32, 2) # BTYPE=00
    bw.alignToByte()
    bw.putByte(0'u8); bw.putByte(0'u8) # LEN
    bw.putByte(0xff'u8); bw.putByte(0xff'u8) # NLEN
    return bw.finish()
  while pos < input.len:
    let remaining = input.len - pos
    let chunk = min(remaining, 65535)
    let isFinal = (pos + chunk) == input.len
    bw.writeBits(if isFinal: 1'u32 else: 0'u32, 1)
    bw.writeBits(0'u32, 2) # BTYPE=00
    bw.alignToByte()
    bw.putByte(byte(chunk and 0xff))
    bw.putByte(byte((chunk shr 8) and 0xff))
    let nlen = chunk xor 0xffff
    bw.putByte(byte(nlen and 0xff))
    bw.putByte(byte((nlen shr 8) and 0xff))
    if chunk > 0:
      bw.putBytes(input.toOpenArray(pos, pos + chunk - 1))
    pos += chunk
  bw.finish()

proc deflateFixed*(input: openArray[byte]; level: int): seq[byte] {.gcsafe.} =
  ## Compress using fixed Huffman (BTYPE=01) with greedy LZ77.
  var bw = initBitWriter()
  # Single final fixed block for simplicity.
  bw.writeBits(1'u32, 1) # BFINAL=1
  bw.writeBits(1'u32, 2) # BTYPE=01 fixed

  if input.len == 0:
    emitEndOfBlock(bw)
    return bw.finish()

  let maxChain = maxChainForLevel(level)

  # Hash table: head[hash] = latest pos, prev[pos & windowMask] = previous
  var head = newSeq[int](HashSize)
  for i in 0 ..< head.len:
    head[i] = -1
  var prev = newSeq[int](MaxWindow)
  for i in 0 ..< prev.len:
    prev[i] = -1

  var pos = 0
  let n = input.len
  while pos < n:
    var bestLen = 0
    var bestDist = 0
    if pos + MinMatch <= n:
      let h = hash3(input, pos)
      var candidate = head[h]
      # update head/prev for current pos
      prev[pos and (MaxWindow - 1)] = candidate
      head[h] = pos

      var tries = 0
      let maxM = min(MaxMatch, n - pos)
      while candidate >= 0 and (pos - candidate) <= MaxWindow and tries < maxChain:
        let dist = pos - candidate
        # quick check: only probe if we can beat current best
        if bestLen < maxM and (candidate + bestLen) < n and input[candidate + bestLen] == input[pos + bestLen]:
          var m = 0
          while m < maxM and input[candidate + m] == input[pos + m]:
            inc m
          if m > bestLen:
            bestLen = m
            bestDist = dist
            if bestLen == MaxMatch:
              break
        elif bestLen == 0:
          var m = 0
          while m < maxM and input[candidate + m] == input[pos + m]:
            inc m
          if m > bestLen:
            bestLen = m
            bestDist = dist
            if bestLen == MaxMatch:
              break
        candidate = prev[candidate and (MaxWindow - 1)]
        inc tries
    else:
      # Too close to end for a match; just emit literals.
      discard

    if bestLen >= MinMatch and bestDist > 0:
      emitLengthDistance(bw, bestLen, bestDist)
      # Insert intervening positions into hash (skip pos 0? already inserted)
      var i = 1
      while i < bestLen and pos + i + MinMatch <= n:
        let p = pos + i
        let hh = hash3(input, p)
        prev[p and (MaxWindow - 1)] = head[hh]
        head[hh] = p
        inc i
      pos += bestLen
    else:
      emitLiteral(bw, input[pos])
      # if we didn't insert pos into hash earlier (because pos+MinMatch > n)
      if pos + MinMatch > n:
        # no-op
        discard
      inc pos

  emitEndOfBlock(bw)
  bw.finish()

proc deflateCompress*(input: openArray[byte]; level: int = 6): seq[byte] {.gcsafe.} =
  ## Compress bytes into a raw deflate stream (fixed Huffman).
  ##
  ## Kept as the fixed-only baseline; `deflateDynCompress`
  ## (`deflate_dyn`, Task B) is the size-aware path the codec
  ## facade selects for levels 1..9.
  let lvl = if level < 0: 0 elif level > 9: 9 else: level
  if lvl == 0:
    return deflateStored(input)
  deflateFixed(input, lvl)

# -----------------------------
# Incremental compressor
# -----------------------------
#
# Emits one fixed-Huffman block per `compress` call (BFINAL=0) and a
# final block in `finish`. Matches may reference the previous 32 KiB of
# uncompressed input, retained in a circular window. Hash chains store
# absolute positions; bytes are addressed through the circular window,
# so memory stays bounded regardless of the total input size.

type
  DeflateCompressor* = object
    ## Incremental deflate compressor state. Keep in a `var` and pass by
    ## `var` to `compress`/`finish`.
    level: int
    maxChain: int
    bw: BitWriter
    window: seq[byte] ## circular buffer holding the last MaxWindow input bytes
    head: seq[int] ## hash -> latest absolute position (-1 if none)
    prev: seq[int] ## absolute position -> previous absolute position
    totalIn: uint64 ## absolute position of the next input byte
    started: bool ## header of the first block already written
    finished: bool

proc initDeflateCompressor*(level: int = 6): DeflateCompressor {.gcsafe.} =
  ## Create an incremental compressor for `level` in 1..9. Level 0
  ## (stored) raises on use; prefer `deflateCompress` for one-shot data.
  let lvl = if level < 0: 0 elif level > 9: 9 else: level
  result.level = lvl
  result.maxChain = maxChainForLevel(lvl)
  result.bw = initBitWriter()
  result.window = newSeq[byte](MaxWindow)
  result.head = newSeq[int](HashSize)
  result.prev = newSeq[int](MaxWindow)
  for i in 0 ..< result.head.len:
    result.head[i] = -1
  for i in 0 ..< result.prev.len:
    result.prev[i] = -1
  result.totalIn = 0'u64
  result.started = false
  result.finished = false

proc windowByte(c: DeflateCompressor; absPos: uint64): byte {.gcsafe.} =
  c.window[int(absPos and uint64(MaxWindow - 1))]

proc hashAt(c: DeflateCompressor; absPos: uint64): int {.gcsafe.} =
  # 4-byte little-endian hash matching hash4/hash4Ptr (fewer false chain
  # hits than the old 3-byte hash). windowByte wraps through the circular
  # MaxWindow buffer, so the +1..+3 reads stay inside the allocated seq;
  # the last stream position may read one stale/pad byte, which only
  # affects that boundary bucket and never match validity.
  let b0 = uint32(c.windowByte(absPos))
  let b1 = uint32(c.windowByte(absPos + 1'u64))
  let b2 = uint32(c.windowByte(absPos + 2'u64))
  let b3 = uint32(c.windowByte(absPos + 3'u64))
  let v = b0 or (b1 shl 8) or (b2 shl 16) or (b3 shl 24)
  int(((v * 2654435761'u32) shr 17) and uint32(HashSize - 1))

proc insertPos(c: var DeflateCompressor; absPos: uint64) {.gcsafe.} =
  let h = c.hashAt(absPos)
  c.prev[int(absPos and uint64(MaxWindow - 1))] = c.head[h]
  c.head[h] = int(absPos)

proc compressBlock(c: var DeflateCompressor; data: openArray[byte]; isFinal: bool) {.gcsafe.} =
  ## Compress `data` as one fixed-Huffman block into `c.bw.data`.
  c.bw.writeBits(if isFinal: 1'u32 else: 0'u32, 1) # BFINAL
  c.bw.writeBits(1'u32, 2) # BTYPE=01 fixed
  c.started = true

  # Stage and compress in segments of at most MaxWindow bytes.
  # Staging a whole chunk larger than the window would overwrite
  # candidate bytes still reachable via hash chains before they
  # are evaluated, corrupting matches (verified at >32 KiB).
  # Per-segment staging keeps every live candidate intact.
  let base = c.totalIn
  let endPos = base + uint64(data.len)
  var segFrom = base # absolute position of the next segment to stage
  var pos = base
  while pos < endPos:
    let segEnd = min(endPos, segFrom + uint64(MaxWindow))
    for absP in segFrom ..< segEnd:
      c.window[int(absP and uint64(MaxWindow - 1))] = data[int(absP - base)]
    while pos < segEnd:
      var bestLen = 0
      var bestDist = 0
      if pos + uint64(MinMatch) <= endPos:
        let h = c.hashAt(pos)
        var candidate = c.head[h]
        c.prev[int(pos and uint64(MaxWindow - 1))] = candidate
        c.head[h] = int(pos)
        var tries = 0
        var sinceImprove = 0
        var zeroMisses = 0
        let maxM = int(min(uint64(MaxMatch), endPos - pos))
        while candidate >= 0 and (pos - uint64(candidate)) <= uint64(MaxWindow) and tries < c.maxChain:
          # Proven fast-matcher early exits (deflate_dyn.findMatchAtPtr):
          # a 16-byte match is good enough, and a run of first-byte
          # misses / no improvement means a hopeless (incompressible)
          # bucket -- stop instead of walking up to maxChain candidates.
          # Only shortens the search; bestLen/bestDist stay valid and
          # maxChain remains the quality cap on compressible data.
          if bestLen >= 16 or zeroMisses >= 16:
            break
          if bestLen == 0 and sinceImprove >= 64:
            break
          let dist = int(pos - uint64(candidate))
          var m = 0
          while m < maxM and c.windowByte(uint64(candidate) + uint64(m)) == c.windowByte(pos + uint64(m)):
            inc m
          if m > bestLen:
            bestLen = m
            bestDist = dist
            sinceImprove = 0
            zeroMisses = 0
            if bestLen == MaxMatch:
              break
          else:
            inc sinceImprove
            if m == 0:
              inc zeroMisses
          candidate = c.prev[int(uint64(candidate) and uint64(MaxWindow - 1))]
          inc tries
      if bestLen >= MinMatch and bestDist > 0:
        emitLengthDistance(c.bw, bestLen, bestDist)
        var i = 1
        while i < bestLen and pos + uint64(i) + uint64(MinMatch) <= endPos:
          c.insertPos(pos + uint64(i))
          inc i
        pos += uint64(bestLen)
      else:
        emitLiteral(c.bw, c.windowByte(pos))
        inc pos
    segFrom = segEnd

  emitEndOfBlock(c.bw)
  # Blocks are packed bit-sequentially: never align between blocks, only
  # at the very end of the stream (in `finish`).
  c.totalIn = endPos

proc compress*(c: var DeflateCompressor; data: openArray[byte]): seq[byte] {.gcsafe.} =
  ## Compress one chunk, emitting a non-final fixed block. Returns the
  ## whole bytes completed by this chunk; a trailing partial byte stays
  ## in the bit buffer for the next block (blocks are bit-packed).
  if c.finished:
    raise packitCodec("DeflateCompressor is already finished")
  if data.len == 0:
    return @[]
  if c.level == 0:
    raise packitCodec("Level 0 (stored) compression is not incremental; use deflateCompress")
  c.compressBlock(data, isFinal = false)
  # Emit all complete bytes; keep the partial byte (bitCount < 8) buffered.
  let emitLen = c.bw.outLen
  result = if emitLen == 0: @[] else: c.bw.data[0 ..< emitLen]
  c.bw.resetBitWriter()

proc finish*(c: var DeflateCompressor): seq[byte] {.gcsafe.} =
  ## Emit the final (empty) fixed block and return the trailing bytes.
  if c.finished:
    raise packitCodec("DeflateCompressor is already finished")
  c.finished = true
  if c.level == 0:
    raise packitCodec("Level 0 (stored) compression is not incremental; use deflateCompress")
  if not c.started:
    # No data was ever written: emit a single final empty block.
    c.bw.writeBits(1'u32, 1) # BFINAL
    c.bw.writeBits(1'u32, 2) # BTYPE=01 fixed
    c.started = true
    emitEndOfBlock(c.bw)
    result = c.bw.finish()
  else:
    let before = c.bw.outLen
    c.bw.writeBits(1'u32, 1) # BFINAL
    c.bw.writeBits(1'u32, 2) # BTYPE=01 fixed
    emitEndOfBlock(c.bw)
    c.bw.alignToByte()
    result = if c.bw.outLen == before: @[] else: c.bw.data[before ..< c.bw.outLen]
  c.bw.resetBitWriter()
