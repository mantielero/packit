## Block output for the own DEFLATE compressor: symbol statistics,
## block-type choice (stored / static / dynamic Huffman by exact bit
## cost), the 64-bit bit buffer and the observation-based block
## splitting heuristic.
##
## The structure (sequence store with literal runs re-read from the
## input at output time, cost model computed from the symbol
## frequencies only, precomputed precode header, "full" length
## codewords, word-at-a-time flushing, block split statistics) follows
## libdeflate's `deflate_compress.c` (MIT license, Copyright 2016 Eric
## Biggers). This is an independent Nim implementation; no C code is
## linked.
##
## Memory safety: the output buffer is sized by `compressBound` and
## every block checks, before writing, that its exact cost (plus the
## 8 bytes of slack used by word stores) fits; otherwise a
## `PackitCodecError` is raised. Inside a block the writes are
## unchecked because of that check.

import ../errors
import ./deflate_huff
import ./deflate_mf

const
  MinBlockLength* = 5000
  SoftMaxBlockLength* = 300000
  SeqStoreLength* = 50000
  FastSoftMaxBlockLength* = 65535
  FastSeqStoreLength* = 8192
  SeqLengthShift* = 23
  SeqLitrunlenMask* = (1'u32 shl SeqLengthShift) - 1'u32
  NumLiteralObservationTypes = 8
  NumObservationTypes = NumLiteralObservationTypes + 2
  ObservationsPerBlockCheck = 512
  OutSlack = 64

type
  Sequence* = object
    litrunlenAndLength*: uint32
    offset*: uint16
    offsetSlot*: uint8

  BlockSplitStats* = object
    newObservations*: array[NumObservationTypes, uint32]
    observations*: array[NumObservationTypes, uint32]
    numNewObservations*: uint32
    numObservations*: uint32

  Compressor* = ref object
    level*: int
    niceLen*: int
    maxDepth*: int
    freqs*: DeflateFreqs
    codes: DeflateCodes
    staticCodes: DeflateCodes
    precode: Precode
    lenCodewords: array[259, uint32]
    lenBits: array[259, uint8]
    split*: BlockSplitStats
    seqs*: seq[Sequence]
    htMf*: HtMatchfinder
    hcMf*: HcMatchfinder
    outBuf: seq[byte]
    outPos: int
    bitbuf: uint64
    bitcount: int

proc compressBound*(inLen: int): int =
  ## Upper bound of the compressed size: the cheapest block type is
  ## always chosen, so the worst case is stored blocks of >= 5000 bytes.
  let maxBlocks = max((inLen + MinBlockLength - 1) div MinBlockLength, 1)
  5 * maxBlocks + inLen

proc newCompressor*(level, inLen: int): Compressor =
  ## `level` in 1..9.
  new(result)
  result.level = level
  initStaticCodes(result.staticCodes)
  let storeLen = if level == 1: FastSeqStoreLength else: SeqStoreLength
  result.seqs = newSeq[Sequence](min(storeLen, inLen) + 2)
  result.outBuf = newSeq[byte](compressBound(inLen) + OutSlack)

proc outputLen*(c: Compressor): int = c.outPos

proc takeOutput*(c: Compressor): seq[byte] =
  ## Flush the last partial byte and hand over the output.
  if c.bitcount > 0:
    c.outBuf[c.outPos] = byte(c.bitbuf and 0xff'u64)
    inc c.outPos
    c.bitcount = 0
    c.bitbuf = 0
  result = move(c.outBuf)
  result.setLen(c.outPos)

# ------------------------------------------------------------------
# Block split statistics.
# ------------------------------------------------------------------

proc initBlockSplitStats*(s: var BlockSplitStats) {.inline.} =
  s = BlockSplitStats()

template observeLiteral*(s: var BlockSplitStats; lit: uint32) =
  inc s.newObservations[int(((lit shr 5) and 0x6'u32) or (lit and 1'u32))]
  inc s.numNewObservations

template observeMatch*(s: var BlockSplitStats; length: int) =
  inc s.newObservations[NumLiteralObservationTypes + int(length >= 9)]
  inc s.numNewObservations

proc mergeNewObservations(s: var BlockSplitStats) =
  for i in 0 ..< NumObservationTypes:
    s.observations[i] += s.newObservations[i]
    s.newObservations[i] = 0
  s.numObservations += s.numNewObservations
  s.numNewObservations = 0

proc doEndBlockCheck(s: var BlockSplitStats; blockLength: int): bool =
  if s.numObservations > 0:
    var totalDelta = 0'u64
    for i in 0 ..< NumObservationTypes:
      let expected = uint64(s.observations[i]) * uint64(s.numNewObservations)
      let actual = uint64(s.newObservations[i]) * uint64(s.numObservations)
      totalDelta += (if actual > expected: actual - expected else: expected - actual)
    let numItems = uint64(s.numObservations) + uint64(s.numNewObservations)
    var cutoff = uint64(s.numNewObservations) * 200'u64 div 512'u64 *
                 uint64(s.numObservations)
    if blockLength < 10000 and numItems < 8192'u64:
      cutoff += cutoff * (8192'u64 - numItems) div 8192'u64
    if totalDelta + uint64(blockLength div 4096) * uint64(s.numObservations) >= cutoff:
      return true
  mergeNewObservations(s)
  false

template shouldEndBlock*(s: var BlockSplitStats; blockBegin, inNext, inEnd: int): bool =
  ## Ready to check (>= 512 new observations, block and rest >= 5000)
  ## and the distribution changed enough.
  s.numNewObservations >= uint32(ObservationsPerBlockCheck) and
    inNext - blockBegin >= MinBlockLength and
    inEnd - inNext >= MinBlockLength and
    doEndBlockCheck(s, inNext - blockBegin)

# ------------------------------------------------------------------
# Block flush.
# ------------------------------------------------------------------

{.push checks: off, boundChecks: off, overflowChecks: off.}

proc storeLe64(p: ptr UncheckedArray[byte]; i: int; v: uint64) {.inline.} =
  when cpuEndian == littleEndian:
    copyMem(addr p[i], unsafeAddr v, 8)
  else:
    for k in 0 ..< 8:
      p[i + k] = byte((v shr uint64(8 * k)) and 0xff'u64)

proc computeFullLenCodewords(c: Compressor; codes: ptr DeflateCodes) =
  ## Length symbol codeword concatenated with its extra bits, per length.
  for len in 3 .. 258:
    let slot = int(LengthSlot[len])
    let sym = FirstLenSym + slot
    let extra = uint32(len) - uint32(LengthSlotBase[slot])
    c.lenCodewords[len] = codes.litlenCodes[sym] or
      (extra shl uint32(codes.litlenLens[sym]))
    c.lenBits[len] = codes.litlenLens[sym] + ExtraLengthBits[slot]

proc flushBlock(c: Compressor; inp: Bytes; blockBegin, blockLength: int;
                seqs: ptr UncheckedArray[Sequence]; isFinal: bool) =
  var bitbuf = c.bitbuf
  var bitcount = c.bitcount
  var outPos = c.outPos
  let outp = cast[ptr UncheckedArray[byte]](addr c.outBuf[0])
  var inNext = blockBegin
  let inEnd = blockBegin + blockLength

  precomputeHuffmanHeader(c.codes, c.precode)
  var dynamicCost = 3 + 5 + 5 + 4 + 3 * c.precode.numExplicitLens
  var staticCost = 3
  for sym in 0 ..< NumPrecodeSyms:
    dynamicCost += int(c.precode.freqs[sym]) *
      (int(ExtraPrecodeBits[sym]) + int(c.precode.lens[sym]))
  for sym in 0 ..< 144:
    dynamicCost += int(c.freqs.litlen[sym]) * int(c.codes.litlenLens[sym])
    staticCost += int(c.freqs.litlen[sym]) * 8
  for sym in 144 ..< 256:
    dynamicCost += int(c.freqs.litlen[sym]) * int(c.codes.litlenLens[sym])
    staticCost += int(c.freqs.litlen[sym]) * 9
  dynamicCost += int(c.codes.litlenLens[EndOfBlockSym])
  staticCost += 7
  for slot in 0 ..< 29:
    let sym = FirstLenSym + slot
    let extra = int(ExtraLengthBits[slot])
    dynamicCost += int(c.freqs.litlen[sym]) * (extra + int(c.codes.litlenLens[sym]))
    staticCost += int(c.freqs.litlen[sym]) * (extra + int(c.staticCodes.litlenLens[sym]))
  for sym in 0 ..< 30:
    let extra = int(ExtraOffsetBits[sym])
    dynamicCost += int(c.freqs.offset[sym]) * (extra + int(c.codes.offsetLens[sym]))
    staticCost += int(c.freqs.offset[sym]) * (extra + 5)
  let storedCost = 3 + ((-(bitcount + 3)) and 7) + 32 +
    40 * ((blockLength + 65534) div 65535 - 1) + 8 * blockLength
  let bestCost = min(dynamicCost, min(staticCost, storedCost))

  if outPos + ((bitcount + bestCost + 7) shr 3) + 8 > c.outBuf.len:
    raise packitCodec("deflate: output buffer bound exceeded")

  template addBits(bits: uint64; n: int) =
    bitbuf = bitbuf or (bits shl uint64(bitcount))
    bitcount += n
  template flushBits() =
    storeLe64(outp, outPos, bitbuf)
    bitbuf = bitbuf shr uint64(bitcount and not 7)
    outPos += bitcount shr 3
    bitcount = bitcount and 7

  if bestCost == storedCost:
    while true:
      var bfinal = 0'u64
      var len = 65535
      if inEnd - inNext <= 65535:
        bfinal = if isFinal: 1'u64 else: 0'u64
        len = inEnd - inNext
      outp[outPos] = byte(((bfinal shl uint64(bitcount)) or bitbuf) and 0xff'u64)
      inc outPos
      if bitcount > 5:
        outp[outPos] = 0
        inc outPos
      bitbuf = 0
      bitcount = 0
      outp[outPos] = byte(len and 0xff)
      outp[outPos + 1] = byte((len shr 8) and 0xff)
      outp[outPos + 2] = byte((not len) and 0xff)
      outp[outPos + 3] = byte(((not len) shr 8) and 0xff)
      outPos += 4
      if len > 0:
        copyMem(addr outp[outPos], addr inp[inNext], len)
      outPos += len
      inNext += len
      if inNext == inEnd:
        break
    c.bitbuf = bitbuf
    c.bitcount = bitcount
    c.outPos = outPos
    return

  var codes: ptr DeflateCodes
  if bestCost == staticCost:
    codes = addr c.staticCodes
    addBits(if isFinal: 1'u64 else: 0'u64, 1)
    addBits(1'u64, 2)
    flushBits()
  else:
    codes = addr c.codes
    let ne = c.precode.numExplicitLens
    addBits(if isFinal: 1'u64 else: 0'u64, 1)
    addBits(2'u64, 2)
    addBits(uint64(c.precode.numLitlenSyms - 257), 5)
    addBits(uint64(c.precode.numOffsetSyms - 1), 5)
    addBits(uint64(ne - 4), 4)
    addBits(uint64(c.precode.lens[int(PrecodeLensPermutation[0])]), 3)
    flushBits()
    for i in 1 ..< ne:
      addBits(uint64(c.precode.lens[int(PrecodeLensPermutation[i])]), 3)
    flushBits()
    for i in 0 ..< c.precode.numItems:
      let item = c.precode.items[i]
      let psym = int(item and 0x1F'u32)
      addBits(uint64(c.precode.codewords[psym]), int(c.precode.lens[psym]))
      addBits(uint64(item shr 5), int(ExtraPrecodeBits[psym]))
      flushBits()

  computeFullLenCodewords(c, codes)
  let lc = cast[ptr UncheckedArray[uint32]](addr codes.litlenCodes[0])
  let ll = cast[ptr UncheckedArray[uint8]](addr codes.litlenLens[0])
  let oc = cast[ptr UncheckedArray[uint32]](addr codes.offsetCodes[0])
  let ol = cast[ptr UncheckedArray[uint8]](addr codes.offsetLens[0])

  template putLit() =
    let lit = int(inp[inNext])
    inc inNext
    addBits(uint64(lc[lit]), int(ll[lit]))

  var si = 0
  while true:
    var litrun = int(seqs[si].litrunlenAndLength and SeqLitrunlenMask)
    let length = int(seqs[si].litrunlenAndLength shr SeqLengthShift)
    while litrun >= 4:
      putLit()
      putLit()
      putLit()
      putLit()
      flushBits()
      litrun -= 4
    if litrun > 0:
      putLit()
      if litrun > 1:
        putLit()
        if litrun > 2:
          putLit()
      flushBits()
    if length == 0:
      break
    addBits(uint64(c.lenCodewords[length]), int(c.lenBits[length]))
    let slot = int(seqs[si].offsetSlot)
    addBits(uint64(oc[slot]), int(ol[slot]))
    addBits(uint64(seqs[si].offset) - uint64(OffsetSlotBase[slot]),
            int(ExtraOffsetBits[slot]))
    flushBits()
    inNext += length
    inc si

  addBits(uint64(lc[EndOfBlockSym]), int(ll[EndOfBlockSym]))
  flushBits()
  c.bitbuf = bitbuf
  c.bitcount = bitcount
  c.outPos = outPos

proc finishBlock*(c: Compressor; inp: Bytes; blockBegin, blockLength: int;
                  seqs: ptr UncheckedArray[Sequence]; isFinal: bool) =
  ## Add the end-of-block symbol, build the codes, then output the
  ## cheapest representation of the block.
  inc c.freqs.litlen[EndOfBlockSym]
  makeHuffmanCodes(c.freqs, c.codes)
  flushBlock(c, inp, blockBegin, blockLength, seqs, isFinal)

# ------------------------------------------------------------------
# Symbol tallying used by the parsers.
# ------------------------------------------------------------------

proc beginSequences*(c: Compressor; seqs: ptr UncheckedArray[Sequence]) {.inline.} =
  c.freqs = DeflateFreqs()
  seqs[0].litrunlenAndLength = 0

template chooseLiteral*(c: Compressor; lit: uint32; gather: static bool;
                        sq: var ptr UncheckedArray[Sequence]) =
  inc c.freqs.litlen[int(lit)]
  when gather:
    observeLiteral(c.split, lit)
  inc sq[0].litrunlenAndLength

template chooseMatch*(c: Compressor; mLen, mOff: int; gather: static bool;
                      sq: var ptr UncheckedArray[Sequence]) =
  let lenSlot = int(LengthSlot[mLen])
  let offSlot = offsetSlot(uint32(mOff))
  inc c.freqs.litlen[FirstLenSym + lenSlot]
  inc c.freqs.offset[offSlot]
  when gather:
    observeMatch(c.split, mLen)
  sq[0].litrunlenAndLength = sq[0].litrunlenAndLength or
    (uint32(mLen) shl SeqLengthShift)
  sq[0].offset = uint16(mOff)
  sq[0].offsetSlot = uint8(offSlot)
  sq = cast[ptr UncheckedArray[Sequence]](addr sq[1])
  sq[0].litrunlenAndLength = 0

{.pop.}
