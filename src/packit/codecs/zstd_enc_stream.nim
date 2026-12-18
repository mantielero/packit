## Streaming Zstandard encoder with bounded memory.
##
## Input is pushed in arbitrary pieces with `write`; compressed bytes are
## handed to a sink block by block. One buffer of about twice the window
## (plus a few blocks) holds the history the match finders need; when it is
## full the history is slid down and the match tables are rebased, so memory
## does not grow with the stream length. The frame carries no content size.
##
## Output depends only on the data and the level, not on how the input was
## split into `write` calls. It is not byte-identical to `zstdCompress`
## (different frame header and window parameters).

import ../errors
import ./zstd_common
import ./zstd_mf
import ./zstd_enc

type
  ZstdEncoder* = object
    es: EncState
    wlog: int
    wsize: int          ## window size in bytes
    cap: int            ## most bytes `buf` ever holds
    buf: seq[byte]
    filled: int         ## valid bytes in `buf`
    done: int           ## bytes of `buf` already compressed
    ob: seq[byte]       ## output block scratch
    checksum: bool
    started: bool
    finished: bool
    xx: Xxh64

const
  InitialBuf = 256 * 1024
  Slack = 64

proc initZstdEncoder*(level: int = 3; checksum: bool = true): ZstdEncoder =
  ## Window and table sizes follow libzstd's parameters for large inputs.
  let p = getParams(level, 1 shl 30)
  result.wlog = p.wlog
  result.wsize = 1 shl p.wlog
  result.cap = result.wsize + max(result.wsize, 4 * BlockMax) + BlockMax
  initEncState(result.es, p, BlockMax)
  result.buf = newSeq[byte](min(InitialBuf, result.cap) + Slack)
  result.ob = newSeq[byte](BlockMax + 256)
  result.checksum = checksum
  result.xx = initXxh64()

proc ensureBuf(e: var ZstdEncoder; need: int) =
  ## Make room for `need` bytes in `buf` (never beyond `cap`).
  if e.buf.len >= need + Slack:
    return
  let nl = min(max(need, e.buf.len * 2), e.cap) + Slack
  var nb = newSeq[byte](nl)
  if e.filled > 0:
    copyMem(addr nb[0], addr e.buf[0], e.filled)
  e.buf = move nb

proc slide(e: var ZstdEncoder) =
  ## Drop history older than one window. Called with all full blocks already
  ## compressed, so `done` is far beyond `wsize`.
  let delta = e.done - min(e.wsize, e.done)
  if delta <= 0:
    return
  moveMem(addr e.buf[0], addr e.buf[delta], e.filled - delta)
  e.filled -= delta
  e.done -= delta
  rebaseHistory(e.es, delta)

proc emitBlock(e: var ZstdEncoder; blen: int; last: bool; sink: ZstdSink) =
  let o = cast[ptr UncheckedArray[byte]](addr e.ob[0])
  var op = 0
  if not e.started:
    writeStreamHeader(o, op, e.wlog, e.checksum)
    e.started = true
  let src = cast[ptr UncheckedArray[byte]](addr e.buf[0])
  if blen > 0 and e.checksum:
    update(e.xx, cast[ptr UncheckedArray[byte]](addr e.buf[e.done]), blen)
  encodeBlock(e.es, src, e.done, e.done + blen, e.filled, last, o, op)
  e.done += blen
  if last and e.checksum:
    putLe(o, op, digest(e.xx) and 0xFFFFFFFF'u64, 4)
  sink(e.ob.toOpenArray(0, op - 1))

proc write*(e: var ZstdEncoder; data: openArray[byte]; sink: ZstdSink) =
  ## Compress `data`; output produced so far goes to `sink`.
  if e.finished:
    raise packitCodec("zstd: write after finish")
  var pos = 0
  while pos < data.len:
    let room = e.cap - e.filled
    if room == 0:
      slide(e)
      continue
    let n = min(room, data.len - pos)
    ensureBuf(e, e.filled + n)
    copyMem(addr e.buf[e.filled], unsafeAddr data[pos], n)
    e.filled += n
    pos += n
    while e.filled - e.done >= BlockMax:
      emitBlock(e, BlockMax, false, sink)

proc finish*(e: var ZstdEncoder; sink: ZstdSink) =
  ## Flush the remaining input and write the last block and the checksum.
  if e.finished:
    return
  emitBlock(e, e.filled - e.done, true, sink)
  e.finished = true
