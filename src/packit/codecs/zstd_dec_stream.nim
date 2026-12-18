## Streaming Zstandard decoder with bounded memory.
##
## Compressed bytes are pushed in arbitrary pieces with `feed`; decoded bytes
## go to a sink after every block. Pending input never exceeds about one
## block, and the output buffer holds the match history (one window) plus a
## few blocks, so memory follows the frame's window size and not the stream
## length. The buffer grows lazily with the decoded data, so a forged window
## size alone does not allocate it. Same limits and errors as the buffer API
## in `zstd_dec`.

import ./zstd_common
import ./zstd_block
import ./zstd_dec

type
  DState = enum
    dsMagic, dsSkipSize, dsSkip, dsFrameHdr, dsBlockHdr, dsBlock, dsChecksum,
    dsFailed

  ZstdDecoder* = object
    ctx: ZstdBlockCtx
    lim: ZstdLimits
    state: DState
    failed: ZErr
    inb: seq[byte]      ## pending input
    ip, inLen: int
    totalIn: uint64
    win: seq[byte]      ## output window
    op: int             ## decoded bytes in `win` (all already flushed)
    capMax: int         ## largest useful `win.len`
    h: FrameHdr
    wsize: int
    bLast: bool
    bTyp, bSize: int
    frameOut, totalOut: uint64
    skipLeft: uint64
    xx: Xxh64
    sawFrame: bool

const
  FeedChunk = 256 * 1024
  InitialWin = 256 * 1024
  InSlack = 16

proc initZstdDecoder*(limits: ZstdLimits = defaultZstdLimits()): ZstdDecoder =
  result.lim = limits
  result.state = dsMagic
  result.inb = newSeq[byte](FeedChunk + InSlack)
  result.win = newSeq[byte](InitialWin + Slack)

proc ensureRoom(d: var ZstdDecoder) =
  ## Make `win` hold at least one more block past `op`, sliding the history
  ## down or growing the buffer.
  let need = d.op + BlockMax + Slack
  if need <= d.win.len:
    return
  while d.op + BlockMax + Slack > d.win.len:
    let keep = min(d.wsize, d.op)
    let delta = d.op - keep
    if d.win.len >= d.capMax or delta >= d.win.len div 2:
      if delta > 0:
        moveMem(addr d.win[0], addr d.win[delta], keep)
        d.op = keep
      if d.op + BlockMax + Slack > d.win.len:
        # Cannot happen with `capMax` as computed; grow rather than fail.
        var nb = newSeqUninit[byte](d.op + BlockMax + Slack)
        copyMem(addr nb[0], addr d.win[0], d.op)
        d.win = move nb
    else:
      let nl = min(max(d.win.len * 2, d.op + BlockMax + Slack), d.capMax)
      var nb = newSeqUninit[byte](nl)
      if d.op > 0:
        copyMem(addr nb[0], addr d.win[0], d.op)
      d.win = move nb

proc maxAbsOut(d: ZstdDecoder): uint64 =
  if d.lim.maxOutput == 0'u64: uint64(high(int) - 4096)
  else: min(d.lim.maxOutput, uint64(high(int) - 4096))

