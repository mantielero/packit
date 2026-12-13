## Pure Nim DEFLATE (RFC 1951) codec.
##
## Supports decompression of stored, fixed-Huffman, and dynamic-Huffman blocks.
## Compression uses LZ77 + fixed Huffman (sufficient for Phase 1 MVP).

import ../types
import ../errors
import ./codec_base

## Shared DEFLATE primitives: bit reader/writer sides used by both
## inflate and compress, Huffman tree building/decoding, fixed tables,
## and length/distance tables.

# -----------------------------

# Bit reader (LSB-first, RFC1951)
# -----------------------------

type
  BitReader* = object
    data*: seq[byte]
    pos*: int      # byte position
    bitBuf*: uint32
    bitCount*: int

proc initBitReader*(data: seq[byte]): BitReader {.gcsafe.} =
  BitReader(data: data, pos: 0, bitBuf: 0'u32, bitCount: 0)

proc ensureBits*(br: var BitReader; n: int) {.gcsafe.} =
  ## Ensure at least `n` bits are in the buffer.
  while br.bitCount < n:
    if br.pos >= br.data.len:
      # Allow reading past end as zeros only when exactly aligned? Better error.
      raise packitCodec("Unexpected end of deflate stream")
    br.bitBuf = br.bitBuf or (uint32(br.data[br.pos]) shl br.bitCount)
    inc br.pos
    inc br.bitCount, 8

proc peekBits*(br: var BitReader; n: int): uint32 {.gcsafe.} =
  if n == 0: return 0'u32
  br.ensureBits(n)
  br.bitBuf and ((1'u32 shl n) - 1'u32)

proc dropBits*(br: var BitReader; n: int) {.gcsafe.} =
  if n == 0: return
  # ensureBits may not have been called for n==0, but caller usually peeked
  if br.bitCount < n:
    br.ensureBits(n)
  br.bitBuf = br.bitBuf shr n
  br.bitCount -= n

proc readBits*(br: var BitReader; n: int): uint32 {.gcsafe.} =
  result = br.peekBits(n)
  br.dropBits(n)

proc alignToByte*(br: var BitReader) {.gcsafe.} =
  ## Discard remaining bits in current byte.
  let drop = br.bitCount mod 8
  if drop != 0:
    br.dropBits(drop)

# -----------------------------

# Huffman decoding
# -----------------------------

type
  HuffNode* = object
    sym*: int32        # symbol or -1
    left*: int32       # index or -1
    right*: int32      # index or -1

  HuffTree* = object
    nodes*: seq[HuffNode]
    root*: int32

proc newNode*(nodes: var seq[HuffNode]; sym: int32 = -1): int32 {.gcsafe.} =
  result = int32(nodes.len)
  nodes.add(HuffNode(sym: sym, left: -1, right: -1))

proc addCode*(tree: var HuffTree; code: uint32; bitLen: int; sym: int32) {.gcsafe.} =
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

proc buildTree*(codeLengths: openArray[int]; maxBits: int): HuffTree {.gcsafe.} =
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

proc decodeSymbol*(br: var BitReader; tree: HuffTree): int {.gcsafe.} =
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

proc buildFixedLitLenTree*(): HuffTree {.gcsafe.} =
  var lengths = newSeq[int](288)
  for i in 0 .. 143: lengths[i] = 8
  for i in 144 .. 255: lengths[i] = 9
  for i in 256 .. 279: lengths[i] = 7
  for i in 280 .. 287: lengths[i] = 8
  buildTree(lengths, 15)

proc buildFixedDistTree*(): HuffTree {.gcsafe.} =
  var lengths = newSeq[int](32)
  for i in 0 .. 31: lengths[i] = 5
  buildTree(lengths, 15)

const FixedLitLenTree* = buildFixedLitLenTree()
const FixedDistTree* = buildFixedDistTree()

# -----------------------------

# Length/Distance tables
# -----------------------------

type
  LenExtra* = object
    baseLen*: int
    extraBits*: int

  DistExtra* = object
    baseDist*: int
    extraBits*: int

proc makeLengthTable*(): array[29, LenExtra] {.gcsafe.} =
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

proc makeDistTable*(): array[30, DistExtra] {.gcsafe.} =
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
  LengthTable* = makeLengthTable()
  DistTable* = makeDistTable()

proc lengthFromCode*(br: var BitReader; code: int): int {.gcsafe.} =
  let idx = code - 257
  if idx < 0 or idx >= LengthTable.len:
    raise packitCodec("Invalid length code: " & $code)
  let e = LengthTable[idx]
  e.baseLen + int(readBits(br, e.extraBits))

proc distFromCode*(br: var BitReader; code: int): int {.gcsafe.} =
  if code < 0 or code >= DistTable.len:
    raise packitCodec("Invalid distance code: " & $code)
  let e = DistTable[code]
  e.baseDist + int(readBits(br, e.extraBits))

# -----------------------------
