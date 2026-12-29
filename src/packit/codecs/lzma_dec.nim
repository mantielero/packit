## LZMA decoder API: fast chunk decoding into memory or a ring dictionary,
## plus the standalone stream/end-marker decoder.

import ../errors
import ./codec_base
import ./lzma_common
import ./lzma_range
import ./lzma_dict
import ./lzma_dec_core
import ./xz_input

export lzma_dec_core

proc lzmaDecodeChunk*(input: openArray[byte]; uncompressedSize: uint32;
                      dec: var LzmaDecoder; dict: var LzmaDictionary;
                      output: var seq[byte]) =
  ## Decode exactly ``uncompressedSize`` bytes of one LZMA chunk into
  ## ``output`` while updating the sliding dictionary history in place.
  if not dec.propsSet:
    raise packitCodec("LZMA decoder used before properties were set")
  output.setLen(0)
  if uncompressedSize == 0'u32:
    var dummy = LzmaMemChunkWriter()
    decodeChunkCore(input, uncompressedSize, dec, dummy)
    return
  if uint64(uncompressedSize) > uint64(high(int)):
    raise packitLimit("LZMA chunk is too large for this platform")
  let size = int(uncompressedSize)
  output.setLenUninit(size)
  var writer = initRingChunkWriter(dict, output, size)
  decodeChunkCore(input, uncompressedSize, dec, writer)
  dict.writeRaw(output)

proc lzmaDecodeChunkMem*(input: openArray[byte]; uncompressedSize: uint32;
                         dec: var LzmaDecoder; histTotal: var uint64;
                         dst: ptr UncheckedArray[byte]; dstLen, dstPos: int;
                         dictSize: uint32) =
  ## Decode one LZMA chunk directly into a contiguous output buffer that is
  ## also used as the dictionary history. ``histTotal`` counts bytes since
  ## the last dictionary reset. All match accesses are validated against
  ## ``min(histTotal + produced, dictSize)`` so history can never cross a
  ## reset or leave the current output block.
  if not dec.propsSet:
    raise packitCodec("LZMA decoder used before properties were set")
  if uncompressedSize == 0'u32:
    var dummy = LzmaMemChunkWriter()
    decodeChunkCore(input, uncompressedSize, dec, dummy)
    return
  if dstPos < 0 or dstLen < dstPos or
      uint64(uncompressedSize) > uint64(dstLen - dstPos):
    raise packitLimit("LZMA output buffer is too small")
  var writer = LzmaMemChunkWriter(
    data: dst, chunkStart: dstPos, chunkPos: 0,
    histBefore: histTotal, dictSize: dictSize)
  decodeChunkCore(input, uncompressedSize, dec, writer)
  histTotal += uint64(uncompressedSize)

proc repDistance(rep: uint32): uint32 =
  if rep == high(uint32):
    raise packitCodec("Invalid LZMA repeat distance")
  rep + 1'u32

proc decodeLenSymbol(rc: var RangeDecoder; probs: var seq[LzmaProb];
                     posState: int): uint32 =
  if rc.decodeBit(probs[LzmaLenChoiceOffset]) == 0'u32:
    result = rc.decodeBitTree(probs, LzmaLenLowOffset + posState * 8, 3)
  elif rc.decodeBit(probs[LzmaLenChoice2Offset]) == 0'u32:
    result = 8'u32 + rc.decodeBitTree(probs, LzmaLenMidOffset + posState * 8, 3)
  else:
    result = 16'u32 + rc.decodeBitTree(probs, LzmaLenHighOffset, 8)

