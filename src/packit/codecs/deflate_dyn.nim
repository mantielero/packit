## One-shot DEFLATE compressor (levels 1..9) written in Nim.
##
## Per level: 1 = hash-table match finder with fixed blocks; 2..4 =
## greedy parsing; 5..7 = lazy parsing; 8..9 = lazy parsing with two
## positions of look-ahead (all hash-chain based, 2..9). Blocks are
## split by an observation-based heuristic and each block is output as
## stored / static / dynamic Huffman, whichever is exactly cheapest.
##
## The level table, parsers, minimum-match-length heuristic and block
## splitting follow libdeflate's `deflate_compress.c` (MIT license,
## Copyright 2016 Eric Biggers). This is an independent Nim
## implementation; no C code is linked. See `deflate_huff`,
## `deflate_mf` and `deflate_enc` for the other parts.
##
## Memory safety: the parsers run with runtime checks disabled. All
## indexes are derived from the input length (`inLen`) with the
## invariants documented at the match finder calls: a match is only
## searched with `maxLen = min(258, remaining)`, so no load reaches
## past the input end, and the sequence store is sized from the same
## limits that end a block.

import ./deflate_huff
import ./deflate_mf
import ./deflate_enc

export deflate_huff.limitedLengths

when defined(gcc) or defined(clang):
  {.localPassC: "-O2".}

const
  MaxMatchLen = 258
  MinMatchLen = 3

type
  Parser = enum
    pFastest, pGreedy, pLazy, pLazy2

proc levelParams(level: int): tuple[parser: Parser, depth, nice: int] =
  case level
  of 1: (pFastest, 0, 32)
  of 2: (pGreedy, 6, 10)
  of 3: (pGreedy, 12, 14)
  of 4: (pGreedy, 16, 30)
  of 5: (pLazy, 16, 30)
  of 6: (pLazy, 35, 65)
  of 7: (pLazy, 100, 130)
  of 8: (pLazy2, 300, MaxMatchLen)
  else: (pLazy2, 600, MaxMatchLen)

{.push checks: off, boundChecks: off, overflowChecks: off.}

proc chooseMinMatchLen(numUsedLiterals, maxSearchDepth: int): int =
  ## Few distinct literals => literals are cheap => short matches are
  ## not worthwhile.
  const minLens = [9'u8, 9, 9, 9, 9, 9, 8, 8, 7, 7, 6, 6, 6, 6, 6, 6,
                   5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
                   5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 4, 4, 4,
                   4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4,
                   4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4, 4]
  if numUsedLiterals >= minLens.len:
    return MinMatchLen
  result = int(minLens[numUsedLiterals])
  if maxSearchDepth < 16:
    if maxSearchDepth < 5:
      result = min(result, 4)
    elif maxSearchDepth < 10:
      result = min(result, 5)
    else:
      result = min(result, 7)

proc calculateMinMatchLen(inp: Bytes; start, dataLen, maxSearchDepth: int): int =
  if dataLen < 512:
    return MinMatchLen
  var used: array[256, bool]
  var n = 0
  for i in start ..< start + min(dataLen, 4096):
    if not used[int(inp[i])]:
      used[int(inp[i])] = true
      inc n
  chooseMinMatchLen(n, maxSearchDepth)

proc recalculateMinMatchLen(freqs: DeflateFreqs; maxSearchDepth: int): int =
  var literalFreq = 0'u64
  for i in 0 ..< 256:
    literalFreq += freqs.litlen[i]
  let cutoff = uint32(literalFreq shr 10)
  var n = 0
  for i in 0 ..< 256:
    if freqs.litlen[i] > cutoff:
      inc n
  chooseMinMatchLen(n, maxSearchDepth)

template chooseMaxBlockEnd(blockBegin, inEnd, softMax: int): int =
  if inEnd - blockBegin < softMax + MinBlockLength: inEnd
  else: blockBegin + softMax

template adjustMaxAndNiceLen(maxLen, niceLen: var int; remaining: int) =
  if unlikely(remaining < MaxMatchLen):
    maxLen = remaining
    niceLen = min(niceLen, maxLen)

template seqEnd(seqs: ptr UncheckedArray[Sequence]; n: int): uint =
  cast[uint](seqs) + uint(n) * uint(sizeof(Sequence))

proc seqPtr(c: Compressor): ptr UncheckedArray[Sequence] {.inline.} =
  cast[ptr UncheckedArray[Sequence]](addr c.seqs[0])

# ------------------------------------------------------------------
# Level 1: hash table match finder, fixed-size blocks.
# ------------------------------------------------------------------

