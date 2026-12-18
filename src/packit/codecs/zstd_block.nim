## Zstandard compressed-block decoding: literals section, sequences section
## and sequence execution. Non-raising: corruption is reported as `ZErr`.

import ./zstd_common
import ./zstd_fse
import ./zstd_huf
import ./zstd_seqtab

{.push checks: off.}

type
  ZstdBlockCtx* = object
    ## State that persists between the blocks of one frame.
    huf*: HufDTable
    hufValid*: bool
    llT*, ofT*, mlT*: SeqTab
    llP*, ofP*, mlP*: ptr UncheckedArray[SeqEntry]
    llLog*, ofLog*, mlLog*: int
    llValid*, ofValid*, mlValid*: bool
    rep*: array[3, uint32]
    lits*: seq[byte]

  OutWin* = object
    ## Output window: `op` is the write position, `cap` the hard write limit
    ## (the buffer has >= 64 bytes of slack beyond it), `frameStart` the first
    ## byte of the current frame (history for matches starts there).
    data*: ptr UncheckedArray[byte]
    op*: int
    cap*: int
    frameStart*: int
    windowSize*: uint64
    capErr*: ZErr   ## reported when a write would pass `cap`

proc resetFrame*(c: var ZstdBlockCtx) =
  c.hufValid = false
  c.llValid = false
  c.ofValid = false
  c.mlValid = false
  c.rep = [1'u32, 4'u32, 8'u32]

proc decodeLiterals(c: var ZstdBlockCtx; src: ptr UncheckedArray[byte]; n: int;
                    bmax: int; consumed, litLen: var int): ZErr =
  if n < 1:
    return zeTruncated
  let b0 = int(src[0])
  let typ = b0 and 3
  let fmt = (b0 shr 2) and 3
  let lp = cast[ptr UncheckedArray[byte]](addr c.lits[0])
  if typ < 2:
    var hdr, size: int
    case fmt
    of 0, 2:
      hdr = 1
      size = b0 shr 3
    of 1:
      hdr = 2
      if n < 2: return zeTruncated
      size = int(load16(src, 0)) shr 4
    else:
      hdr = 3
      if n < 3: return zeTruncated
      size = int(load16(src, 0) or (uint32(src[2]) shl 16)) shr 4
    if size > bmax:
      return zeCorrupt
    if typ == 0:
      if hdr + size > n:
        return zeTruncated
      if size > 0:
        copyMem(lp, addr src[hdr], size)
      consumed = hdr + size
    else:
      if hdr + 1 > n:
        return zeTruncated
      let v = src[hdr]
      for i in 0 ..< size:
        lp[i] = v
      consumed = hdr + 1
    litLen = size
    return zeOk
  var hdr, regen, comp: int
  var streams4 = true
  case fmt
  of 0, 1:
    hdr = 3
    if n < 3: return zeTruncated
    let h = load16(src, 0) or (uint32(src[2]) shl 16)
    regen = int((h shr 4) and 0x3FF'u32)
    comp = int((h shr 14) and 0x3FF'u32)
    streams4 = fmt == 1
  of 2:
    hdr = 4
    if n < 4: return zeTruncated
    let h = load32(src, 0)
    regen = int((h shr 4) and 0x3FFF'u32)
    comp = int((h shr 18) and 0x3FFF'u32)
  else:
    hdr = 5
    if n < 5: return zeTruncated
    let h = uint64(load32(src, 0)) or (uint64(src[4]) shl 32)
    regen = int((h shr 4) and 0x3FFFF'u64)
    comp = int((h shr 22) and 0x3FFFF'u64)
  if regen > bmax or regen == 0:
    return zeCorrupt
  if hdr + comp > n:
    return zeTruncated
  var sp = hdr
  var slen = comp
  if typ == 2:
    var used: int
    let err = readHufTree(c.huf, cast[ptr UncheckedArray[byte]](addr src[hdr]), comp, used)
    if err != zeOk:
      return err
    c.hufValid = true
    sp += used
    slen -= used
  elif not c.hufValid:
    return zeCorrupt
  if slen <= 0:
    return zeCorrupt
  let sptr = cast[ptr UncheckedArray[byte]](addr src[sp])
  let err =
    if streams4: hufDecode4X(c.huf, sptr, slen, lp, regen)
    else: hufDecodeStream(c.huf, sptr, slen, lp, regen)
  if err != zeOk:
    return err
  consumed = hdr + comp
  litLen = regen
  zeOk

template predefPtr(t: untyped): ptr UncheckedArray[SeqEntry] =
  cast[ptr UncheckedArray[SeqEntry]](unsafeAddr t[0])

proc setupTable(st: var SeqTab; tab: var ptr UncheckedArray[SeqEntry];
                tabLog: var int; valid: var bool; kind: SeqKind;
                predef: ptr UncheckedArray[SeqEntry]; mode: int;
                src: ptr UncheckedArray[byte]; n: int; ip: var int;
                maxSym, maxLog: int; defLog: int): ZErr =
  case mode
  of 0:
    tab = predef
    tabLog = defLog
  of 1:
    if ip >= n:
      return zeTruncated
    if int(src[ip]) > maxSym:
      return zeCorrupt
    buildSeqRle(st, src[ip], kind)
    inc ip
    tab = cast[ptr UncheckedArray[SeqEntry]](addr st[0])
    tabLog = 0
  of 2:
    var norm: NormCounts
    var symCount, log, used: int
    var err = readNCount(cast[ptr UncheckedArray[byte]](addr src[ip]), n - ip,
                         maxSym, maxLog, norm, symCount, log, used)
    if err != zeOk:
      return err
    err = buildSeqTable(st, norm, symCount, log, kind)
    if err != zeOk:
      return err
    ip += used
    tab = cast[ptr UncheckedArray[SeqEntry]](addr st[0])
    tabLog = log
  else:
    if not valid:
      return zeCorrupt
    return zeOk
  valid = true
  zeOk

proc copy8(d, s: ptr UncheckedArray[byte]) {.inline.} =
  var v: uint64
  copyMem(addr v, s, 8)
  copyMem(d, addr v, 8)

proc copy16(d, s: ptr UncheckedArray[byte]) {.inline.} =
  var v: array[16, byte]
  copyMem(addr v[0], s, 16)
  copyMem(d, addr v[0], 16)

proc wildCopyLits(d, s: ptr UncheckedArray[byte]; n: int) {.inline.} =
  ## Copies at least `n` bytes in 16-byte steps (overshoots by < 16 on both
  ## sides; callers guarantee slack and that `d`/`s` do not overlap).
  copy16(d, s)
  if n > 16:
    var i = 16
    while i < n:
      copy16(cast[ptr UncheckedArray[byte]](cast[uint](d) + uint(i)),
             cast[ptr UncheckedArray[byte]](cast[uint](s) + uint(i)))
      i += 16

proc copyMatch(dst: ptr UncheckedArray[byte]; op, offset, length: int) {.inline.} =
  ## Writes `length` bytes (+ up to 15 of slack) at `op` from `op - offset`.
  let d = cast[ptr UncheckedArray[byte]](addr dst[op])
  if offset >= 16:
    wildCopyLits(d, cast[ptr UncheckedArray[byte]](addr dst[op - offset]), length)
  elif offset >= 8:
    var i = 0
    while i < length:
      copy8(cast[ptr UncheckedArray[byte]](addr dst[op + i]),
            cast[ptr UncheckedArray[byte]](addr dst[op - offset + i]))
      i += 8
  elif offset == 1:
    let v = uint64(dst[op - 1]) * 0x0101010101010101'u64
    var i = 0
    while i < length:
      copyMem(addr dst[op + i], unsafeAddr v, 8)
      i += 8
  else:
    # First 8 bytes one by one, then continue at the smallest multiple of
    # `offset` that is >= 8 (the pattern has that period too).
    let s = op - offset
    for i in 0 ..< 8:
      dst[op + i] = dst[s + i]
    if length > 8:
      let d2 = offset * ((8 + offset - 1) div offset)
      var i = 8
      while i < length:
        copy8(cast[ptr UncheckedArray[byte]](addr dst[op + i]),
              cast[ptr UncheckedArray[byte]](addr dst[op + i - d2]))
        i += 8
proc decodeBlock*(c: var ZstdBlockCtx; w: var OutWin; src: ptr UncheckedArray[byte];
                  n: int; bmax: int): ZErr =
  ## Decode one compressed block (`n` bytes at `src`) appending to `w`.
  var litLen, consumed: int
  if c.lits.len == 0:
    c.lits = newSeqUninit[byte](BlockMax + 64)
  when defined(zstdProf):
    let tp0 = rdtsc()
  var err = decodeLiterals(c, src, n, bmax, consumed, litLen)
  when defined(zstdProf):
    profT[0] += rdtsc() - tp0
  if err != zeOk:
    return err
  var ip = consumed
  if ip >= n:
    return zeTruncated
  var nSeq = int(src[ip])
  inc ip
  if nSeq >= 128:
    if nSeq < 255:
      if ip >= n: return zeTruncated
      nSeq = ((nSeq - 128) shl 8) + int(src[ip])
      inc ip
    else:
      if ip + 2 > n: return zeTruncated
      nSeq = int(load16(src, ip)) + 0x7F00
      ip += 2
  let blockStart = w.op
  let lits = cast[ptr UncheckedArray[byte]](addr c.lits[0])
  let dst = w.data
  if nSeq == 0:
    if ip != n:
      return zeCorrupt
    if w.op + litLen > w.cap:
      return w.capErr
    if litLen > 0:
      copyMem(addr dst[w.op], lits, litLen)
    w.op += litLen
    return zeOk
  if ip >= n:
    return zeTruncated
  let modes = int(src[ip])
  inc ip
  if (modes and 3) != 0:
    return zeCorrupt
  err = setupTable(c.llT, c.llP, c.llLog, c.llValid, skLL, predefPtr(PredefLL),
                   modes shr 6, src, n, ip, MaxLLCode, LLMaxLog, LLDefaultLog)
  if err != zeOk: return err
  err = setupTable(c.ofT, c.ofP, c.ofLog, c.ofValid, skOF, predefPtr(PredefOF),
                   (modes shr 4) and 3, src, n, ip, MaxOFCode, OFMaxLog, OFDefaultLog)
  if err != zeOk: return err
  err = setupTable(c.mlT, c.mlP, c.mlLog, c.mlValid, skML, predefPtr(PredefML),
                   (modes shr 2) and 3, src, n, ip, MaxMLCode, MLMaxLog, MLDefaultLog)
  if err != zeOk: return err
  when defined(zstdProf):
    let tp1 = rdtsc()
    profT[1] += tp1 - tp0 - (tp1 - tp1)
  var r: RBits
  if not initRBits(r, cast[ptr UncheckedArray[byte]](addr src[ip]), n - ip):
    return zeCorrupt
  refill(r)
  var sLL = int(readBits(r, c.llLog))
  var sOF = int(readBits(r, c.ofLog))
  var sML = int(readBits(r, c.mlLog))
  var rep1 = c.rep[0]
  var rep2 = c.rep[1]
  var rep3 = c.rep[2]
  var lp = 0
  var op = w.op
  let limit = min(w.cap, blockStart + bmax)
  let history0 = w.frameStart
  let window = w.windowSize
  for i in 0 ..< nSeq:
    let eLL = c.llP[sLL]
    let eOF = c.ofP[sOF]
    let eML = c.mlP[sML]
    # One refill covers the whole sequence unless the extra-bit counts are
    # large (at most 57 bits are guaranteed per refill).
    let big = int(eOF.nbAdd) + int(eML.nbAdd) + int(eLL.nbAdd) +
              int(eLL.nbBits) + int(eML.nbBits) + int(eOF.nbBits) > 57
    refill(r)
    let offValue = uint64(eOF.base + readBits(r, int(eOF.nbAdd)))
    if big:
      refill(r)
    let ml = int(eML.base) + int(readBits(r, int(eML.nbAdd)))
    let ll = int(eLL.base) + int(readBits(r, int(eLL.nbAdd)))
    if big:
      refill(r)
    if i < nSeq - 1:
      sLL = int(eLL.newState) + int(readBits(r, int(eLL.nbBits)))
      sML = int(eML.newState) + int(readBits(r, int(eML.nbBits)))
      sOF = int(eOF.newState) + int(readBits(r, int(eOF.nbBits)))
    var offset: uint64
    if offValue > 3'u64:
      offset = offValue - 3'u64
      rep3 = rep2
      rep2 = rep1
      rep1 = uint32(offset and 0xFFFFFFFF'u64)
    else:
      let idx = int(offValue) - 1 + (if ll == 0: 1 else: 0)
      case idx
      of 0:
        offset = uint64(rep1)
      of 1:
        offset = uint64(rep2)
        rep2 = rep1
        rep1 = uint32(offset)
      of 2:
        offset = uint64(rep3)
        rep3 = rep2
        rep2 = rep1
        rep1 = uint32(offset)
      else:
        offset = uint64(rep1) - 1'u64
        if offset == 0'u64:
          return zeCorrupt
        rep3 = rep2
        rep2 = rep1
        rep1 = uint32(offset)
    if ll > litLen - lp:
      return zeCorrupt
    if op + ll + ml > limit:
      return if w.cap < blockStart + bmax: w.capErr else: zeCorrupt
    if ll > 0:
      wildCopyLits(cast[ptr UncheckedArray[byte]](addr dst[op]),
                   cast[ptr UncheckedArray[byte]](addr lits[lp]), ll)
      lp += ll
      op += ll
    if offset > uint64(op - history0) or offset > window:
      return zeCorrupt
    copyMatch(dst, op, int(offset), ml)
    op += ml
  when defined(zstdProf):
    profT[2] += rdtsc() - tp1
    profT[3] += 1
  if not atEnd(r):
    return zeCorrupt
  let tail = litLen - lp
  if op + tail > limit:
    return if w.cap < blockStart + bmax: w.capErr else: zeCorrupt
  if tail > 0:
    copyMem(addr dst[op], addr lits[lp], tail)
    op += tail
  w.op = op
  c.rep = [rep1, rep2, rep3]
  zeOk