proc startFrame(d: var ZstdDecoder): ZErr =
  let maxWin = if d.lim.maxWindow == 0'u64: DefaultMaxWindow else: d.lim.maxWindow
  if d.h.windowSize > maxWin:
    return zeLimit
  let room = d.maxAbsOut - d.totalOut
  if d.h.known and d.h.contentSize > room:
    return zeLimit
  d.wsize = int(d.h.windowSize)
  let cm = uint64(d.wsize) + max(uint64(d.wsize), 4'u64 * uint64(BlockMax)) +
           uint64(BlockMax) + uint64(Slack)
  if cm > uint64(high(int) div 4):
    return zeLimit
  d.capMax = int(cm)
  d.op = 0
  d.frameOut = 0
  d.xx = initXxh64()
  resetFrame(d.ctx)
  zeOk

proc decodeBody(d: var ZstdDecoder; body: ptr UncheckedArray[byte];
                sink: ZstdSink): ZErr =
  ensureRoom(d)
  let bmax = int(min(d.h.windowSize, uint64(BlockMax)))
  let startOp = d.op
  let room = d.win.len - Slack - d.op
  var lim = uint64(room)
  var capErr = zeLimit
  let limRemain = d.maxAbsOut - d.totalOut
  if limRemain < lim:
    lim = limRemain
  if d.h.known:
    let rem = d.h.contentSize - d.frameOut
    if rem <= lim:
      lim = rem
      capErr = zeCorrupt
  let cap = d.op + int(lim)
  var w = OutWin(data: cast[ptr UncheckedArray[byte]](addr d.win[0]), op: d.op,
                 cap: cap, frameStart: 0, windowSize: d.h.windowSize,
                 capErr: capErr)
  case d.bTyp
  of 0:
    if w.op + d.bSize > cap:
      return capErr
    if d.bSize > 0:
      copyMem(addr w.data[w.op], body, d.bSize)
    w.op += d.bSize
  of 1:
    if w.op + d.bSize > cap:
      return capErr
    let v = body[0]
    for i in 0 ..< d.bSize:
      w.data[w.op + i] = v
    w.op += d.bSize
  else:
    let err = decodeBlock(d.ctx, w, body, d.bSize, bmax)
    if err != zeOk:
      return err
  let produced = w.op - startOp
  d.op = w.op
  d.frameOut += uint64(produced)
  d.totalOut += uint64(produced)
  if produced > 0:
    if d.h.checksum:
      update(d.xx, cast[ptr UncheckedArray[byte]](addr d.win[startOp]), produced)
    sink(d.win.toOpenArray(startOp, d.op - 1))
  zeOk

proc endFrame(d: var ZstdDecoder): ZErr =
  if d.h.known and d.frameOut != d.h.contentSize:
    return zeCorrupt
  d.state = dsMagic
  zeOk

proc run(d: var ZstdDecoder; sink: ZstdSink): ZErr =
  ## Consume as much pending input as possible.
  let base = cast[ptr UncheckedArray[byte]](addr d.inb[0])
  while true:
    let avail = d.inLen - d.ip
    case d.state
    of dsMagic:
      if avail < 4:
        return zeOk
      let magic = load32(base, d.ip)
      if (magic and ZstdSkipMagicMask) == ZstdSkipMagicLo:
        d.state = dsSkipSize
      elif magic == ZstdMagic:
        d.state = dsFrameHdr
      else:
        return zeCorrupt
      d.sawFrame = true
      d.ip += 4
    of dsSkipSize:
      if avail < 4:
        return zeOk
      d.skipLeft = uint64(load32(base, d.ip))
      d.ip += 4
      d.state = dsSkip
    of dsSkip:
      let n = int(min(uint64(avail), d.skipLeft))
      d.ip += n
      d.skipLeft -= uint64(n)
      if d.skipLeft == 0'u64:
        d.state = dsMagic
      else:
        return zeOk
    of dsFrameHdr:
      if avail < 1:
        return zeOk
      var err = parseFrameHeader(cast[ptr UncheckedArray[byte]](addr base[d.ip]),
                                 avail, d.h)
      if err == zeTruncated:
        return zeOk
      if err != zeOk:
        return err
      d.ip += d.h.hdrLen
      err = startFrame(d)
      if err != zeOk:
        return err
      d.state = dsBlockHdr
    of dsBlockHdr:
      if avail < 3:
        return zeOk
      let bh = int(load16(base, d.ip)) or (int(base[d.ip + 2]) shl 16)
      d.ip += 3
      d.bLast = (bh and 1) != 0
      d.bTyp = (bh shr 1) and 3
      d.bSize = bh shr 3
      let bmax = int(min(d.h.windowSize, uint64(BlockMax)))
      if d.bTyp == 3 or d.bSize > bmax or (d.bTyp == 2 and d.bSize == 0):
        return zeCorrupt
      d.state = dsBlock
    of dsBlock:
      let need = if d.bTyp == 1: 1 else: d.bSize
      if avail < need:
        return zeOk
      let err = decodeBody(d, cast[ptr UncheckedArray[byte]](addr base[d.ip]), sink)
      if err != zeOk:
        return err
      d.ip += need
      if not d.bLast:
        d.state = dsBlockHdr
      else:
        if d.h.known and d.frameOut != d.h.contentSize:
          return zeCorrupt
        if d.h.checksum:
          d.state = dsChecksum
        else:
          d.state = dsMagic
    of dsChecksum:
      if avail < 4:
        return zeOk
      if uint32(digest(d.xx) and 0xFFFFFFFF'u64) != load32(base, d.ip):
        return zeChecksum
      d.ip += 4
      d.state = dsMagic
    of dsFailed:
      return d.failed

proc fail(d: var ZstdDecoder; e: ZErr) {.noinline.} =
  d.state = dsFailed
  d.failed = e
  raiseZstd(e)

proc feed*(d: var ZstdDecoder; data: openArray[byte]; sink: ZstdSink) =
  ## Decode `data`; output produced so far goes to `sink`. Raises the same
  ## errors as `zstdDecompress`, except that truncation is only detected by
  ## `finish`.
  if d.state == dsFailed:
    raiseZstd(d.failed)
  var pos = 0
  while pos < data.len:
    let n = min(data.len - pos, FeedChunk)
    if d.ip > 0:
      let left = d.inLen - d.ip
      if left > 0:
        moveMem(addr d.inb[0], addr d.inb[d.ip], left)
      d.inLen = left
      d.ip = 0
    if d.inb.len < d.inLen + n + InSlack:
      var nb = newSeq[byte](d.inLen + n + InSlack)
      if d.inLen > 0:
        copyMem(addr nb[0], addr d.inb[0], d.inLen)
      d.inb = move nb
    copyMem(addr d.inb[d.inLen], unsafeAddr data[pos], n)
    d.inLen += n
    d.totalIn += uint64(n)
    pos += n
    let err = run(d, sink)
    if err != zeOk:
      fail(d, err)

proc finish*(d: var ZstdDecoder) =
  ## Check that the input ended on a frame boundary.
  if d.state == dsFailed:
    raiseZstd(d.failed)
  if not d.sawFrame or d.state != dsMagic or d.inLen - d.ip != 0:
    fail(d, zeTruncated)