proc compressFastest(c: Compressor; inp: Bytes; inEnd: int) =
  var inNext = 0
  var maxLen = MaxMatchLen
  var niceLen = min(c.niceLen, maxLen)
  var nextHash = 0
  var offset = 0
  let seqs = seqPtr(c)
  let sqEnd = seqEnd(seqs, FastSeqStoreLength)
  init(c.htMf)
  while true:
    let blockBegin = inNext
    let maxBlockEnd = chooseMaxBlockEnd(inNext, inEnd, FastSoftMaxBlockLength)
    var sq = seqs
    beginSequences(c, seqs)
    while true:
      let remaining = inEnd - inNext
      if unlikely(remaining < MaxMatchLen):
        maxLen = remaining
        if maxLen < HtRequiredBytes:
          while maxLen > 0:
            chooseLiteral(c, uint32(inp[inNext]), false, sq)
            inc inNext
            dec maxLen
          break
        niceLen = min(niceLen, maxLen)
      let length = htLongestMatch(c.htMf, inp, inNext, maxLen, niceLen,
                                  nextHash, offset)
      if length > 0:
        chooseMatch(c, length, offset, false, sq)
        htSkipBytes(c.htMf, inp, inNext + 1, inEnd, length - 1, nextHash)
        inNext += length
      else:
        chooseLiteral(c, uint32(inp[inNext]), false, sq)
        inc inNext
      if not (inNext < maxBlockEnd and cast[uint](sq) < sqEnd):
        break
    finishBlock(c, inp, blockBegin, inNext - blockBegin, seqs, inNext == inEnd)
    if inNext == inEnd:
      break

# ------------------------------------------------------------------
# Levels 2..4: greedy parsing.
# ------------------------------------------------------------------

proc compressGreedy(c: Compressor; inp: Bytes; inEnd: int) =
  var inNext = 0
  var maxLen = MaxMatchLen
  var niceLen = min(c.niceLen, maxLen)
  var nextHashes: array[2, int]
  var offset = 0
  let seqs = seqPtr(c)
  let sqEnd = seqEnd(seqs, SeqStoreLength)
  init(c.hcMf)
  while true:
    let blockBegin = inNext
    let maxBlockEnd = chooseMaxBlockEnd(inNext, inEnd, SoftMaxBlockLength)
    var sq = seqs
    initBlockSplitStats(c.split)
    beginSequences(c, seqs)
    let minLen = calculateMinMatchLen(inp, inNext, maxBlockEnd - inNext, c.maxDepth)
    while true:
      adjustMaxAndNiceLen(maxLen, niceLen, inEnd - inNext)
      let length = hcLongestMatch(c.hcMf, inp, inNext, minLen - 1, maxLen,
                                  niceLen, c.maxDepth, nextHashes, offset)
      if length >= minLen and (length > MinMatchLen or offset <= 4096):
        chooseMatch(c, length, offset, true, sq)
        hcSkipBytes(c.hcMf, inp, inNext + 1, inEnd, length - 1, nextHashes)
        inNext += length
      else:
        chooseLiteral(c, uint32(inp[inNext]), true, sq)
        inc inNext
      if not (inNext < maxBlockEnd and cast[uint](sq) < sqEnd and
              not shouldEndBlock(c.split, blockBegin, inNext, inEnd)):
        break
    finishBlock(c, inp, blockBegin, inNext - blockBegin, seqs, inNext == inEnd)
    if inNext == inEnd:
      break

# ------------------------------------------------------------------
# Levels 5..9: lazy parsing (lazy2 looks two positions ahead).
# ------------------------------------------------------------------

