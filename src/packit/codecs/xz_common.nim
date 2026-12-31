## Shared XZ format types, filter IDs, check IDs and validation helpers.
##
## This module is deliberately free of container/codec orchestration so the
## XZ format layer and the LZMA2 codec can be tested independently.

import std/strutils
import ../errors
import ../io
import ./crc64
import ./sha256

type
  XzCheckId* = enum
    xcNone = 0
    xcCrc32 = 1
    xcCrc64 = 4
    xcSha256 = 10

  XzFilterId* = distinct uint64

  XzFilter* = object
    ## One filter in a Block Header filter chain.
    id*: XzFilterId
    properties*: seq[byte]

  XzStreamFlags* = object
    check*: XzCheckId

  XzBlockHeader* = object
    headerSize*: int
    hasCompressedSize*: bool
    compressedSize*: uint64
    hasUncompressedSize*: bool
    uncompressedSize*: uint64
    filters*: seq[XzFilter]

  XzIndexRecord* = object
    unpaddedSize*: uint64
    uncompressedSize*: uint64

  XzBlockInfo* = object
    ## Metadata for one XZ block derived from the stream index, block
    ## header and checks without decompressing the payload.
    offset*: uint64           ## Absolute byte offset of the block header.
    headerSize*: uint64
    compressedSize*: uint64   ## Compressed payload bytes only.
    unpaddedSize*: uint64     ## Header + payload + check (no block padding).
    paddedSize*: uint64       ## Header + payload + padding + check.
    uncompressedSize*: uint64
    check*: XzCheckId
    filters*: seq[XzFilter]

  XzStreamInfo* = object
    ## Parsed XZ metadata (stream headers, blocks, index and footer) without
    ## decoding payloads. For concatenated streams ``blocks`` and
    ## ``blockInfos`` contain all blocks in file order.
    blocks*: seq[XzIndexRecord]
    check*: XzCheckId          ## Check ID of the first stream.
    uncompressedSize*: uint64  ## Sum of all block uncompressed sizes.
    compressedSize*: uint64    ## Total stream bytes, excluding stream padding.
    blockInfos*: seq[XzBlockInfo]
    streamCount*: int
    streamChecks*: seq[XzCheckId]
    paddingSize*: uint64       ## Total 4-byte-group stream padding bytes.

  XzOptions* = object
    ## Options for XZ compression.
    level*: int
    check*: XzCheckId
    blockSize*: uint64
    dictionarySize*: uint32
    filters*: seq[XzFilter]
    maxMemoryUsage*: uint64
    ## Parallel block compression workers for ``xzCompress`` and
    ## ``xzCompressToStream``. 0/1 (default) = sequential. Values > 1
    ## require ``--threads:on`` and are clamped to the number of blocks
    ## and online CPUs; output bytes are identical to sequential encoding.
    workers*: int

  XzDecodeOptions* = object
    ## Options for XZ decompression.
    maxDecompressedSize*: uint64
    maxMemoryUsage*: uint64
    maxCompressionRatio*: float64
    allowConcatenatedStreams*: bool
    verifyChecks*: bool
    ## Parallel block decompression workers for memory-buffer decoding
    ## (``xzDecompress``, ``xzDecompressToSink`` with bytes). 0/1
    ## (default) = sequential. Values > 1 require ``--threads:on`` and
    ## are clamped to the number of blocks and online CPUs.
    workers*: int

