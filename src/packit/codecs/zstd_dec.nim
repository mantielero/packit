## Own pure-Nim Zstandard decoder (RFC 8878), buffer API.
##
## Handles single and concatenated frames, skippable frames, content-size
## hardening, window and output limits, and the XXH64 content checksum.
## Dictionaries are rejected with `PackitUnsupportedError`.

import ../errors
import ./zstd_common
import ./zstd_block

type
  ZstdLimits* = object
    maxOutput*: uint64  ## total decoded bytes across frames; 0 = unlimited
    maxWindow*: uint64  ## largest accepted window; 0 = default (128 MiB)

  FrameHdr* = object
    windowSize*: uint64
    contentSize*: uint64
    known*: bool
    checksum*: bool
    hdrLen*: int        ## bytes after the magic number

const
  DefaultMaxWindow* = 128'u64 * 1024 * 1024
  Slack* = 64

proc defaultZstdLimits*(): ZstdLimits =
  ZstdLimits(maxOutput: 0'u64, maxWindow: DefaultMaxWindow)

proc raiseZstd*(e: ZErr) {.noinline, noreturn.} =
  case e
  of zeLimit: raise packitLimit(errMessage(e))
  of zeUnsupported: raise packitUnsupported(errMessage(e))
  of zeChecksum: raise packitChecksum(errMessage(e))
  of zeOk: raise packitCodec("internal error")
  else: raise packitCodec(errMessage(e))

proc parseFrameHeader*(src: ptr UncheckedArray[byte]; n: int;
                      h: var FrameHdr): ZErr =
  ## `src` points just after the magic number.
  if n < 1:
    return zeTruncated
  let fhd = int(src[0])
  if (fhd and 0x08) != 0:
    return zeCorrupt
  let fcsFlag = fhd shr 6
  let single = (fhd and 0x20) != 0
  h.checksum = (fhd and 0x04) != 0
  let dictFlag = fhd and 3
  let dictLen = [0, 1, 2, 4][dictFlag]
  let fcsLen =
    case fcsFlag
    of 0: (if single: 1 else: 0)
    of 1: 2
    of 2: 4
    else: 8
  let winLen = if single: 0 else: 1
  h.hdrLen = 1 + winLen + dictLen + fcsLen
  if h.hdrLen > n:
    return zeTruncated
  var p = 1
  var windowSize = 0'u64
  if not single:
    let wd = int(src[p])
    inc p
    let base = 1'u64 shl (10 + (wd shr 3))
    windowSize = base + (base shr 3) * uint64(wd and 7)
  var dictId = 0'u32
  for i in 0 ..< dictLen:
    dictId = dictId or (uint32(src[p + i]) shl (8 * i))
  p += dictLen
  if dictId != 0'u32:
    return zeUnsupported
  h.known = fcsLen > 0
  var cs = 0'u64
  for i in 0 ..< fcsLen:
    cs = cs or (uint64(src[p + i]) shl (8 * i))
  if fcsFlag == 1:
    cs += 256'u64
  h.contentSize = cs
  if single:
    windowSize = cs
  h.windowSize = windowSize
  zeOk

proc ensureCap(buf: var seq[byte]; used, needed: int) =
  ## Make `buf.len >= needed`, preserving the first `used` bytes.
  if buf.len >= needed:
    return
  var nl = max(needed, min(buf.len * 2, high(int) div 2))
  if nl < needed:
    nl = needed
  var nb = newSeqUninit[byte](nl)
  if used > 0:
    copyMem(addr nb[0], addr buf[0], used)
  buf = move nb

proc decodeFrame(ctx: var ZstdBlockCtx; src: ptr UncheckedArray[byte]; n: int;
                 ip: var int; buf: var seq[byte]; op: var int;
                 lim: ZstdLimits; totalIn: int): ZErr =
  var h: FrameHdr
  var err = parseFrameHeader(cast[ptr UncheckedArray[byte]](addr src[ip + 4]),
                             n - ip - 4, h)
  if err != zeOk:
    return err
  let maxWin = if lim.maxWindow == 0'u64: DefaultMaxWindow else: lim.maxWindow
  if h.windowSize > maxWin:
    return zeLimit
  let maxAbs = if lim.maxOutput == 0'u64: uint64(high(int) - 4096)
               else: min(lim.maxOutput, uint64(high(int) - 4096))
  let frameStart = op
  var cap: int
  var capErr = zeLimit
  if h.known:
    if h.contentSize > maxAbs - uint64(op):
      return zeLimit
    if h.contentSize > uint64(totalIn) * MaxExpansion + ExpansionSlack:
      return zeCorrupt
    cap = op + int(h.contentSize)
    capErr = zeCorrupt
    ensureCap(buf, op, cap + Slack)
  ip += 4 + h.hdrLen
  resetFrame(ctx)
  let bmax = int(min(h.windowSize, uint64(BlockMax)))
  var w = OutWin(op: op, frameStart: frameStart, windowSize: h.windowSize,
                 capErr: capErr)
  while true:
    if ip + 3 > n:
      return zeTruncated
    let bh = int(load16(src, ip)) or (int(src[ip + 2]) shl 16)
    ip += 3
    let last = (bh and 1) != 0
    let typ = (bh shr 1) and 3
    let size = bh shr 3
    if typ == 3:
      return zeCorrupt
    if not h.known:
      # Room for one more block; `cap` never passes the output limit.
      let target = min(uint64(w.op) + uint64(BlockMax), maxAbs)
      ensureCap(buf, w.op, int(target) + Slack)
      cap = int(min(maxAbs, uint64(buf.len - Slack)))
    w.data = if buf.len > 0: cast[ptr UncheckedArray[byte]](addr buf[0]) else: nil
    w.cap = cap
    case typ
    of 0:
      if size > bmax:
        return zeCorrupt
      if ip + size > n:
        return zeTruncated
      if w.op + size > cap:
        return capErr
      if size > 0:
        copyMem(addr w.data[w.op], addr src[ip], size)
      w.op += size
      ip += size
    of 1:
      if size > bmax:
        return zeCorrupt
      if ip + 1 > n:
        return zeTruncated
      if w.op + size > cap:
        return capErr
      let v = src[ip]
      for i in 0 ..< size:
        w.data[w.op + i] = v
      w.op += size
      inc ip
    else:
      if size > bmax or size == 0:
        return zeCorrupt
      if ip + size > n:
        return zeTruncated
      err = decodeBlock(ctx, w, cast[ptr UncheckedArray[byte]](addr src[ip]), size, bmax)
      if err != zeOk:
        return err
      ip += size
    if last:
      break
  op = w.op
  if h.known and uint64(op - frameStart) != h.contentSize:
    return zeCorrupt
  if h.checksum:
    if ip + 4 > n:
      return zeTruncated
    var x = initXxh64()
    if op > frameStart:
      update(x, cast[ptr UncheckedArray[byte]](addr buf[frameStart]), op - frameStart)
    if uint32(digest(x) and 0xFFFFFFFF'u64) != load32(src, ip):
      return zeChecksum
    ip += 4
  zeOk

proc zstdDecompressImpl(input: openArray[byte]; lim: ZstdLimits;
                        buf: var seq[byte]; outLen: var int): ZErr =
  let n = input.len
  if n == 0:
    return zeTruncated
  let src = cast[ptr UncheckedArray[byte]](unsafeAddr input[0])
  var ctx: ZstdBlockCtx
  var ip = 0
  var op = 0
  while ip < n:
    if n - ip < 4:
      return zeTruncated
    let magic = load32(src, ip)
    if (magic and ZstdSkipMagicMask) == ZstdSkipMagicLo:
      if n - ip < 8:
        return zeTruncated
      let sz = uint64(load32(src, ip + 4))
      if uint64(ip) + 8'u64 + sz > uint64(n):
        return zeTruncated
      ip += 8 + int(sz)
    elif magic == ZstdMagic:
      let err = decodeFrame(ctx, src, n, ip, buf, op, lim, n)
      if err != zeOk:
        return err
    else:
      return zeCorrupt
  outLen = op
  zeOk

proc zstdDecompressInto*(input: openArray[byte]; dst: var seq[byte];
                         limits: ZstdLimits = defaultZstdLimits()): int =
  ## Decode into `dst`, reusing its allocation. For a frame with a known
  ## content size `dst.len` should be at least that size + 64 to avoid a
  ## reallocation; `dst` may be larger and is never shrunk. Returns the
  ## number of decoded bytes. Same errors as `zstdDecompress`.
  var outLen = 0
  let err = zstdDecompressImpl(input, limits, dst, outLen)
  if err != zeOk:
    raiseZstd(err)
  outLen

proc zstdDecompress*(input: openArray[byte];
                     limits: ZstdLimits = defaultZstdLimits()): seq[byte] =
  ## Decode every frame in `input`. Raises `PackitCodecError` on corrupt data,
  ## `PackitLimitError` past `limits`, `PackitUnsupportedError` for
  ## dictionaries and `PackitChecksumError` on a content-checksum mismatch.
  var buf: seq[byte]
  var outLen = 0
  let err = zstdDecompressImpl(input, limits, buf, outLen)
  if err != zeOk:
    raiseZstd(err)
  if outLen == 0:
    return @[]
  buf.setLen(outLen)
  buf
