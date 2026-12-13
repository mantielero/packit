## Pure Nim DEFLATE (RFC 1951) compression.
##
## LZ77 greedy matching with fixed Huffman codes (BTYPE=01), plus stored
## blocks for level 0.

import ../types
import ../errors
import ./codec_base
import ./deflate_common
export deflate_common

# Bit writer (LSB-first)
# -----------------------------

type
  BitWriter = object
    data: seq[byte]
    bitBuf: uint32
    bitCount: int

proc initBitWriter(): BitWriter =
  BitWriter(data: @[], bitBuf: 0'u32, bitCount: 0)

proc writeBits(bw: var BitWriter; value: uint32; count: int) =
  ## Write `count` low bits of `value` LSB-first.
  if count <= 0:
    return
  bw.bitBuf = bw.bitBuf or ((value and ((1'u32 shl count) - 1'u32)) shl bw.bitCount)
  bw.bitCount += count
  while bw.bitCount >= 8:
    bw.data.add(byte(bw.bitBuf and 0xff'u32))
    bw.bitBuf = bw.bitBuf shr 8
    bw.bitCount -= 8

proc reverseBits(code: uint32; count: int): uint32 =
  ## Reverse `count` bits of `code` (bit 0 <-> bit count-1).
  var v = 0'u32
  for i in 0 ..< count:
    if ((code shr (count - 1 - i)) and 1'u32) != 0'u32:
      v = v or (1'u32 shl i)
  v

proc writeBitsReversed(bw: var BitWriter; code: uint32; count: int) =
  ## Write a canonical Huffman code given as RFC bit-string integer.
  ## The stream must carry the bit string in left-to-right order, which means
  ## the reversed integer is emitted LSB-first.
  bw.writeBits(reverseBits(code, count), count)

proc alignToByte(bw: var BitWriter) =
  if bw.bitCount > 0:
    bw.data.add(byte(bw.bitBuf and 0xff'u32))
    bw.bitBuf = 0
    bw.bitCount = 0

proc finish(bw: var BitWriter): seq[byte] =
  bw.alignToByte()
  bw.data

# -----------------------------

# Fixed Huffman encoding tables
# -----------------------------

type
  HuffCode = object
    code: uint32
    len: int

proc fixedLitCode(sym: int): HuffCode =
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

proc fixedDistCode(sym: int): HuffCode =
  if sym < 0 or sym > 31:
    raise packitCodec("Invalid distance symbol: " & $sym)
  HuffCode(code: uint32(sym), len: 5)

proc findLengthCode(length: int): (int, int, int) =
  ## Return (code, extraBits, extraValue) for a match length.
  if length < 3 or length > 258:
    raise packitCodec("Invalid match length: " & $length)
  # Linear scan is fine (29 entries).
  for code in 257 .. 285:
    let e = LengthTable[code - 257]
    let maxLen = e.baseLen + ((1 shl e.extraBits) - 1)
    let upper = if code == 285: 258 else: maxLen
    if length >= e.baseLen and length <= upper:
      let extraVal = length - e.baseLen
      return (code, e.extraBits, extraVal)
  raise packitCodec("Could not encode length: " & $length)

proc findDistCode(dist: int): (int, int, int) =
  ## Return (code, extraBits, extraValue) for a distance.
  if dist < 1 or dist > 32768:
    raise packitCodec("Invalid match distance: " & $dist)
  for code in 0 .. 29:
    let e = DistTable[code]
    let maxDist = e.baseDist + ((1 shl e.extraBits) - 1)
    if dist >= e.baseDist and dist <= maxDist:
      let extraVal = dist - e.baseDist
      return (code, e.extraBits, extraVal)
  raise packitCodec("Could not encode distance: " & $dist)

proc emitLiteral(bw: var BitWriter; b: byte) =
  let hc = fixedLitCode(int(b))
  bw.writeBitsReversed(hc.code, hc.len)

proc emitEndOfBlock(bw: var BitWriter) =
  let hc = fixedLitCode(256)
  bw.writeBitsReversed(hc.code, hc.len)

proc emitLengthDistance(bw: var BitWriter; length, dist: int) =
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
  MaxWindow = 32768
  MinMatch = 3
  MaxMatch = 258
  HashSize = 1 shl 15 # 32768

proc hash3(data: openArray[byte]; pos: int): int {.inline.} =
  if pos + 2 >= data.len:
    return 0
  let v = (uint32(data[pos]) shl 16) xor (uint32(data[pos + 1]) shl 8) xor uint32(data[pos + 2])
  # Use high bits of the Knuth multiplicative hash for better 3-byte mixing.
  int(((v * 2654435761'u32) shr 17) and uint32(HashSize - 1))

proc deflateStored(input: openArray[byte]): seq[byte] =
  ## Emit stored (BTYPE=00) deflate blocks.
  var bw = initBitWriter()
  var pos = 0
  if input.len == 0:
    # One empty final stored block.
    bw.writeBits(1'u32, 1) # BFINAL
    bw.writeBits(0'u32, 2) # BTYPE=00
    bw.alignToByte()
    bw.data.add(0'u8); bw.data.add(0'u8) # LEN
    bw.data.add(0xff'u8); bw.data.add(0xff'u8) # NLEN
    return bw.finish()
  while pos < input.len:
    let remaining = input.len - pos
    let chunk = min(remaining, 65535)
    let isFinal = (pos + chunk) == input.len
    bw.writeBits(if isFinal: 1'u32 else: 0'u32, 1)
    bw.writeBits(0'u32, 2) # BTYPE=00
    bw.alignToByte()
    bw.data.add(byte(chunk and 0xff))
    bw.data.add(byte((chunk shr 8) and 0xff))
    let nlen = chunk xor 0xffff
    bw.data.add(byte(nlen and 0xff))
    bw.data.add(byte((nlen shr 8) and 0xff))
    for i in 0 ..< chunk:
      bw.data.add(input[pos + i])
    pos += chunk
  bw.finish()

proc deflateFixed(input: openArray[byte]; level: int): seq[byte] =
  ## Compress using fixed Huffman (BTYPE=01) with greedy LZ77.
  var bw = initBitWriter()
  # Single final fixed block for simplicity.
  bw.writeBits(1'u32, 1) # BFINAL=1
  bw.writeBits(1'u32, 2) # BTYPE=01 fixed

  if input.len == 0:
    emitEndOfBlock(bw)
    return bw.finish()

  let maxChain = case level
    of 1: 4
    of 2: 8
    of 3: 16
    of 4: 32
    of 5: 64
    of 6: 128
    of 7: 256
    of 8: 1024
    else: 4096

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

proc deflateCompress*(input: openArray[byte]; level: int = 6): seq[byte] =
  ## Compress bytes into a raw deflate stream.
  let lvl = if level < 0: 0 elif level > 9: 9 else: level
  if lvl == 0:
    return deflateStored(input)
  deflateFixed(input, lvl)

# -----------------------------