proc compressLazy(c: Compressor; inp: Bytes; inEnd: int; lazy2: static bool) =
  var inNext = 0
  var maxLen = MaxMatchLen
  var niceLen = min(c.niceLen, maxLen)
  var nextHashes: array[2, int]
  let seqs = seqPtr(c)
  let sqEnd = seqEnd(seqs, SeqStoreLength)
  init(c.hcMf)
  while true:
    let blockBegin = inNext
    let maxBlockEnd = chooseMaxBlockEnd(inNext, inEnd, SoftMaxBlockLength)
    var nextRecalcMinLen = inNext + min(inEnd - inNext, 10000)
    var sq = seqs
    initBlockSplitStats(c.split)
    beginSequences(c, seqs)
    var minLen = calculateMinMatchLen(inp, inNext, maxBlockEnd - inNext, c.maxDepth)
    while true:
      block body:
        if inNext >= nextRecalcMinLen:
          minLen = recalculateMinMatchLen(c.freqs, c.maxDepth)
          nextRecalcMinLen += min(inEnd - nextRecalcMinLen, inNext - blockBegin)
        var curOffset = 0
        var nextOffset = 0
        adjustMaxAndNiceLen(maxLen, niceLen, inEnd - inNext)
        var curLen = hcLongestMatch(c.hcMf, inp, inNext, minLen - 1, maxLen,
                                    niceLen, c.maxDepth, nextHashes, curOffset)
        if curLen < minLen or (curLen == MinMatchLen and curOffset > 8192):
          chooseLiteral(c, uint32(inp[inNext]), true, sq)
          inc inNext
          break body
        inc inNext
        while true:
          # We have a match at the previous position; it is very long:
          # take it immediately.
          if curLen >= niceLen:
            chooseMatch(c, curLen, curOffset, true, sq)
            hcSkipBytes(c.hcMf, inp, inNext, inEnd, curLen - 1, nextHashes)
            inNext += curLen - 1
            break body
          # A better match at the next position? Half the depth, since
          # a match is already in hand.
          adjustMaxAndNiceLen(maxLen, niceLen, inEnd - inNext)
          var nextLen = hcLongestMatch(c.hcMf, inp, inNext, curLen - 1, maxLen,
                                       niceLen, c.maxDepth shr 1, nextHashes,
                                       nextOffset)
          inc inNext
          if nextLen >= curLen and
              4 * (nextLen - curLen) + (fastLog2Pos(uint64(curOffset)) - fastLog2Pos(uint64(nextOffset))) > 2:
            chooseLiteral(c, uint32(inp[inNext - 2]), true, sq)
            curLen = nextLen
            curOffset = nextOffset
            continue
          when lazy2:
            adjustMaxAndNiceLen(maxLen, niceLen, inEnd - inNext)
            nextLen = hcLongestMatch(c.hcMf, inp, inNext, curLen - 1, maxLen,
                                     niceLen, c.maxDepth shr 2, nextHashes,
                                     nextOffset)
            inc inNext
            if nextLen >= curLen and
                4 * (nextLen - curLen) + (fastLog2Pos(uint64(curOffset)) - fastLog2Pos(uint64(nextOffset))) > 6:
              chooseLiteral(c, uint32(inp[inNext - 3]), true, sq)
              chooseLiteral(c, uint32(inp[inNext - 2]), true, sq)
              curLen = nextLen
              curOffset = nextOffset
              continue
            chooseMatch(c, curLen, curOffset, true, sq)
            if curLen > 3:
              hcSkipBytes(c.hcMf, inp, inNext, inEnd, curLen - 3, nextHashes)
              inNext += curLen - 3
          else:
            chooseMatch(c, curLen, curOffset, true, sq)
            hcSkipBytes(c.hcMf, inp, inNext, inEnd, curLen - 2, nextHashes)
            inNext += curLen - 2
          break body
      if not (inNext < maxBlockEnd and cast[uint](sq) < sqEnd and
              not shouldEndBlock(c.split, blockBegin, inNext, inEnd)):
        break
    finishBlock(c, inp, blockBegin, inNext - blockBegin, seqs, inNext == inEnd)
    if inNext == inEnd:
      break

{.pop.}

# ------------------------------------------------------------------
# Entry point.
# ------------------------------------------------------------------

proc deflateDynCompress*(input: openArray[byte]; level: int): seq[byte] {.gcsafe.} =
  ## Compress `input` into a raw DEFLATE stream (level 1..9, values
  ## outside are clamped).
  let lvl = if level < 1: 1 elif level > 9: 9 else: level
  if input.len == 0:
    # Single empty final static block.
    return @[0x03'u8, 0x00'u8]
  if input.len <= 55 - 4 * lvl:
    # Too small to be worth the match finder set-up: one stored block.
    let n = input.len
    result = newSeq[byte](5 + n)
    result[0] = 0x01'u8
    result[1] = byte(n and 0xff)
    result[2] = byte(n shr 8)
    result[3] = byte((not n) and 0xff)
    result[4] = byte(((not n) shr 8) and 0xff)
    for i in 0 ..< n:
      result[5 + i] = input[i]
    return
  let params = levelParams(lvl)
  let c = newCompressor(lvl, input.len)
  c.niceLen = params.nice
  c.maxDepth = params.depth
  let inp = cast[Bytes](unsafeAddr input[0])
  case params.parser
  of pFastest: compressFastest(c, inp, input.len)
  of pGreedy: compressGreedy(c, inp, input.len)
  of pLazy: compressLazy(c, inp, input.len, false)
  of pLazy2: compressLazy(c, inp, input.len, true)
  c.takeOutput()