proc decodeDistance(rc: var RangeDecoder; probs: var LzmaDecProbs;
                    lenSymbol: uint32): uint32 =
  let lenToPosState = int(lzmaLenToPosState(lenSymbol))
  let posSlot = rc.decodeBitTree(probs.posSlot, lenToPosState * 64, 6)
  if posSlot < 4'u32:
    return posSlot
  let numDirectBits = int((posSlot shr 1) - 1'u32)
  var dist = uint64((2'u32 or (posSlot and 1'u32))) shl numDirectBits
  if posSlot < uint32(LzmaEndPosModelIndex):
    # The reverse bit-tree indexing uses slots starting at the first valid
    # probability; the -1 accounts for m starting at 1 in the tree decoder.
    let start = int(dist) - int(posSlot) - 1
    dist += uint64(rc.decodeReverseBitTree(probs.posDecoders, start,
                                            numDirectBits))
  else:
    let direct = rc.decodeDirectBits(numDirectBits - LzmaNumAlignBits)
    dist += uint64(direct) shl LzmaNumAlignBits
    dist += uint64(rc.decodeReverseBitTree(probs.posAlign, 0,
                                            LzmaNumAlignBits))
  if dist > uint64(high(uint32)):
    raise packitCodec("LZMA distance overflow")
  result = uint32(dist)

