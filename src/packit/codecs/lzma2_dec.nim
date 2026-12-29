## LZMA2 chunk parser and decoder.
##
## The decoder reads a complete LZMA2 stream from a sequential byte source
## exposing ``readByte()`` and ``readExact(n)``. It preserves dictionary and
## LZMA model state across chunks exactly as required by the LZMA2 reset
## rules, emits decoded data per chunk, and stops at the 0x00 end marker.

import ../errors
import ./codec_base
import ./lzma_common
import ./lzma_dict
import ./lzma_dec
import ./xz_common
import ./xz_input

type
  Lzma2DecodeResult* = object
    consumed*: uint64
    produced*: uint64

  Lzma2Decoder* = object
    dict*: LzmaDictionary
    lzma*: LzmaDecoder
    needProps*: bool
    needDictReset*: bool
    done*: bool

proc initLzma2Decoder*(dictionarySize: uint32;
                       maxMemoryUsage: uint64): Lzma2Decoder =
  ## Initialize an LZMA2 decoder with the declared dictionary size.
  ## The dictionary size is validated against ``maxMemoryUsage`` before
  ## any dictionary storage is allocated.
  let memLimit =
    if maxMemoryUsage == 0'u64: XzDefaultMaxMemoryUsage
    else: maxMemoryUsage
  const modelOverhead = 32'u64 * 1024'u64
  if uint64(dictionarySize) + modelOverhead > memLimit:
    raise packitLimit("LZMA2 dictionary of " & $dictionarySize &
      " bytes exceeds maxMemoryUsage (" & $memLimit & " bytes)")
  if uint64(dictionarySize) > uint64(high(int)):
    raise packitLimit("LZMA2 dictionary is too large for this platform")
  result.dict = initLzmaDictionary(dictionarySize)
  result.lzma = LzmaDecoder()
  result.needProps = true
  result.needDictReset = true
  result.done = false

proc resetLzma2Decoder*(dec: var Lzma2Decoder) =
  dec.dict.reset()
  dec.lzma.resetLzmaDecoder()
  dec.needProps = true
  dec.needDictReset = true
  dec.done = false

proc readBounded(src: XzByteSource; consumed: var uint64; maxInput: uint64): byte =
  if maxInput > 0'u64 and consumed >= maxInput:
    raise packitFormat("LZMA2 compressed data exceeds declared compressed size")
  result = src.readByte()
  inc consumed

proc readExactBounded(src: XzByteSource; consumed: var uint64; maxInput: uint64;
                      n: int): seq[byte] =
  if n < 0:
    raise packitFormat("Negative LZMA2 read size")
  if maxInput > 0'u64 and uint64(n) > maxInput - consumed:
    raise packitFormat("LZMA2 compressed data exceeds declared compressed size")
  result = src.readExact(n)
  consumed += uint64(n)

