## Pure Nim DEFLATE (RFC 1951) decompression.
##
## Supports stored, fixed-Huffman, and dynamic-Huffman blocks, plus a
## bounded-memory sink variant (32 KiB history window).

import ../types
import ../errors
import ./codec_base
import ./deflate_common
import ./inflate_fast
import ./inflate_fast2
import ./inflate_state
export deflate_common

# Inflate (decompression)
# -----------------------------

proc copyMatch(outBuf: var seq[byte]; dist: int; length: int; maxOut: uint64) {.gcsafe.} =
  if dist <= 0 or dist > outBuf.len:
    raise packitCodec("Invalid back-reference distance")
  if maxOut > 0'u64 and uint64(outBuf.len) + uint64(length) > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
  let start = outBuf.len - dist
  var i = 0
  # Byte-by-byte to handle overlapping matches.
  while i < length:
    outBuf.add(outBuf[start + (i mod dist)])
    inc i

proc inflateStored(br: var BitReader; outBuf: var seq[byte]; maxOut: uint64) {.gcsafe.} =
  br.alignToByte()
  # Read LEN and NLEN directly from byte stream.
  if br.bitCount != 0:
    # Should be aligned, but be safe.
    br.bitBuf = 0
    br.bitCount = 0
  if br.pos + 4 > br.data.len:
    raise packitCodec("Truncated stored deflate block")
  let len = int(br.data[br.pos]) or (int(br.data[br.pos + 1]) shl 8)
  let nlen = int(br.data[br.pos + 2]) or (int(br.data[br.pos + 3]) shl 8)
  br.pos += 4
  if (len xor 0xffff) != nlen:
    raise packitCodec("Invalid stored block length")
  if br.pos + len > br.data.len:
    raise packitCodec("Truncated stored block data")
  if maxOut > 0'u64 and uint64(outBuf.len) + uint64(len) > maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
  let start = outBuf.len
  outBuf.setLen(start + len)
  if len > 0:
    copyMem(addr outBuf[start], addr br.data[br.pos], len)
  br.pos += len

proc decodeCodeLengths*(br: var BitReader; nLitLen, nDist, nCodeLen: int): (HuffTree, HuffTree) {.gcsafe.} =
  # Read code length alphabet in the prescribed order.
  const codeLenOrder = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
  var codeLenLengths = newSeq[int](19)
  for i in 0 ..< nCodeLen:
    codeLenLengths[codeLenOrder[i]] = int(readBits(br, 3))
  let codeLenTree = buildTree(codeLenLengths, 7)

  var allLengths = newSeq[int](nLitLen + nDist)
  var i = 0
  while i < allLengths.len:
    let sym = decodeSymbol(br, codeLenTree)
    if sym >= 0 and sym <= 15:
      allLengths[i] = sym
      inc i
    elif sym == 16:
      if i == 0:
        raise packitCodec("Invalid deflate code length repeat")
      let repeatCount = 3 + int(readBits(br, 2))
      if i + repeatCount > allLengths.len:
        raise packitCodec("Code length repeat exceeds alphabet")
      let prev = allLengths[i - 1]
      for _ in 0 ..< repeatCount:
        allLengths[i] = prev
        inc i
    elif sym == 17:
      let repeatCount = 3 + int(readBits(br, 3))
      if i + repeatCount > allLengths.len:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< repeatCount:
        allLengths[i] = 0
        inc i
    elif sym == 18:
      let repeatCount = 11 + int(readBits(br, 7))
      if i + repeatCount > allLengths.len:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< repeatCount:
        allLengths[i] = 0
        inc i
    else:
      raise packitCodec("Invalid code length symbol: " & $sym)

  if i != allLengths.len:
    raise packitCodec("Incomplete code length table")

  let litLenLengths = allLengths[0 ..< nLitLen]
  let distLengths = allLengths[nLitLen ..< allLengths.len]
  let litTree = buildTree(litLenLengths, 15)
  let distTree = buildTree(distLengths, 15)
  (litTree, distTree)