proc decodeLiteral(rc: var RangeDecoder; dec: var LzmaDecoder;
                   dict: var LzmaDictionary; output: var seq[byte]) =
  let lc = dec.probs.lc
  let lp = dec.probs.lp
  let prevByte = dict.lastByte()
  var litState = uint32((dict.totalProduced and
                         uint64((1 shl lp) - 1)) shl lc)
  if lc > 0:
    litState += uint32(prevByte shr (8 - lc))
  let base = int(litState) * LzmaLitProbsPerContext
  var symbol = 1'u32
  if dec.state >= 7'u32:
    let matchByte = dict.getByteAtDistance(repDistance(dec.rep0))
    var mb = uint32(matchByte)
    while symbol < 0x100'u32:
      let matchBit = (mb shr 7) and 1'u32
      mb = mb shl 1
      let bit = rc.decodeBit(dec.probs.litProbs[
        base + ((1 + int(matchBit)) shl 8) + int(symbol)])
      symbol = (symbol shl 1) or bit
      if matchBit != bit:
        while symbol < 0x100'u32:
          symbol = (symbol shl 1) or
            rc.decodeBit(dec.probs.litProbs[base + int(symbol)])
        break
  else:
    while symbol < 0x100'u32:
      symbol = (symbol shl 1) or
        rc.decodeBit(dec.probs.litProbs[base + int(symbol)])
  dict.putByte(byte(symbol and 0xFF'u32), output)
  dec.state = lzmaStateAfterLiteral(dec.state)
type
  LzmaDecodeStreamResult* = object
    bytesWritten*: uint64
    endMarker*: bool

const LzmaStreamFlushSize = 64 * 1024

proc lzmaDecodeStream*(src: XzByteSource; dec: var LzmaDecoder;
                       dict: var LzmaDictionary;
                       uncompressedSize: uint64; sizeKnown: bool;
                       maxOutput: uint64; emit: DataSink):
                       LzmaDecodeStreamResult =
  ## Decode one standalone LZMA stream from ``src`` symbol by symbol.
  ##
  ## ``sizeKnown`` selects known-size or unknown-size/end-marker mode.
  ## Output is emitted in bounded batches through ``emit`` while dictionary
  ## history stays bounded by the declared dictionary size. Truncated or
  ## malformed input raises ``PackitFormatError``; output beyond
  ## ``maxOutput`` (when nonzero) raises ``PackitLimitError``.
  if not dec.propsSet:
    raise packitCodec("LZMA decoder used before properties were set")
  if src.isNil:
    raise packitFormat("LZMA range coder source is nil")
  if emit.isNil:
    raise packitIO("LZMA output sink is nil")
  if sizeKnown and maxOutput > 0'u64 and uncompressedSize > maxOutput:
    raise packitLimit("LZMA decompressed size exceeds limit")

  var rc = initStreamRangeDecoder(src)
  var output: seq[byte] = @[]
  var produced = 0'u64
  let posStateMask = uint32((1 shl dec.probs.pb) - 1)

  proc flushOutput() =
    if output.len > 0:
      emit(output)
      output.setLen(0)

  proc ensureCapacity(additional: uint64) =
    if maxOutput > 0'u64:
      if produced >= maxOutput or additional > maxOutput - produced:
        raise packitLimit("LZMA decompressed size exceeds limit")

  if sizeKnown and uncompressedSize == 0'u64:
    rc.finishStream()
    if not src.atEnd:
      raise packitFormat("Trailing data after LZMA stream")
    return

  while true:
    if sizeKnown and produced == uncompressedSize:
      break
    let posState = int(uint32(dict.totalProduced) and posStateMask)
    let isMatchIdx = int(dec.state) * LzmaNumPosStatesMax + posState
    if rc.decodeBit(dec.probs.isMatch[isMatchIdx]) == 0'u32:
      ensureCapacity(1'u64)
      decodeLiteral(rc, dec, dict, output)
      inc produced
    elif rc.decodeBit(dec.probs.isRep[int(dec.state)]) == 0'u32:
      dec.state = lzmaStateAfterMatch(dec.state)
      let lenSymbol = decodeLenSymbol(rc, dec.probs.lenEnc, posState)
      let length = lenSymbol + LzmaMatchMinLen
      if sizeKnown and uint64(length) > uncompressedSize - produced:
        raise packitFormat("LZMA match exceeds declared uncompressed size")
      let dist = decodeDistance(rc, dec.probs, lenSymbol)
      if dist == high(uint32):
        if sizeKnown:
          raise packitFormat("Unexpected LZMA end marker in size-known stream")
        if lenSymbol != 0'u32:
          raise packitFormat("Invalid LZMA end marker length")
        result.endMarker = true
        break
      ensureCapacity(uint64(length))
      dec.rep3 = dec.rep2
      dec.rep2 = dec.rep1
      dec.rep1 = dec.rep0
      dec.rep0 = dist
      dict.copyMatch(dist + 1'u32, length, output)
      produced += uint64(length)
    else:
      if rc.decodeBit(dec.probs.isRepG0[int(dec.state)]) == 0'u32:
        let idx = int(dec.state) * LzmaNumPosStatesMax + posState
        if rc.decodeBit(dec.probs.isRep0Long[idx]) == 0'u32:
          dec.state = lzmaStateAfterShortRep(dec.state)
          if sizeKnown and produced >= uncompressedSize:
            raise packitFormat("LZMA match exceeds declared uncompressed size")
          ensureCapacity(1'u64)
          if dec.rep0 == high(uint32):
            raise packitFormat("Invalid LZMA repeat distance")
          dict.copyMatch(dec.rep0 + 1'u32, 1'u32, output)
          inc produced
          if output.len >= LzmaStreamFlushSize:
            flushOutput()
          continue
      else:
        var dist: uint32
        if rc.decodeBit(dec.probs.isRepG1[int(dec.state)]) == 0'u32:
          dist = dec.rep1
        else:
          if rc.decodeBit(dec.probs.isRepG2[int(dec.state)]) == 0'u32:
            dist = dec.rep2
          else:
            dist = dec.rep3
            dec.rep3 = dec.rep2
          dec.rep2 = dec.rep1
        dec.rep1 = dec.rep0
        dec.rep0 = dist
      dec.state = lzmaStateAfterRep(dec.state)
      let lenSymbol = decodeLenSymbol(rc, dec.probs.repLenEnc, posState)
      let length = lenSymbol + LzmaMatchMinLen
      if sizeKnown and uint64(length) > uncompressedSize - produced:
        raise packitFormat("LZMA rep match exceeds declared uncompressed size")
      ensureCapacity(uint64(length))
      if dec.rep0 == high(uint32):
        raise packitFormat("Invalid LZMA repeat distance")
      dict.copyMatch(dec.rep0 + 1'u32, length, output)
      produced += uint64(length)

    if output.len >= LzmaStreamFlushSize:
      flushOutput()

  flushOutput()
  if not sizeKnown and not result.endMarker:
    raise packitFormat("Truncated LZMA stream (missing end marker)")
  rc.finishStream()
  if not src.atEnd:
    raise packitFormat("Trailing data after LZMA stream")
  result.bytesWritten = produced
