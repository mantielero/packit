## Incremental DEFLATE decompression with a persistent bit cursor.
##
## `InflateStream` consumes compressed chunks as they arrive and emits
## decompressed output to a sink, without requiring the whole compressed
## stream or a known output size. Decoding is driven by the persistent
## `inflate_state` core (`InflateCore`): the bit-reader cursor
## (`pos`/`buf`/`cnt`), the current Huffman tables, the block phase and the
## 32 KiB history window all survive across calls. Unread bits stay buffered
## in the reader register; block positions are never rounded to a byte
## boundary, and a large block is never re-decoded when more input arrives
## (suspension/resume is at the last symbol boundary).
##
## Input chunks may be arbitrary (including one byte). Truncated input
## suspends the decoder (`write` returns, more data is fed, then `finish`);
## malformed input or an exceeded output limit raises a packit error.
##
## This complements `inflateToSink` (whole-buffer input, bounded output):
## use `InflateStream` when the *input* arrives incrementally (gzip/zlib from
## a `Stream`, network feeds). The reference decoder remains as oracle and
## big-endian fallback.

import std/streams
import ../errors
import ./codec_base
import ./inflate_state

type
  InflateStream* = object
    ## Stateful incremental inflate decoder. Keep in a `var`.
    core: InflateCore

proc initInflateStream*(sink: DataSink; maxOut: uint64 = 0'u64): InflateStream =
  ## Create a decoder emitting to `sink` with output limit `maxOut`.
  result.core = initCore(sink, maxOut)

proc totalOut*(s: InflateStream): uint64 =
  ## Total decompressed bytes emitted so far.
  s.core.total

proc consumedBytes*(s: InflateStream): int =
  ## Compressed bytes fully consumed (whole bytes before the bit cursor).
  ## Valid at block boundaries / when `isDone`; after the internal buffer is
  ## compacted this is relative to the remaining unconsumed tail.
  consumedWhole(s.core.br)

proc unconsumedTail*(s: InflateStream): seq[byte] =
  ## Bytes fed but not yet consumed (trailer / next member).
  s.core.unconsumedTail()

proc isDone*(s: InflateStream): bool =
  ## True once the final block has been fully decoded.
  s.core.done

proc write*(s: var InflateStream; chunk: openArray[byte]): uint64 =
  ## Feed one compressed chunk. Returns total bytes emitted so far.
  ## Raises on corrupt input or when `maxOut` is exceeded.
  if s.core.done:
    if chunk.len > 0:
      raise packitCodec("InflateStream already finished")
    return s.core.total
  if chunk.len > 0:
    s.core.appendInput(chunk)
  if not s.core.done:
    let r = s.core.decodeAvailable()
    if r == drNeedInput:
      # Suspended waiting for more input. Compact fully-consumed whole bytes
      # to bound the accumulated buffer; the reader register (unread bits)
      # and history window persist for resume. On drDone the input buffer is
      # left intact so unconsumedTail() can slice the trailer/next member.
      s.core.discardConsumedInput()
  s.core.total

proc finish*(s: var InflateStream): uint64 =
  ## Signal end of input. Raises if the stream is truncated.
  if not s.core.done:
    let r = s.core.decodeAvailable()
    if r != drDone or not s.core.done:
      raise packitCodec("Truncated deflate stream")
    s.core.done = true
  s.core.total

proc inflateStreamFrom*(input: Stream; sink: DataSink;
                        maxOut: uint64 = 0'u64): uint64 =
  ## Decompress all of `input` incrementally to `sink`.
  ## Reads bounded chunks; peak retained input is the unconsumed tail plus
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
