## Incremental DEFLATE decompression with a persistent cursor.
##
## `InflateStream` consumes compressed chunks as they arrive and
## emits decompressed output to a sink, without requiring the
## whole compressed stream in memory. Suspension happens only at
## complete DEFLATE block boundaries: the bit reader, Huffman
## trees and window state are rebuilt/resumed there, so the
## retained input is bounded by (current block + one read chunk)
## plus the 32 KiB history window — not by the total stream size.
##
## This complements `inflateToSink` (whole-buffer input, bounded
## output): use `InflateStream` when the *input* arrives
## incrementally (gzip/zlib from a `Stream`, network feeds).

import std/streams
import std/strutils
import ../errors
import ../types
import ../io
import ./codec_base
import ./deflate_common
import ./deflate_inflate

type
  InflateStream* = object
    ## Stateful incremental inflate decoder. Keep in a `var`.
    buf: seq[byte]        # unconsumed compressed bytes
    br: BitReader         # cursor over `buf` (rebuilt on discard)
    st: InflateState      # output window/sink state
    finalBlock: bool      # BFINAL of the block being decoded
    inBlock: bool         # currently inside a block
    blockType: int        # 0 stored, 1 fixed, 2 dynamic
    litTree: HuffTree
    distTree: HuffTree
    done: bool            # final block finished
    started: bool

