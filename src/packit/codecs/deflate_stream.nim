## Incremental DEFLATE decompression with a persistent bit cursor.
##
## `InflateStream` consumes compressed chunks as they arrive and
## emits decompressed output to a sink, without requiring the
## whole compressed stream in memory. Decoding is done one complete
## DEFLATE block at a time by the fast table core (`inflate_fast`),
## whose bit-reader state (`FastBlockState`) persists across blocks:
## unread bits stay buffered and the next block continues exactly
## where the previous one stopped (no byte rounding, no rebuild).
##
## Suspension is only allowed at complete block boundaries. A block
## attempt snapshots the cursor and the history length; on truncated
## input the snapshot is restored and the block is retried when more
## bytes arrive. A completed block appends its output to the 32 KiB
## history (used by the next block's back-references) and to the
## caller sink.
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
import ./inflate_fast

type
  InflateStream* = object
    ## Stateful incremental inflate decoder. Keep in a `var`.
    buf: seq[byte]         # unconsumed compressed bytes
    cursor: FastBlockState ## persistent bit-reader state over `buf`
    total: uint64          # total decompressed bytes emitted
    maxOut: uint64
    sink: DataSink
    done: bool             # final block finished

proc initInflateStream*(sink: DataSink; maxOut: uint64 = 0'u64): InflateStream =
  ## Create a decoder emitting to `sink` with output limit `maxOut`.
  result.sink = sink
  result.maxOut = maxOut
  result.buf = @[]
  result.cursor = initFastBlockState()
  result.total = 0'u64
  result.done = false

proc totalOut*(s: InflateStream): uint64 =
  ## Total decompressed bytes emitted so far.
  s.total

proc consumedBytes*(s: InflateStream): int =
  ## Compressed bytes fully consumed (whole bytes before the bit
  ## cursor). Valid at block boundaries / when `isDone`.
  s.cursor.pos - (s.cursor.cnt div 8)

proc unconsumedTail*(s: InflateStream): seq[byte] =
  ## Bytes fed but not yet consumed (trailer / next member).
  let start = s.cursor.pos - (s.cursor.cnt div 8)
  if start >= s.buf.len:
    @[]
  else:
    s.buf[start ..< s.buf.len]

proc isDone*(s: InflateStream): bool =
  ## True once the final block has been fully decoded.
  s.done

proc decodeOneBlock(s: var InflateStream): bool =
  ## Decode the next complete block if enough input is buffered.
  ##
  ## Snapshot/rollback contract: the decoder state (bit cursor +
  ## window) is saved before decoding. On truncated input it is
  ## restored and the block is retried once more data arrives; only
  ## a completed block emits to the sink.
  let saved = s.cursor
  let savedTotal = s.total
  let remaining = if s.maxOut > 0'u64: s.maxOut - min(s.total, s.maxOut) else: 0'u64
  try:
    let res = inflateFastBlock(s.buf, s.cursor, remaining)
    let producedLen = s.cursor.window.len - res.producedStart
    if producedLen > 0:
      s.sink(s.cursor.window.data.toOpenArray(res.producedStart,
                                             s.cursor.window.len - 1))
    s.total += uint64(producedLen)
    if res.isFinal:
      s.done = true
    # Keep match history amortized: compact only when the window grew to
    # several 32 KiB spans (moving 32 KiB per block measured slower).
    if s.cursor.window.len > 128 * 1024:
      s.cursor.compactWindow(32 * 1024)
    true
  except PackitCodecError as e:
    s.cursor = saved
    s.total = savedTotal
    if e.msg.contains("Unexpected end of deflate stream") or
       e.msg.contains("Truncated"):
      false
    else:
      raise

proc discardConsumed(s: var InflateStream) =
  ## Drop bytes before the bit cursor; unread bits stay in the cursor
  ## (only called at block boundaries).
  let consumedWhole = s.cursor.pos - (s.cursor.cnt div 8)
  if consumedWhole <= 0:
    return
  if consumedWhole >= s.buf.len:
    s.buf.setLen(0)
  else:
    s.buf = s.buf[consumedWhole ..< s.buf.len]
  s.cursor.pos -= consumedWhole

proc write*(s: var InflateStream; chunk: openArray[byte]): uint64 =
  ## Feed one compressed chunk. Returns total bytes emitted so far.
  ## Raises on corrupt input or when `maxOut` is exceeded.
  if s.done:
    if chunk.len > 0:
      raise packitCodec("InflateStream already finished")
    return s.total
  if chunk.len > 0:
    let oldLen = s.buf.len
    s.buf.setLen(oldLen + chunk.len)
    copyMem(addr s.buf[oldLen], unsafeAddr chunk[0], chunk.len)
  while not s.done:
    if not s.decodeOneBlock():
      break
    s.discardConsumed()
  s.total

proc finish*(s: var InflateStream): uint64 =
  ## Signal end of input. Raises if the stream is truncated.
  if not s.done:
    while not s.done:
      if not s.decodeOneBlock():
        raise packitCodec("Truncated deflate stream")
      s.discardConsumed()
  s.done = true
  s.total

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