proc inflateBlock(br: var BitReader; outBuf: var seq[byte]; maxOut: uint64; litTree, distTree: HuffTree) {.gcsafe.} =
  while true:
    let sym = decodeSymbol(br, litTree)
    if sym < 256:
      if maxOut > 0'u64 and uint64(outBuf.len) + 1'u64 > maxOut:
        raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
      outBuf.add(byte(sym))
    elif sym == 256:
      break
    else:
      let length = lengthFromCode(br, sym)
      let distCode = decodeSymbol(br, distTree)
      let dist = distFromCode(br, distCode)
      copyMatch(outBuf, dist, length, maxOut)

proc inflateConsumedRef*(input: openArray[byte]; maxOut: uint64 = 0'u64): tuple[output: seq[byte], consumed: int] {.gcsafe.} =
  ## Reference (bit-by-bit) decoder; kept as fallback/test oracle.
  ##
  ## `consumed` is the number of bytes the deflate stream occupies (rounded up
  ## to a whole byte when the stream ends mid-byte). This supports concatenated
  ## stream containers such as gzip.
  if input.len == 0:
    return (@[], 0)
  var data = newSeq[byte](input.len)
  if input.len > 0:
    copyMem(addr data[0], unsafeAddr input[0], input.len)
  var br = initBitReader(data)
  var outBuf: seq[byte] = @[]
  var finalBlock = false
  while not finalBlock:
    let bfinal = readBits(br, 1)
    let btype = readBits(br, 2)
    finalBlock = (bfinal == 1'u32)
    case btype
    of 0'u32:
      inflateStored(br, outBuf, maxOut)
    of 1'u32:
      inflateBlock(br, outBuf, maxOut, FixedLitLenTree, FixedDistTree)
    of 2'u32:
      let hlit = int(readBits(br, 5)) + 257
      let hdist = int(readBits(br, 5)) + 1
      let hclen = int(readBits(br, 4)) + 4
      let (litTree, distTree) = decodeCodeLengths(br, hlit, hdist, hclen)
      inflateBlock(br, outBuf, maxOut, litTree, distTree)
    else:
      raise packitCodec("Invalid deflate block type")
  # Bytes consumed = bytes advanced minus whole bytes still buffered as unread bits.
  let consumed = br.pos - (br.bitCount div 8)
  (outBuf, consumed)

proc inflateConsumed*(input: openArray[byte]; maxOut: uint64 = 0'u64): tuple[output: seq[byte], consumed: int] {.gcsafe.} =
  ## Decompress a raw DEFLATE stream and report consumed bytes.
  ##
  ## Fast table-driven core (`inflate_fast`, Task A); falls back to
  ## the reference decoder only when the fast path is unavailable
  ## on this host (e.g. big-endian). Corrupt input raises the same
  ## PackitCodecError/PackitLimitError from either path.
  if input.len == 0:
    return (@[], 0)
  when cpuEndian == bigEndian:
    inflateConsumedRef(input, maxOut)
  else:
    try:
      inflateFastConsumed(input, maxOut)
    except PackitUnsupportedError:
      inflateConsumedRef(input, maxOut)

proc inflate*(input: openArray[byte]; maxOut: uint64 = 0'u64): seq[byte] {.gcsafe.} =
  ## Decompress a raw DEFLATE stream.
  inflateConsumed(input, maxOut).output

proc inflateInto*(input: openArray[byte]; dst: var seq[byte];
                  maxOut: uint64 = 0'u64;
                  expectedSize: uint64 = 0'u64): int {.gcsafe.} =
  ## Decompress a raw DEFLATE stream into `dst` (preallocated by caller).
  ## Returns bytes written. Uses the fast path when available.
  ##
  ## When `expectedSize > 0`, the caller knows the exact output size
  ## (e.g. ZIP central directory) and the known-size `inflate_fast2`
  ## decoder is used; a mismatch is a codec error. Otherwise the
  ## growable table-driven decoder is used.
  if expectedSize > 0'u64:
    if maxOut > 0'u64 and expectedSize > maxOut:
      raise packitLimit("Decompressed size exceeds limit (" & $maxOut & " bytes)")
    if expectedSize > uint64(high(int) - 320):
      raise packitLimit("Decompressed size exceeds limit")
    if input.len == 0:
      if dst.len != 0:
        dst.setLen(0)
      return 0
    if expectedSize > maxDeflateExpandedSize(input.len):
      raise packitCodec("Declared decompressed size exceeds maximum DEFLATE expansion for input")
    when cpuEndian == bigEndian:
      var r = inflateConsumedRef(input, maxOut)
      if uint64(r.output.len) != expectedSize:
        raise packitCodec("Deflate output size mismatch")
      let n = r.output.len
      dst = move(r.output)
      return n
    else:
      try:
        return inflateFast2Into(input, dst, int(expectedSize), maxOut)
      except PackitUnsupportedError:
        var r = inflateConsumedRef(input, maxOut)
        if uint64(r.output.len) != expectedSize:
          raise packitCodec("Deflate output size mismatch")
        let n = r.output.len
        dst = move(r.output)
        return n
  if input.len == 0:
    if dst.len != 0:
      dst.setLen(0)
    return 0
  when cpuEndian == bigEndian:
    let r = inflateConsumedRef(input, maxOut)
    dst = r.output
    return r.output.len
  else:
    try:
      return inflateStatefulInto(input, dst, maxOut)
    except PackitUnsupportedError:
      let r = inflateConsumedRef(input, maxOut)
      dst = r.output
      return r.output.len

# -----------------------------

# Inflate to sink (bounded output memory)
# -----------------------------

const
  InflateWindowSize = 32 * 1024
  InflateFlushSize = 16 * 1024

type
  InflateState* = object
    window*: seq[byte]      # last 32 KiB of output (back-reference history)
    pending*: seq[byte]     # output awaiting a sink flush
    total*: uint64
    maxOut*: uint64
    sink*: DataSink

proc flushPending*(st: var InflateState) =
  if st.pending.len > 0:
    st.sink(st.pending)
    st.pending.setLen(0)

proc trimWindow(st: var InflateState) {.gcsafe.} =
  # Compact once the history is a few windows long: shift down by whole
  # windows so the copy is amortized (perf: window.add dominated).
  if st.window.len > InflateWindowSize * 8:
    let drop = st.window.len - InflateWindowSize * 4
    copyMem(addr st.window[0], addr st.window[drop], InflateWindowSize * 4)
    st.window.setLen(InflateWindowSize * 4)

proc appendOutput(st: var InflateState; data: openArray[byte]) =
  if data.len == 0:
    return
  if st.maxOut > 0'u64 and st.total + uint64(data.len) > st.maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $st.maxOut & " bytes)")
  # Grow both buffers once, then copy the chunk in one go (avoids the
  # per-byte `add`/setLen churn measured in the incremental profile).
  let p0 = st.pending.len
  let w0 = st.window.len
  st.pending.setLen(p0 + data.len)
  st.window.setLen(w0 + data.len)
  copyMem(addr st.pending[p0], unsafeAddr data[0], data.len)
  copyMem(addr st.window[w0], unsafeAddr data[0], data.len)
  inc st.total, uint64(data.len)
  st.trimWindow()
  if st.pending.len >= InflateFlushSize:
    st.flushPending()

proc appendByte(st: var InflateState; b: byte) =
  if st.maxOut > 0'u64 and st.total + 1'u64 > st.maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $st.maxOut & " bytes)")
  st.pending.add(b)
  st.window.add(b)
  inc st.total
  st.trimWindow()
  if st.pending.len >= InflateFlushSize:
    st.flushPending()

proc copyMatchToSink(st: var InflateState; dist, length: int) =
  if dist <= 0 or dist > st.window.len:
    raise packitCodec("Invalid back-reference distance")
  if st.maxOut > 0'u64 and st.total + uint64(length) > st.maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $st.maxOut & " bytes)")
  # Append the match directly to pending+window (handles overlaps by
  # expanding into the target itself, dist bytes behind the write).
  let p0 = st.pending.len
  let w0 = st.window.len
  st.pending.setLen(p0 + length)
  st.window.setLen(w0 + length)
  let start = w0 - dist
  if dist >= length:
    copyMem(addr st.pending[p0], addr st.window[start], length)
    copyMem(addr st.window[w0], addr st.window[start], length)
  else:
    for i in 0 ..< length:
      # Source may refer to bytes written earlier in this same match.
      let b = st.window[start + i]
      st.window[w0 + i] = b
      st.pending[p0 + i] = b
  inc st.total, uint64(length)
  st.trimWindow()
  if st.pending.len >= InflateFlushSize:
    st.flushPending()

proc inflateStoredToSink*(br: var BitReader; st: var InflateState) =
  br.alignToByte()
  if br.bitCount != 0:
    br.bitBuf = 0
    br.bitCount = 0
  if br.pos + 4 > br.data.len:
    raise packitCodec("Truncated stored deflate block")
  let len = int(br.data[br.pos]) or (int(br.data[br.pos + 1]) shl 8)
  let nlen = int(br.data[br.pos + 2]) or (int(br.data[br.pos + 3]) shl 8)
  br.pos += 4
  if (len xor 0xffff) != nlen:
    raise packitCodec("Invalid stored block length")
  if br.pos + len > br.data.len:
    raise packitCodec("Truncated stored block data")
  if len > 0:
    st.appendOutput(br.data.toOpenArray(br.pos, br.pos + len - 1))
  br.pos += len

proc inflateBlockToSink*(br: var BitReader; st: var InflateState;
                        litTree, distTree: HuffTree) =
  while true:
    let sym = decodeSymbol(br, litTree)
    if sym < 256:
      st.appendByte(byte(sym))
    elif sym == 256:
      break
    else:
      let length = lengthFromCode(br, sym)
      let distCode = decodeSymbol(br, distTree)
      let dist = distFromCode(br, distCode)
      st.copyMatchToSink(dist, length)

proc inflateToSinkConsumedRef*(input: openArray[byte]; sink: DataSink;
                            maxOut: uint64 = 0'u64): tuple[written: uint64, consumed: int] =
  ## Reference sink decoder (bit-by-bit); fallback/test oracle.
  ##
  ## Only a 32 KiB back-reference window and a small flush buffer are kept.
  if input.len == 0:
    return (0'u64, 0)
  var data = newSeq[byte](input.len)
  copyMem(addr data[0], unsafeAddr input[0], input.len)
  var br = initBitReader(data)
  var st = InflateState(sink: sink, maxOut: maxOut)
  var finalBlock = false
  while not finalBlock:
    let bfinal = readBits(br, 1)
    let btype = readBits(br, 2)
    finalBlock = (bfinal == 1'u32)
    case btype
    of 0'u32:
      inflateStoredToSink(br, st)
    of 1'u32:
      inflateBlockToSink(br, st, FixedLitLenTree, FixedDistTree)
    of 2'u32:
      let hlit = int(readBits(br, 5)) + 257
      let hdist = int(readBits(br, 5)) + 1
      let hclen = int(readBits(br, 4)) + 4
      let (litTree, distTree) = decodeCodeLengths(br, hlit, hdist, hclen)
      inflateBlockToSink(br, st, litTree, distTree)
    else:
      raise packitCodec("Invalid deflate block type")
  st.flushPending()
  let consumed = br.pos - (br.bitCount div 8)
  (st.total, consumed)

proc inflateToSinkConsumed*(input: openArray[byte]; sink: DataSink;
                            maxOut: uint64 = 0'u64): tuple[written: uint64, consumed: int] =
  ## Decompress to `sink` via the fast core (Task A); see
  ## `inflateConsumed` for fallback rules. Only a 32 KiB history
  ## window and a small pending buffer are retained.
  if input.len == 0:
    return (0'u64, 0)
  when cpuEndian == bigEndian:
    inflateToSinkConsumedRef(input, sink, maxOut)
  else:
    try:
      inflateStatefulConsumed(input, sink, maxOut)
    except PackitUnsupportedError:
      inflateToSinkConsumedRef(input, sink, maxOut)

proc inflateToSink*(input: openArray[byte]; sink: DataSink;
                    maxOut: uint64 = 0'u64): uint64 =
  ## Decompress a raw DEFLATE stream, emitting output chunks to `sink`.
  ##
  ## Unlike `inflate`, the full output is never held in memory: only a 32 KiB
  ## back-reference window and a small flush buffer are kept.
  inflateToSinkConsumed(input, sink, maxOut).written

# -----------------------------