proc initInflateStream*(sink: DataSink; maxOut: uint64 = 0'u64): InflateStream =
  ## Create a decoder emitting to `sink` with output limit `maxOut`.
  result.st = InflateState(sink: sink, maxOut: maxOut)
  result.buf = @[]
  result.br = initBitReader(result.buf)

proc totalOut*(s: InflateStream): uint64 =
  ## Total decompressed bytes emitted so far.
  s.st.total

proc consumedBytes*(s: InflateStream): int =
  ## Compressed bytes fully consumed (whole bytes before the bit
  ## cursor). Valid at block boundaries / when `isDone`; bytes in
  ## `bitBuf` below one full byte are not counted. Relative to the
  ## cursor's *current* buffer (after internal discards).
  s.br.pos - (s.br.bitCount div 8)

proc unconsumedTail*(s: InflateStream): seq[byte] =
  ## Bytes fed but not yet consumed (trailer / next member).
  ## Copy of the remaining buffer from the cursor position.
  let start = s.br.pos - (s.br.bitCount div 8)
  if start >= s.buf.len:
    @[]
  else:
    s.buf[start ..< s.buf.len]

proc isDone*(s: InflateStream): bool =
  ## True once the final block has been fully decoded.
  s.done

proc discardConsumed(s: var InflateStream) =
  ## Drop bytes before the bit cursor (only called at block
  ## boundaries, where bitBuf holds < 8 bits of the next byte).
  let consumedWhole = s.br.pos - (s.br.bitCount div 8)
  if consumedWhole <= 0:
    return
  if consumedWhole >= s.buf.len:
    s.buf.setLen(0)
    s.br.data = s.buf
    s.br.pos = 0
  else:
    s.buf = s.buf[consumedWhole ..< s.buf.len]
    s.br.data = s.buf
    s.br.pos = s.br.bitCount div 8

proc decodeOneBlock(s: var InflateStream): bool =
  ## Decode the next complete block if enough input is buffered.
  ##
  ## Snapshot/rollback contract: the full bit cursor (pos, bitBuf,
  ## bitCount) plus output lengths are saved before decoding. On a
  ## truncated-input error the cursor and `InflateState` lengths
  ## are rewound and the block is retried once more input arrives.
  ## Output produced inside the block stays in `st.pending` and is
  ## flushed to the external sink only when the block completes,
  ## so rollback never has to retract bytes already delivered.
  let savePos = s.br.pos
  let saveBuf = s.br.bitBuf
  let saveBits = s.br.bitCount
  let savedTotal = s.st.total
  let savedWindowLen = s.st.window.len
  let savedPendingLen = s.st.pending.len
  let wasInBlock = s.inBlock
  var blockCompleted = false
  try:
    if not s.inBlock:
      # Need at least the 3 block-header bits available.
      if s.br.bitCount < 3:
        if s.br.pos >= s.buf.len:
          return false
      let bfinal = readBits(s.br, 1)
      let btype = readBits(s.br, 2)
      s.finalBlock = (bfinal == 1'u32)
      s.blockType = int(btype)
      s.inBlock = true
      if s.blockType == 1:
        s.litTree = FixedLitLenTree
        s.distTree = FixedDistTree
      elif s.blockType == 2:
        let hlit = int(readBits(s.br, 5)) + 257
        let hdist = int(readBits(s.br, 5)) + 1
        let hclen = int(readBits(s.br, 4)) + 4
        let (lt, dt) = decodeCodeLengths(s.br, hlit, hdist, hclen)
        s.litTree = lt
        s.distTree = dt
      elif s.blockType != 0:
        raise packitCodec("Invalid deflate block type")
    case s.blockType
    of 0:
      var probe = s.br
      probe.alignToByte()
      if probe.bitCount != 0:
        probe.bitBuf = 0
        probe.bitCount = 0
      if probe.pos + 4 > probe.data.len:
        return false
      let blen = int(probe.data[probe.pos]) or (int(probe.data[probe.pos + 1]) shl 8)
      if probe.pos + 4 + blen > probe.data.len:
        return false
      inflateStoredToSink(s.br, s.st)
    of 1, 2:
      inflateBlockToSink(s.br, s.st, s.litTree, s.distTree)
    else:
      raise packitCodec("Invalid deflate block type")
    blockCompleted = true
  except PackitCodecError as e:
    if e.msg.contains("Unexpected end of deflate stream") or
       e.msg.contains("Truncated"):
      s.br.pos = savePos
      s.br.bitBuf = saveBuf
      s.br.bitCount = saveBits
      s.st.total = savedTotal
      s.st.window.setLen(savedWindowLen)
      s.st.pending.setLen(savedPendingLen)
      s.inBlock = wasInBlock
      return false
    raise
  if blockCompleted:
    s.inBlock = false
    # Block is complete: now it is safe to deliver pending output.
    s.st.flushPending()
    if s.finalBlock:
      s.done = true
    return true
  false

proc write*(s: var InflateStream; chunk: openArray[byte]): uint64 =
  ## Feed one compressed chunk. Returns total bytes emitted so far.
  ## Raises on corrupt input or when `maxOut` is exceeded.
  if s.done:
    if chunk.len > 0:
      raise packitCodec("InflateStream already finished")
    return s.st.total
  if chunk.len > 0:
    let oldLen = s.buf.len
    s.buf.setLen(oldLen + chunk.len)
    copyMem(addr s.buf[oldLen], unsafeAddr chunk[0], chunk.len)
    s.br.data = s.buf
  while not s.done:
    if not s.decodeOneBlock():
      break
    s.discardConsumed()
  s.st.total

proc finish*(s: var InflateStream): uint64 =
  ## Signal end of input. Raises if the stream is truncated.
  if not s.done:
    # One last attempt with whatever remains buffered.
    while not s.done:
      if not s.decodeOneBlock():
        raise packitCodec("Truncated deflate stream")
      s.discardConsumed()
  s.st.flushPending()
  s.done = true
  s.st.total

proc inflateStreamFrom*(input: Stream; sink: DataSink;
                        maxOut: uint64 = 0'u64): uint64 =
  ## Decompress all of `input` incrementally to `sink`.
  ## Reads bounded chunks; peak retained input is one block plus
  ## one read chunk (plus the 32 KiB history window).
  if input.isNil:
    raise packitIO("Input stream is nil")
  var dec = initInflateStream(sink, maxOut)
  var buf {.noinit.}: array[64 * 1024, byte]
  while true:
    let n = input.readData(addr buf[0], buf.len)
    if n <= 0:
      break
    discard dec.write(buf.toOpenArray(0, n - 1))
    if dec.isDone:
      break
  dec.finish()
