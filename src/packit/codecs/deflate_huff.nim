## Huffman code construction for the own DEFLATE compressor.
##
## Algorithms (count-sort + heapsort of the symbols, in-place
## construction of the non-leaf nodes only, length counts with
## length limiting, canonical codeword generation, precode run-length
## items) follow libdeflate's `deflate_compress.c` (MIT license,
## Copyright 2016 Eric Biggers), which in turn builds on 7-Zip's
## `HuffEnc.c` (public domain, Igor Pavlov). This is an independent
## Nim implementation of the same algorithms; no C code is linked.
##
## All inputs here are produced by the compressor itself (symbol
## counts bounded by the block length), never taken from untrusted
## data, so the hot loops run with runtime checks disabled and rely on
## the explicit size invariants documented on each proc.

const
  NumLitlenSyms* = 288
  NumOffsetSyms* = 32
  NumPrecodeSyms* = 19
  MaxLitlenCodewordLen* = 14
  MaxOffsetCodewordLen* = 15
  MaxPreCodewordLen* = 7
  EndOfBlockSym* = 256
  FirstLenSym* = 257
  MaxPrecodeItems = NumLitlenSyms + NumOffsetSyms

  SymbolBits = 10
  SymbolMask = (1'u32 shl SymbolBits) - 1'u32
  FreqMask = not SymbolMask

type
  DeflateFreqs* = object
    litlen*: array[NumLitlenSyms, uint32]
    offset*: array[NumOffsetSyms, uint32]

  DeflateCodes* = object
    ## `litlenLens` and `offsetLens` are contiguous in memory on purpose
    ## (see `precomputeHuffmanHeader`).
    litlenLens*: array[NumLitlenSyms, uint8]
    offsetLens*: array[NumOffsetSyms, uint8]
    litlenCodes*: array[NumLitlenSyms, uint32]
    offsetCodes*: array[NumOffsetSyms, uint32]

  Precode* = object
    freqs*: array[NumPrecodeSyms, uint32]
    items*: array[MaxPrecodeItems, uint32]
    lens*: array[NumPrecodeSyms, uint8]
    codewords*: array[NumPrecodeSyms, uint32]
    numItems*: int
    numLitlenSyms*: int
    numOffsetSyms*: int
    numExplicitLens*: int

# ------------------------------------------------------------------
# DEFLATE symbol tables (RFC 1951), built at compile time.
# ------------------------------------------------------------------

const
  LengthSlotBase*: array[29, uint16] = [
    3'u16, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43,
    51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
  ExtraLengthBits*: array[29, uint8] = [
    0'u8, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4,
    4, 4, 5, 5, 5, 5, 0]
  OffsetSlotBase*: array[30, uint16] = [
    1'u16, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257,
    385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289,
    16385, 24577]
  ExtraOffsetBits*: array[30, uint8] = [
    0'u8, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9,
    10, 10, 11, 11, 12, 12, 13, 13]
  PrecodeLensPermutation*: array[NumPrecodeSyms, uint8] = [
    16'u8, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
  ExtraPrecodeBits*: array[NumPrecodeSyms, uint8] = [
    0'u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 7]

proc buildLengthSlot(): array[259, uint8] {.compileTime.} =
  ## Slot of every match length 3..258 (258 has its own slot 28).
  for slot in 0 .. 28:
    let lo = int(LengthSlotBase[slot])
    let hi = if slot == 28: 258 else: int(LengthSlotBase[slot + 1]) - 1
    for l in lo .. hi:
      result[l] = uint8(slot)

proc buildOffsetSlotSmall(): array[256, uint8] {.compileTime.} =
  ## Slot of offsets 1..256, indexed by offset - 1.
  var slot = 0
  for off in 1 .. 256:
    while slot < 29 and int(OffsetSlotBase[slot + 1]) <= off:
      inc slot
    result[off - 1] = uint8(slot)

proc buildBitReverse(): array[256, uint8] {.compileTime.} =
  for i in 0 .. 255:
    var v = i
    var r = 0
    for _ in 0 ..< 8:
      r = (r shl 1) or (v and 1)
      v = v shr 1
    result[i] = uint8(r)

const
  LengthSlot* = buildLengthSlot()
  OffsetSlotSmall = buildOffsetSlotSmall()
  BitReverseTab = buildBitReverse()

template offsetSlot*(offset: uint32): int =
  ## Offset slot for 1 <= offset <= 32768 (condensed table: slots of
  ## offsets > 256 are exactly 128x larger than the ones of 2..15).
  let n = (256'u32 - offset) shr 29
  int(OffsetSlotSmall[int((offset - 1'u32) shr n)]) + int(n shl 1)

template reverseCodeword(cw: uint32; len: int): uint32 =
  ## Bit-reverse the low `len` (<= 16) bits of `cw`.
  ((uint32(BitReverseTab[int(cw and 0xff'u32)]) shl 8) or
    uint32(BitReverseTab[int((cw shr 8) and 0xff'u32)])) shr uint32(16 - len)

# ------------------------------------------------------------------
# Code construction.
# ------------------------------------------------------------------

{.push checks: off, boundChecks: off, overflowChecks: off.}

type
  U32Arr = ptr UncheckedArray[uint32]
  U8Arr = ptr UncheckedArray[uint8]

proc heapifySubtree(a: U32Arr; length, subtreeIdx: int) {.inline.} =
  ## `a` is used with 1-based indices (a[i - 1] below).
  let v = a[subtreeIdx - 1]
  var parent = subtreeIdx
  while true:
    var child = parent * 2
    if child > length:
      break
    if child < length and a[child] > a[child - 1]:
      inc child
    if v >= a[child - 1]:
      break
    a[parent - 1] = a[child - 1]
    parent = child
  a[parent - 1] = v

proc heapSort(a: U32Arr; length: int) =
  if length < 2:
    return
  var i = length div 2
  while i >= 1:
    heapifySubtree(a, length, i)
    dec i
  var n = length
  while n >= 2:
    let tmp = a[n - 1]
    a[n - 1] = a[0]
    a[0] = tmp
    dec n
    heapifySubtree(a, n, 1)

proc sortSymbols(numSyms: int; freqs: U32Arr; lens: U8Arr;
                 symout: U32Arr): int =
  ## Sort used symbols by (frequency, symbol value). Entry layout:
  ## symbol in the low 10 bits, frequency above. Zero-frequency
  ## symbols get length 0. Requires numSyms <= 288 and every
  ## frequency < 2^22. Returns the number of used symbols.
  var counters: array[NumLitlenSyms, uint32]
  let nc = numSyms
  for sym in 0 ..< numSyms:
    inc counters[min(int(freqs[sym]), nc - 1)]
  var used = 0'u32
  for i in 1 ..< nc:
    let count = counters[i]
    counters[i] = used
    used += count
  for sym in 0 ..< numSyms:
    let f = freqs[sym]
    if f != 0'u32:
      let c = min(int(f), nc - 1)
      symout[int(counters[c])] = uint32(sym) or (f shl SymbolBits)
      inc counters[c]
    else:
      lens[sym] = 0
  let startLast = int(counters[nc - 2])
  heapSort(cast[U32Arr](addr symout[startLast]), int(counters[nc - 1]) - startLast)
  int(used)

proc buildTreeInPlace(a: U32Arr; symCount: int) =
  ## Non-leaf nodes of the Huffman tree, stored over the input array
  ## (parent index in the high bits). `symCount` >= 2.
  let lastIdx = symCount - 1
  var i = 0
  var b = 0
  var e = 0
  while true:
    var newFreq: uint32
    if i + 1 <= lastIdx and
        (b == e or (a[i + 1] and FreqMask) <= (a[b] and FreqMask)):
      newFreq = (a[i] and FreqMask) + (a[i + 1] and FreqMask)
      i += 2
    elif b + 2 <= e and
        (i > lastIdx or (a[b + 1] and FreqMask) < (a[i] and FreqMask)):
      newFreq = (a[b] and FreqMask) + (a[b + 1] and FreqMask)
      a[b] = (uint32(e) shl SymbolBits) or (a[b] and SymbolMask)
      a[b + 1] = (uint32(e) shl SymbolBits) or (a[b + 1] and SymbolMask)
      b += 2
    else:
      newFreq = (a[i] and FreqMask) + (a[b] and FreqMask)
      a[b] = (uint32(e) shl SymbolBits) or (a[b] and SymbolMask)
      inc i
      inc b
    a[e] = newFreq or (a[e] and SymbolMask)
    inc e
    if e >= lastIdx:
      break

proc computeLengthCounts(a: U32Arr; rootIdx: int;
                         lenCounts: var array[16, uint32]; maxLen: int) =
  ## Number of codewords per length (<= maxLen <= 15), respecting the
  ## length limit by moving overlong leaves to the longest available
  ## length (not optimal, same trade-off as libdeflate).
  for l in 0 .. maxLen:
    lenCounts[l] = 0
  lenCounts[1] = 2
  a[rootIdx] = a[rootIdx] and SymbolMask
  var node = rootIdx - 1
  while node >= 0:
    let parent = int(a[node] shr SymbolBits)
    let parentDepth = int(a[parent] shr SymbolBits)
    var depth = parentDepth + 1
    a[node] = (a[node] and SymbolMask) or (uint32(depth) shl SymbolBits)
    if depth >= maxLen:
      depth = maxLen
      while true:
        dec depth
        if lenCounts[depth] != 0'u32:
          break
    dec lenCounts[depth]
    lenCounts[depth + 1] += 2
    dec node

proc genCodewords(a: U32Arr; lens: U8Arr; lenCounts: array[16, uint32];
                  maxLen, numSyms: int) =
  var nextCodewords: array[17, uint32]
  var i = 0
  var l = maxLen
  while l >= 1:
    var count = lenCounts[l]
    while count > 0'u32:
      lens[int(a[i] and SymbolMask)] = uint8(l)
      inc i
      dec count
    dec l
  nextCodewords[0] = 0
  nextCodewords[1] = 0
  for l in 2 .. maxLen:
    nextCodewords[l] = (nextCodewords[l - 1] + lenCounts[l - 1]) shl 1
  for sym in 0 ..< numSyms:
    let ln = int(lens[sym])
    a[sym] = reverseCodeword(nextCodewords[ln], ln)
    inc nextCodewords[ln]

proc makeHuffmanCode*(numSyms, maxLen: int; freqs: U32Arr; lens: U8Arr;
                      codewords: U32Arr) =
  ## Length-limited canonical Huffman code. Preconditions (guaranteed by
  ## the callers in this package): 19 <= numSyms <= 288, 1 <= maxLen <= 15,
  ## arrays hold numSyms entries, frequencies sum < 2^22.
  ## Fewer than 2 used symbols yields two length-1 codewords (symbol 0
  ## and the used symbol, or symbol 1), as other DEFLATE encoders do.
  let numUsed = sortSymbols(numSyms, freqs, lens, codewords)
  if numUsed < 2:
    let sym = if numUsed == 1: int(codewords[0] and SymbolMask) else: 0
    let nonzero = if sym != 0: sym else: 1
    codewords[0] = 0
    lens[0] = 1
    codewords[nonzero] = 1
    lens[nonzero] = 1
    return
  buildTreeInPlace(codewords, numUsed)
  var lenCounts: array[16, uint32]
  computeLengthCounts(codewords, numUsed - 2, lenCounts, maxLen)
  genCodewords(codewords, lens, lenCounts, maxLen, numSyms)

proc makeHuffmanCodes*(freqs: DeflateFreqs; codes: var DeflateCodes) =
  makeHuffmanCode(NumLitlenSyms, MaxLitlenCodewordLen,
    cast[U32Arr](unsafeAddr freqs.litlen[0]),
    cast[U8Arr](addr codes.litlenLens[0]),
    cast[U32Arr](addr codes.litlenCodes[0]))
  makeHuffmanCode(NumOffsetSyms, MaxOffsetCodewordLen,
    cast[U32Arr](unsafeAddr freqs.offset[0]),
    cast[U8Arr](addr codes.offsetLens[0]),
    cast[U32Arr](addr codes.offsetCodes[0]))

proc initStaticCodes*(codes: var DeflateCodes) =
  var f: DeflateFreqs
  for i in 0 ..< 144: f.litlen[i] = 2
  for i in 144 ..< 256: f.litlen[i] = 1
  for i in 256 ..< 280: f.litlen[i] = 4
  for i in 280 ..< 288: f.litlen[i] = 2
  for i in 0 ..< 32: f.offset[i] = 1
  makeHuffmanCodes(f, codes)

# ------------------------------------------------------------------
# Dynamic block header (precode).
# ------------------------------------------------------------------

proc computePrecodeItems(lens: U8Arr; numLens: int; p: var Precode) =
  ## Run-length encode the codeword lengths into precode items:
  ## symbol in the low 5 bits, extra-bits value above.
  for i in 0 ..< NumPrecodeSyms:
    p.freqs[i] = 0
  var n = 0
  var runStart = 0
  while true:
    let ln = lens[runStart]
    var runEnd = runStart + 1
    while runEnd != numLens and lens[runEnd] == ln:
      inc runEnd
    if ln == 0:
      while runEnd - runStart >= 11:
        let extra = min(runEnd - runStart - 11, 0x7F)
        inc p.freqs[18]
        p.items[n] = 18'u32 or (uint32(extra) shl 5)
        inc n
        runStart += 11 + extra
      if runEnd - runStart >= 3:
        let extra = min(runEnd - runStart - 3, 0x7)
        inc p.freqs[17]
        p.items[n] = 17'u32 or (uint32(extra) shl 5)
        inc n
        runStart += 3 + extra
    else:
      if runEnd - runStart >= 4:
        inc p.freqs[int(ln)]
        p.items[n] = uint32(ln)
        inc n
        inc runStart
        while true:
          let extra = min(runEnd - runStart - 3, 0x3)
          inc p.freqs[16]
          p.items[n] = 16'u32 or (uint32(extra) shl 5)
          inc n
          runStart += 3 + extra
          if runEnd - runStart < 3:
            break
    while runStart != runEnd:
      inc p.freqs[int(ln)]
      p.items[n] = uint32(ln)
      inc n
      inc runStart
    if runStart == numLens:
      break
  p.numItems = n

proc precomputeHuffmanHeader*(codes: DeflateCodes; p: var Precode) =
  ## Items, precode and sizes needed to emit a dynamic block header.
  var nl = NumLitlenSyms
  while nl > 257 and codes.litlenLens[nl - 1] == 0:
    dec nl
  var no = NumOffsetSyms
  while no > 1 and codes.offsetLens[no - 1] == 0:
    dec no
  p.numLitlenSyms = nl
  p.numOffsetSyms = no
  var tmp: array[MaxPrecodeItems, uint8]
  for i in 0 ..< nl:
    tmp[i] = codes.litlenLens[i]
  for i in 0 ..< no:
    tmp[nl + i] = codes.offsetLens[i]
  computePrecodeItems(cast[U8Arr](addr tmp[0]), nl + no, p)
  makeHuffmanCode(NumPrecodeSyms, MaxPreCodewordLen,
    cast[U32Arr](addr p.freqs[0]), cast[U8Arr](addr p.lens[0]),
    cast[U32Arr](addr p.codewords[0]))
  var ne = NumPrecodeSyms
  while ne > 4 and p.lens[int(PrecodeLensPermutation[ne - 1])] == 0:
    dec ne
  p.numExplicitLens = ne

{.pop.}

proc limitedLengths*(freqs: openArray[int]; maxBits: int): seq[int] {.gcsafe.} =
  ## Code lengths (0 = unused) for `freqs` using the production
  ## construction. Degenerate alphabets: none used -> all zero;
  ## one used -> length 1 for that symbol only. Exported for the
  ## property tests.
  if freqs.len > NumLitlenSyms or maxBits < 1 or maxBits > 15:
    raise newException(ValueError, "limitedLengths: unsupported alphabet or limit")
  result = newSeq[int](freqs.len)
  var used = 0
  var only = 0
  for i, f in freqs:
    if f > 0:
      inc used
      only = i
  if used == 0:
    return
  if used == 1:
    result[only] = 1
    return
  # Pad to the minimum alphabet the builder supports (extra symbols
  # have zero frequency and get length 0).
  let n = max(freqs.len, NumPrecodeSyms)
  var f32 = newSeq[uint32](n)
  var l8 = newSeq[uint8](n)
  var cw = newSeq[uint32](n)
  for i, f in freqs:
    f32[i] = uint32(f)
  makeHuffmanCode(n, maxBits, cast[U32Arr](addr f32[0]),
    cast[U8Arr](addr l8[0]), cast[U32Arr](addr cw[0]))
  for i in 0 ..< freqs.len:
    result[i] = int(l8[i])
