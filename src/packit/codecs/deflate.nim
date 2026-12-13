## Pure Nim DEFLATE (RFC 1951) codec.
##
## Supports decompression of stored, fixed-Huffman, and dynamic-Huffman blocks.
## Compression uses LZ77 + fixed Huffman (sufficient for Phase 1 MVP).

import ../types
import ../errors
import ./codec_base

type
  DeflateCodec* = ref object of Codec

proc newDeflateCodec*(): DeflateCodec =
  ## Create a deflate codec.
  DeflateCodec(kind: ccDeflate)

method name*(c: DeflateCodec): string = "deflate"

# -----------------------------
# Bit reader (LSB-first, RFC1951)
# -----------------------------

type
  BitReader = object
    data: seq[byte]
    pos: int      # byte position
    bitBuf: uint32
    bitCount: int

proc initBitReader(data: seq[byte]): BitReader =
  BitReader(data: data, pos: 0, bitBuf: 0'u32, bitCount: 0)

proc ensureBits(br: var BitReader; n: int) =
  ## Ensure at least `n` bits are in the buffer.
  while br.bitCount < n:
    if br.pos >= br.data.len:
      # Allow reading past end as zeros only when exactly aligned? Better error.
      raise packitCodec("Unexpected end of deflate stream")
    br.bitBuf = br.bitBuf or (uint32(br.data[br.pos]) shl br.bitCount)
    inc br.pos
    inc br.bitCount, 8

proc peekBits(br: var BitReader; n: int): uint32 =
  if n == 0: return 0'u32
  br.ensureBits(n)
  br.bitBuf and ((1'u32 shl n) - 1'u32)

proc dropBits(br: var BitReader; n: int) =
  if n == 0: return
  # ensureBits may not have been called for n==0, but caller usually peeked
  if br.bitCount < n:
    br.ensureBits(n)
  br.bitBuf = br.bitBuf shr n
  br.bitCount -= n

proc readBits(br: var BitReader; n: int): uint32 =
  result = br.peekBits(n)
  br.dropBits(n)

proc alignToByte(br: var BitReader) =
  ## Discard remaining bits in current byte.
  let drop = br.bitCount mod 8
  if drop != 0:
    br.dropBits(drop)

# -----------------------------
# Huffman decoding
# -----------------------------

type
  HuffNode = object
    sym: int32        # symbol or -1
    left: int32       # index or -1
    right: int32      # index or -1

  HuffTree = object
    nodes: seq[HuffNode]
    root: int32

proc newNode(nodes: var seq[HuffNode]; sym: int32 = -1): int32 =
  result = int32(nodes.len)
  nodes.add(HuffNode(sym: sym, left: -1, right: -1))

proc addCode(tree: var HuffTree; code: uint32; bitLen: int; sym: int32) =
  ## Add a symbol with reversed-bit Huffman code (RFC1951 bit order).
  var cur = tree.root
  # bits are read LSB-first; the first bit of the code is the least significant bit.
  for i in 0 ..< bitLen:
    let bit = (code shr i) and 1'u32
    if bit == 0'u32:
      if tree.nodes[cur].left < 0:
        let n = newNode(tree.nodes)
        tree.nodes[cur].left = n
      cur = tree.nodes[cur].left
    else:
      if tree.nodes[cur].right < 0:
        let n = newNode(tree.nodes)
        tree.nodes[cur].right = n
      cur = tree.nodes[cur].right
  if tree.nodes[cur].sym != -1:
    raise packitCodec("Invalid Huffman tree: duplicate code")
  if tree.nodes[cur].left != -1 or tree.nodes[cur].right != -1:
    raise packitCodec("Invalid Huffman tree: prefix conflict")
  tree.nodes[cur].sym = sym

proc buildTree(codeLengths: openArray[int]; maxBits: int): HuffTree =
  ## Build a Huffman tree from code lengths (RFC1951 algorithm).
  ## Returns an empty tree if there are no codes.
  result.nodes = @[]
  result.root = newNode(result.nodes)
  var blCount = newSeq[int](maxBits + 1)
  var maxCodeLen = 0
  for l in codeLengths:
    if l < 0 or l > maxBits:
      raise packitCodec("Invalid Huffman code length")
    if l > 0:
      inc blCount[l]
      if l > maxCodeLen:
        maxCodeLen = l
  if maxCodeLen == 0:
    return result

  var nextCode = newSeq[uint32](maxBits + 1)
  var code: uint32 = 0
  for bits in 1 .. maxBits:
    code = (code + uint32(blCount[bits - 1])) shl 1
    nextCode[bits] = code

  # Assign codes by symbol order.
  for sym, l in codeLengths:
    if l != 0:
      if nextCode[l] > ((1'u32 shl l) - 1'u32):
        raise packitCodec("Over-subscribed Huffman tree")
      let c = nextCode[l]
      # RFC1951 canonical codes are given as bit strings (MSB-first on paper).
      # The stream transmits the code in bit-string order (first bit first),
      # which corresponds to the LSB-first packing of the integer whose bit0 is
      # that first bit. Reverse the canonical integer so addCode (which walks
      # bit0 upward) follows the actual stream bit order.
      var rev: uint32 = 0
      for i in 0 ..< l:
        if ((c shr (l - 1 - i)) and 1'u32) != 0'u32:
          rev = rev or (1'u32 shl i)
      addCode(result, rev, l, int32(sym))
      inc nextCode[l]
  result

proc decodeSymbol(br: var BitReader; tree: HuffTree): int =
  ## Decode one symbol from the bitstream using the tree.
  var cur = tree.root
  if cur < 0 or (tree.nodes[cur].left < 0 and tree.nodes[cur].right < 0 and tree.nodes[cur].sym < 0):
    raise packitCodec("Empty Huffman tree")
  # Handle single-symbol trees (degenerate but possible): code length 1.
  if tree.nodes[cur].sym >= 0:
    # Consume one bit if present? In practice single-symbol trees have len 1.
    # But our builder doesn't produce sym at root except empty; keep safe.
    return int(tree.nodes[cur].sym)
  while true:
    let bit = readBits(br, 1)
    let next = if bit == 0'u32: tree.nodes[cur].left else: tree.nodes[cur].right
    if next < 0:
      raise packitCodec("Invalid Huffman code")
    cur = next
    let sym = tree.nodes[cur].sym
    if sym >= 0:
      return int(sym)

# -----------------------------
# Fixed Huffman tables
# -----------------------------

proc buildFixedLitLenTree(): HuffTree =
  var lengths = newSeq[int](288)
  for i in 0 .. 143: lengths[i] = 8
  for i in 144 .. 255: lengths[i] = 9
  for i in 256 .. 279: lengths[i] = 7
  for i in 280 .. 287: lengths[i] = 8
  buildTree(lengths, 15)

proc buildFixedDistTree(): HuffTree =
  var lengths = newSeq[int](32)
  for i in 0 .. 31: lengths[i] = 5
  buildTree(lengths, 15)

let FixedLitLenTree* = buildFixedLitLenTree()
let FixedDistTree* = buildFixedDistTree()

# -----------------------------
# Length/Distance tables
# -----------------------------

type
  LenExtra = object
    baseLen: int
    extraBits: int

  DistExtra = object
    baseDist: int
    extraBits: int

proc makeLengthTable(): array[29, LenExtra] =
  # Codes 257..285
  result[0] = LenExtra(baseLen: 3, extraBits: 0)    # 257
  result[1] = LenExtra(baseLen: 4, extraBits: 0)
  result[2] = LenExtra(baseLen: 5, extraBits: 0)
  result[3] = LenExtra(baseLen: 6, extraBits: 0)
  result[4] = LenExtra(baseLen: 7, extraBits: 0)
  result[5] = LenExtra(baseLen: 8, extraBits: 0)
  result[6] = LenExtra(baseLen: 9, extraBits: 0)
  result[7] = LenExtra(baseLen: 10, extraBits: 0)
  result[8] = LenExtra(baseLen: 11, extraBits: 1)
  result[9] = LenExtra(baseLen: 13, extraBits: 1)
  result[10] = LenExtra(baseLen: 15, extraBits: 1)
  result[11] = LenExtra(baseLen: 17, extraBits: 1)
  result[12] = LenExtra(baseLen: 19, extraBits: 2)
  result[13] = LenExtra(baseLen: 23, extraBits: 2)
  result[14] = LenExtra(baseLen: 27, extraBits: 2)
  result[15] = LenExtra(baseLen: 31, extraBits: 2)
  result[16] = LenExtra(baseLen: 35, extraBits: 3)
  result[17] = LenExtra(baseLen: 43, extraBits: 3)
  result[18] = LenExtra(baseLen: 51, extraBits: 3)
  result[19] = LenExtra(baseLen: 59, extraBits: 3)
  result[20] = LenExtra(baseLen: 67, extraBits: 4)
  result[21] = LenExtra(baseLen: 83, extraBits: 4)
  result[22] = LenExtra(baseLen: 99, extraBits: 4)
  result[23] = LenExtra(baseLen: 115, extraBits: 4)
  result[24] = LenExtra(baseLen: 131, extraBits: 5)
  result[25] = LenExtra(baseLen: 163, extraBits: 5)
  result[26] = LenExtra(baseLen: 195, extraBits: 5)
  result[27] = LenExtra(baseLen: 227, extraBits: 5)
  result[28] = LenExtra(baseLen: 258, extraBits: 0) # 285

proc makeDistTable(): array[30, DistExtra] =
  result[0] = DistExtra(baseDist: 1, extraBits: 0)
  result[1] = DistExtra(baseDist: 2, extraBits: 0)
  result[2] = DistExtra(baseDist: 3, extraBits: 0)
  result[3] = DistExtra(baseDist: 4, extraBits: 0)
  result[4] = DistExtra(baseDist: 5, extraBits: 1)
  result[5] = DistExtra(baseDist: 7, extraBits: 1)
  result[6] = DistExtra(baseDist: 9, extraBits: 2)
  result[7] = DistExtra(baseDist: 13, extraBits: 2)
  result[8] = DistExtra(baseDist: 17, extraBits: 3)
  result[9] = DistExtra(baseDist: 25, extraBits: 3)
  result[10] = DistExtra(baseDist: 33, extraBits: 4)
  result[11] = DistExtra(baseDist: 49, extraBits: 4)
  result[12] = DistExtra(baseDist: 65, extraBits: 5)
  result[13] = DistExtra(baseDist: 97, extraBits: 5)
  result[14] = DistExtra(baseDist: 129, extraBits: 6)
  result[15] = DistExtra(baseDist: 193, extraBits: 6)
  result[16] = DistExtra(baseDist: 257, extraBits: 7)
  result[17] = DistExtra(baseDist: 385, extraBits: 7)
  result[18] = DistExtra(baseDist: 513, extraBits: 8)
  result[19] = DistExtra(baseDist: 769, extraBits: 8)
  result[20] = DistExtra(baseDist: 1025, extraBits: 9)
  result[21] = DistExtra(baseDist: 1537, extraBits: 9)
  result[22] = DistExtra(baseDist: 2049, extraBits: 10)
  result[23] = DistExtra(baseDist: 3073, extraBits: 10)
  result[24] = DistExtra(baseDist: 4097, extraBits: 11)
  result[25] = DistExtra(baseDist: 6145, extraBits: 11)
  result[26] = DistExtra(baseDist: 8193, extraBits: 12)
  result[27] = DistExtra(baseDist: 12289, extraBits: 12)
  result[28] = DistExtra(baseDist: 16385, extraBits: 13)
  result[29] = DistExtra(baseDist: 24577, extraBits: 13)

const
  LengthTable = makeLengthTable()
  DistTable = makeDistTable()

proc lengthFromCode(br: var BitReader; code: int): int =
  let idx = code - 257
  if idx < 0 or idx >= LengthTable.len:
    raise packitCodec("Invalid length code: " & $code)
  let e = LengthTable[idx]
  e.baseLen + int(readBits(br, e.extraBits))

proc distFromCode(br: var BitReader; code: int): int =
  if code < 0 or code >= DistTable.len:
    raise packitCodec("Invalid distance code: " & $code)
  let e = DistTable[code]
  e.baseDist + int(readBits(br, e.extraBits))

# -----------------------------
# Inflate (decompression)
# -----------------------------

proc copyMatch(outBuf: var seq[byte]; dist: int; length: int; maxOut: uint64) =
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

proc inflateStored(br: var BitReader; outBuf: var seq[byte]; maxOut: uint64) =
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

proc decodeCodeLengths(br: var BitReader; nLitLen, nDist, nCodeLen: int): (HuffTree, HuffTree) =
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

proc inflateBlock(br: var BitReader; outBuf: var seq[byte]; maxOut: uint64; litTree, distTree: HuffTree) =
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

proc inflateConsumed*(input: openArray[byte]; maxOut: uint64 = 0'u64): tuple[output: seq[byte], consumed: int] =
  ## Decompress a raw DEFLATE stream and report how many input bytes were consumed.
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

proc inflate*(input: openArray[byte]; maxOut: uint64 = 0'u64): seq[byte] =
  ## Decompress a raw DEFLATE stream.
  inflateConsumed(input, maxOut).output

# -----------------------------
# Inflate to sink (bounded output memory)
# -----------------------------

const
  InflateWindowSize = 32 * 1024
  InflateFlushSize = 16 * 1024

type
  InflateState = object
    window: seq[byte]      # last 32 KiB of output (back-reference history)
    pending: seq[byte]     # output awaiting a sink flush
    total: uint64
    maxOut: uint64
    sink: DataSink

proc flushPending(st: var InflateState) =
  if st.pending.len > 0:
    st.sink(st.pending)
    st.pending.setLen(0)

proc trimWindow(st: var InflateState) =
  # Keep a generous amount before compacting so the copy is amortized.
  if st.window.len > InflateWindowSize * 8:
    st.window = st.window[st.window.len - InflateWindowSize ..< st.window.len]

proc appendOutput(st: var InflateState; data: openArray[byte]) =
  if data.len == 0:
    return
  if st.maxOut > 0'u64 and st.total + uint64(data.len) > st.maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $st.maxOut & " bytes)")
  st.pending.add(data)
  st.window.add(data)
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
  # Build the match as one chunk (handles overlapping matches).
  var match = newSeq[byte](length)
  let start = st.window.len - dist
  if dist >= length:
    copyMem(addr match[0], addr st.window[start], length)
  else:
    for i in 0 ..< length:
      match[i] = (if i < dist: st.window[start + i] else: match[i - dist])
  st.appendOutput(match)

proc inflateStoredToSink(br: var BitReader; st: var InflateState) =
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

proc inflateBlockToSink(br: var BitReader; st: var InflateState;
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

proc inflateToSinkConsumed*(input: openArray[byte]; sink: DataSink;
                            maxOut: uint64 = 0'u64): tuple[written: uint64, consumed: int] =
  ## Decompress a raw DEFLATE stream to `sink` and report bytes consumed.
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

proc inflateToSink*(input: openArray[byte]; sink: DataSink;
                    maxOut: uint64 = 0'u64): uint64 =
  ## Decompress a raw DEFLATE stream, emitting output chunks to `sink`.
  ##
  ## Unlike `inflate`, the full output is never held in memory: only a 32 KiB
  ## back-reference window and a small flush buffer are kept.
  inflateToSinkConsumed(input, sink, maxOut).written

method decompressToSink*(c: DeflateCodec; input: openArray[byte]; sink: DataSink;
                         opts: CodecOptions = defaultCodecOptions()): uint64 =
  inflateToSink(input, sink, opts.maxDecompressedSize)

# -----------------------------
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
# Codec interface
# -----------------------------

method compress*(c: DeflateCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  let lvl = clampDeflateLevel(opts.level)
  deflateCompress(input, lvl)

method decompress*(c: DeflateCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] =
  result = inflate(input, opts.maxDecompressedSize)
  ensureWithinLimit(result.len, opts)