const
  XzStreamMagicBytes*: array[6, byte] = [0xFD'u8, 0x37, 0x7A, 0x58, 0x5A, 0x00]
  XzFooterMagicBytes*: array[2, byte] = [0x59'u8, 0x5A]
  XzStreamHeaderSize* = 12
  XzStreamFooterSize* = 12
  XzMaxBlockHeaderSize* = 1024
  XzMaxIndexSize* = 16'u64 * 1024'u64 * 1024'u64 * 1024'u64
  XzMaxUncompressedChunk* = 2'u64 * 1024'u64 * 1024'u64
  XzDefaultMaxMemoryUsage* = 256'u64 * 1024'u64 * 1024'u64
  XzDefaultBlockSize* = 8'u64 * 1024'u64 * 1024'u64

  XzFilterDelta* = XzFilterId(0x03'u64)
  XzFilterX86* = XzFilterId(0x04'u64)
  XzFilterPowerPC* = XzFilterId(0x05'u64)
  XzFilterIA64* = XzFilterId(0x06'u64)
  XzFilterARM* = XzFilterId(0x07'u64)
  XzFilterARMThumb* = XzFilterId(0x08'u64)
  XzFilterSPARC* = XzFilterId(0x09'u64)
  XzFilterARM64* = XzFilterId(0x0A'u64)
  XzFilterRISCV* = XzFilterId(0x0B'u64)
  XzFilterLZMA2* = XzFilterId(0x21'u64)

  XzMaxFilters* = 4

proc defaultXzOptions*(): XzOptions =
  XzOptions(
    level: 6,
    check: xcCrc64,
    blockSize: XzDefaultBlockSize,
    dictionarySize: 0'u32, # 0 = derive from level
    filters: @[],
    maxMemoryUsage: XzDefaultMaxMemoryUsage,
    workers: 0)

proc defaultXzDecodeOptions*(): XzDecodeOptions =
  XzDecodeOptions(
    maxDecompressedSize: 0'u64,
    maxMemoryUsage: XzDefaultMaxMemoryUsage,
    maxCompressionRatio: 0.0,
    allowConcatenatedStreams: true,
    verifyChecks: true,
    workers: 0)

proc `==`*(a, b: XzFilterId): bool {.borrow.}

proc `$`*(id: XzFilterId): string =
  "0x" & toHex(uint64(id), 2)

proc xzCheckSize*(id: XzCheckId): int =
  case id
  of xcNone: 0
  of xcCrc32: 4
  of xcCrc64: 8
  of xcSha256: 32

proc xzCheckIdByte*(id: XzCheckId): byte =
  byte(ord(id))

proc parseXzCheckId*(raw: byte): XzCheckId =
  ## Map a low-nibble Check ID to a supported check.
  ## Unsupported/reserved IDs raise PackitUnsupportedError.
  case raw
  of 0'u8: xcNone
  of 1'u8: xcCrc32
  of 4'u8: xcCrc64
  of 10'u8: xcSha256
  else:
    raise packitUnsupported("Unsupported XZ check ID: " & $raw)

proc xzFilterIsBCJ*(id: XzFilterId): bool =
  uint64(id) >= 0x04'u64 and uint64(id) <= 0x0B'u64

proc xzFilterName*(id: XzFilterId): string =
  case uint64(id)
  of 0x03'u64: "delta"
  of 0x04'u64: "x86"
  of 0x05'u64: "powerpc"
  of 0x06'u64: "ia64"
  of 0x07'u64: "arm"
  of 0x08'u64: "armthumb"
  of 0x09'u64: "sparc"
  of 0x0A'u64: "arm64"
  of 0x0B'u64: "riscv"
  of 0x21'u64: "lzma2"
  else: "0x" & toHex(uint64(id), 2)

proc xzLzma2DictSize*(propByte: byte): uint32 =
  ## Decode the LZMA2 dictionary-size property byte (XZ filter 0x21).
  if (propByte and 0xC0'u8) != 0'u8:
    raise packitFormat("Reserved bits set in LZMA2 filter properties")
  let bits = int(propByte and 0x3F'u8)
  if bits > 40:
    raise packitFormat("Invalid LZMA2 dictionary size property")
  if bits == 40:
    return 0xFFFF_FFFF'u32
  let mantissa = uint64(2 or (bits and 1))
  let exponent = bits div 2 + 11
  let size = mantissa shl exponent
  if size > 0xFFFF_FFFF'u64:
    return 0xFFFF_FFFF'u32
  uint32(size)

proc xzLzma2PropForDict*(dictSize: uint32): byte =
  ## Choose the smallest standard LZMA2 dictionary-size property that can
  ## represent ``dictSize`` (rounded up to the next representable size).
  var target = uint64(max(dictSize, 4096'u32))
  if target >= 0xFFFF_FFFF'u64:
    return 40'u8
  for bits in 0 .. 40:
    let mantissa = uint64(2 or (bits and 1))
    let exponent = bits div 2 + 11
    let size =
      if bits == 40: 0xFFFF_FFFF'u64
      else: mantissa shl exponent
    if target <= size:
      return byte(bits)
  return 40'u8

proc xzBcjAlignment*(id: XzFilterId): int =
  case uint64(id)
  of 0x04'u64: 1   # x86
  of 0x05'u64: 4   # PowerPC
  of 0x06'u64: 16  # IA64
  of 0x07'u64: 4   # ARM
  of 0x08'u64: 2   # ARM Thumb
  of 0x09'u64: 4   # SPARC
  of 0x0A'u64: 4   # ARM64
  of 0x0B'u64: 2   # RISC-V
  else: 1

proc validateXzFilterProps*(f: XzFilter) =
  ## Validate one filter's properties and fail early for unsupported IDs.
  let id = uint64(f.id)
  if id == uint64(XzFilterLZMA2):
    if f.properties.len != 1:
      raise packitFormat("LZMA2 filter must have exactly one property byte")
    discard xzLzma2DictSize(f.properties[0])
  elif id == uint64(XzFilterDelta):
    if f.properties.len != 1:
      raise packitFormat("Delta filter must have exactly one property byte")
  elif xzFilterIsBCJ(f.id):
    if f.properties.len != 0 and f.properties.len != 4:
      raise packitFormat("BCJ filter properties must be 0 or 4 bytes")
    if f.properties.len == 4:
      let start = uint32(f.properties[0]) or (uint32(f.properties[1]) shl 8) or
                  (uint32(f.properties[2]) shl 16) or (uint32(f.properties[3]) shl 24)
      let align = uint32(xzBcjAlignment(f.id))
      if start mod align != 0'u32:
        raise packitFormat("BCJ start offset is not aligned to the filter alignment")
  else:
    raise packitUnsupported("Unsupported XZ filter: " & xzFilterName(f.id))

proc validateXzFilterChain*(filters: openArray[XzFilter]) =
  ## Validate an XZ filter chain (encoder order: filters[0] -> ... -> last).
  if filters.len == 0:
    raise packitFormat("XZ block has no filters")
  if filters.len > XzMaxFilters:
    raise packitFormat("XZ block has too many filters (max 4)")
  for f in filters:
    validateXzFilterProps(f)
  let lastId = uint64(filters[^1].id)
  if lastId != uint64(XzFilterLZMA2):
    raise packitFormat("The last filter in an XZ block must be LZMA2")
  for i in 0 ..< filters.len - 1:
    let id = uint64(filters[i].id)
    if id == uint64(XzFilterLZMA2):
      raise packitFormat("LZMA2 is only allowed as the last filter")
    if id != uint64(XzFilterDelta) and not xzFilterIsBCJ(filters[i].id):
      raise packitUnsupported("Unsupported XZ filter: " & xzFilterName(filters[i].id))

proc xzBcjStartOffset*(f: XzFilter): uint32 =
  ## Read a BCJ filter's start offset (0 when properties are empty).
  if f.properties.len == 0:
    return 0'u32
  uint32(f.properties[0]) or (uint32(f.properties[1]) shl 8) or
    (uint32(f.properties[2]) shl 16) or (uint32(f.properties[3]) shl 24)

proc xzDeltaDistance*(f: XzFilter): int =
  ## Delta distance is 1..256 (stored property + 1).
  if f.properties.len != 1:
    raise packitFormat("Delta filter must have exactly one property byte")
  int(f.properties[0]) + 1

# --- Incremental check computation -----------------------------------------

type
  XzCheckState* = object
    id*: XzCheckId
    crc32*: uint32
    crc64*: uint64
    sha*: Sha256
    size*: uint64

  XzCheckValue* = array[32, byte]

proc initXzCheck*(id: XzCheckId): XzCheckState =
  result.id = id
  result.size = 0'u64
  case id
  of xcCrc32: result.crc32 = crc32Init()
  of xcCrc64: result.crc64 = crc64Init()
  of xcSha256: result.sha = sha256Init()
  of xcNone: discard

proc updateXzCheck*(s: var XzCheckState; data: openArray[byte]) =
  if data.len == 0:
    return
  s.size += uint64(data.len)
  case s.id
  of xcNone: discard
  of xcCrc32: s.crc32 = crc32Feed(s.crc32, data)
  of xcCrc64: s.crc64 = crc64Feed(s.crc64, data)
  of xcSha256: s.sha.sha256Update(data)

proc finishXzCheck*(s: var XzCheckState): XzCheckValue =
  case s.id
  of xcNone: discard
  of xcCrc32:
    let v = crc32Finish(s.crc32)
    result[0] = byte(v and 0xff'u32)
    result[1] = byte((v shr 8) and 0xff'u32)
    result[2] = byte((v shr 16) and 0xff'u32)
    result[3] = byte((v shr 24) and 0xff'u32)
  of xcCrc64:
    let v = crc64Finish(s.crc64)
    for i in 0 .. 7:
      result[i] = byte((v shr (8 * i)) and 0xff'u64)
  of xcSha256:
    let d = s.sha.sha256Finish()
    for i in 0 .. 31:
      result[i] = d[i]

proc xzCheckValue*(data: openArray[byte]; id: XzCheckId): XzCheckValue =
  var s = initXzCheck(id)
  s.updateXzCheck(data)
  s.finishXzCheck()