proc decodeLzma2Stream*(dec: var Lzma2Decoder; src: XzByteSource; emit: DataSink;
                           maxOutput: uint64 = 0'u64;
                           maxInput: uint64 = 0'u64): Lzma2DecodeResult =
  ## Decode one LZMA2 stream up to and including its 0x00 end marker.
  ## Returns compressed bytes consumed and uncompressed bytes produced.
  ## ``maxOutput`` is the maximum bytes this stream may produce (0=no limit);
  ## ``maxInput`` is the maximum compressed bytes allowed (0=no limit).
  if dec.done:
    return
  var consumed = 0'u64
  var produced = 0'u64
  var compressedChunk: seq[byte] = @[]

  while true:
    let control = readBounded(src, consumed, maxInput)
    if control == 0'u8:
      dec.done = true
      break

    let isCompressed = control >= 0x80'u8
    if not isCompressed and control > 2'u8:
      raise packitFormat("Invalid LZMA2 control byte: " & $control)

    let resetDict = control >= 0xE0'u8 or control == 1'u8
    if resetDict:
      dec.needProps = true
      dec.needDictReset = true
    elif dec.needDictReset:
      raise packitFormat("LZMA2 stream must start with a dictionary reset chunk")

    var needReadProps = false
    var needStateReset = false
    if isCompressed:
      if control >= 0xC0'u8:
        dec.needProps = false
        needReadProps = true
      elif dec.needProps:
        raise packitFormat("LZMA2 LZMA chunk before properties were set")
      elif control >= 0xA0'u8:
        needStateReset = true

    if dec.needDictReset:
      dec.dict.reset()
      dec.needDictReset = false

    var uncompressedSize: uint32
    var compressedSize: uint32
    if isCompressed:
      let b0 = readBounded(src, consumed, maxInput)
      let b1 = readBounded(src, consumed, maxInput)
      uncompressedSize = ((uint32(control and 0x1F'u8) shl 16) or
                          (uint32(b0) shl 8) or uint32(b1)) + 1'u32
      let c0 = readBounded(src, consumed, maxInput)
      let c1 = readBounded(src, consumed, maxInput)
      compressedSize = ((uint32(c0) shl 8) or uint32(c1)) + 1'u32
      if needReadProps:
        let p = readBounded(src, consumed, maxInput)
        let (lc, lp, pb) = parseLzmaPropsByte(p)
        dec.lzma.setLzmaProps(int(lc), int(lp), int(pb))
      elif needStateReset:
        dec.lzma.resetLzmaState()
      elif not dec.lzma.propsSet:
        raise packitFormat("LZMA2 LZMA chunk before properties were set")
    else:
      # Uncompressed chunk: control (0x01/0x02), 16-bit size-1, raw data.
      let b0 = readBounded(src, consumed, maxInput)
      let b1 = readBounded(src, consumed, maxInput)
      uncompressedSize = ((uint32(b0) shl 8) or uint32(b1)) + 1'u32
      compressedSize = uncompressedSize

    if maxOutput > 0'u64:
      if produced >= maxOutput or
          uint64(uncompressedSize) > maxOutput - produced:
        raise packitLimit("XZ decompressed size exceeds limit")

    if isCompressed:
      let payload = readExactBounded(src, consumed, maxInput, int(compressedSize))
      lzmaDecodeChunk(payload, uncompressedSize, dec.lzma, dec.dict,
                               compressedChunk)
      if compressedChunk.len > 0:
        emit(compressedChunk)
      produced += uint64(uncompressedSize)
    else:
      var remaining = int(uncompressedSize)
      while remaining > 0:
        let n = min(remaining, 64 * 1024)
        let payload = readExactBounded(src, consumed, maxInput, n)
        dec.dict.writeRaw(payload)
        emit(payload)
        produced += uint64(n)
        remaining -= n

  result.consumed = consumed
  result.produced = produced

type
  Lzma2MemOutput* = object
    ## Contiguous output buffer for memory-to-memory XZ decoding.
    ## ``data.len`` is the reserved capacity and ``pos`` is the produced size;
    ## callers shrink ``data`` to ``pos`` once decoding succeeds.
    data*: seq[byte]
    pos*: int

proc reserveMemOutput*(outBuf: var Lzma2MemOutput; additional: int) =
  if additional < 0:
    raise packitLimit("Negative LZMA2 output reservation")
  let need = outBuf.pos + additional
  if need <= outBuf.data.len:
    return
  var newCap = max(outBuf.data.len, 64 * 1024)
  while newCap < need:
    newCap =
      if newCap > high(int) div 2: need
      else: newCap * 2
  outBuf.data.setLenUninit(newCap)

proc decodeLzma2IntoMem*(dec: var Lzma2Decoder; src: XzByteSource;
                         outBuf: var Lzma2MemOutput;
                         maxOutput: uint64 = 0'u64;
                         maxInput: uint64 = 0'u64): Lzma2DecodeResult =
  ## Decode one LZMA2 stream into a contiguous output buffer that also acts
  ## as the dictionary history, avoiding a separate dictionary allocation and
  ## per-byte copies. Appends to ``outBuf`` at ``outBuf.pos``.
  if dec.done:
    return
  var consumed = 0'u64
  var produced = 0'u64
  let dictSize = dec.dict.maxCapacity
  var histTotal = dec.dict.totalProduced
  let blockStart = outBuf.pos

  while true:
    let control = readBounded(src, consumed, maxInput)
    if control == 0'u8:
      dec.done = true
      break

    let isCompressed = control >= 0x80'u8
    if not isCompressed and control > 2'u8:
      raise packitFormat("Invalid LZMA2 control byte: " & $control)

    let resetDict = control >= 0xE0'u8 or control == 1'u8
    if resetDict:
      dec.needProps = true
      dec.needDictReset = true
    elif dec.needDictReset:
      raise packitFormat("LZMA2 stream must start with a dictionary reset chunk")

    var needReadProps = false
    var needStateReset = false
    if isCompressed:
      if control >= 0xC0'u8:
        dec.needProps = false
        needReadProps = true
      elif dec.needProps:
        raise packitFormat("LZMA2 LZMA chunk before properties were set")
      elif control >= 0xA0'u8:
        needStateReset = true

    if dec.needDictReset:
      dec.dict.reset()
      histTotal = 0'u64
      dec.needDictReset = false

    var uncompressedSize: uint32
    var compressedSize: uint32
    if isCompressed:
      let b0 = readBounded(src, consumed, maxInput)
      let b1 = readBounded(src, consumed, maxInput)
      uncompressedSize = ((uint32(control and 0x1F'u8) shl 16) or
                          (uint32(b0) shl 8) or uint32(b1)) + 1'u32
      let c0 = readBounded(src, consumed, maxInput)
      let c1 = readBounded(src, consumed, maxInput)
      compressedSize = ((uint32(c0) shl 8) or uint32(c1)) + 1'u32
      if needReadProps:
        let p = readBounded(src, consumed, maxInput)
        let (lc, lp, pb) = parseLzmaPropsByte(p)
        dec.lzma.setLzmaProps(int(lc), int(lp), int(pb))
      elif needStateReset:
        dec.lzma.resetLzmaState()
      elif not dec.lzma.propsSet:
        raise packitFormat("LZMA2 LZMA chunk before properties were set")
    else:
      let b0 = readBounded(src, consumed, maxInput)
      let b1 = readBounded(src, consumed, maxInput)
      uncompressedSize = ((uint32(b0) shl 8) or uint32(b1)) + 1'u32
      compressedSize = uncompressedSize

    if maxOutput > 0'u64:
      if produced >= maxOutput or
          uint64(uncompressedSize) > maxOutput - produced:
        raise packitLimit("XZ decompressed size exceeds limit")

    if isCompressed:
      let payload = readExactBounded(src, consumed, maxInput,
                                     int(compressedSize))
      reserveMemOutput(outBuf, int(uncompressedSize))
      let basePtr =
        if outBuf.data.len > 0:
          cast[ptr UncheckedArray[byte]](addr outBuf.data[0])
        else:
          nil
      lzmaDecodeChunkMem(payload, uncompressedSize, dec.lzma, histTotal,
                         basePtr, outBuf.data.len, outBuf.pos, dictSize)
      outBuf.pos += int(uncompressedSize)
      produced += uint64(uncompressedSize)
    else:
      var remaining = int(uncompressedSize)
      while remaining > 0:
        let n = min(remaining, 64 * 1024)
        let payload = readExactBounded(src, consumed, maxInput, n)
        reserveMemOutput(outBuf, n)
        if n > 0:
          copyMem(addr outBuf.data[outBuf.pos], unsafeAddr payload[0], n)
        outBuf.pos += n
        histTotal += uint64(n)
        produced += uint64(n)
        remaining -= n

  # Keep the decoder's dictionary counter consistent for callers that reuse
  # or inspect the decoder after decoding.
  dec.dict.totalProduced = histTotal
  dec.dict.pos =
    if dictSize == 0'u32: 0'u32
    else: uint32(histTotal mod uint64(dictSize))
  if outBuf.pos < blockStart:
    raise packitCodec("LZMA2 memory output position moved backwards")
  result.consumed = consumed
  result.produced = produced
