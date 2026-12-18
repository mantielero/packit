## Persistent, resumable DEFLATE inflate core (Task A2).
##
## This is the incremental/streaming/sink/unknown-size counterpart to the
## whole-buffer known-size `inflate_fast2` path. It reuses fast2's validated
## Huffman table builder, entry encoding, length/distance tables and fast
## match copy, but replaces the whole-input overread reader with an exact,
## chunk-aware persistent reader:
##
## * Bit-reader state (`pos`/`buf`/`cnt`) is carried across calls and blocks;
##   unread bits stay in the register, block positions are never rounded to a
##   byte boundary, and no pointer into a caller input sequence is retained.
## * Input arrives in arbitrary chunks (including one byte). When real bits
##   run out mid-symbol the decoder suspends at the last symbol boundary and
##   resumes there when more data is fed -- a large block is never re-decoded
##   (only the in-flight symbol is retried). Incomplete input is signalled as
##   `drNeedInput`; malformed input raises `PackitCodecError`/`PackitLimitError`.
## * Output goes to one contiguous window that doubles as the 32 KiB
##   back-reference history and the pending sink buffer. It can grow without
##   a sink (unknown-size whole buffer) or flush chunks to a `DataSink` while
##   retaining the DEFLATE history (streaming / bounded memory).
##
## The reference bit-by-bit decoder (`inflateConsumedRef`) and the previous
## `inflate_fast` core remain available as fallback/oracle. Untrusted input:
## every failure is an explicit packit error, never an assert/Defect.

import ../errors
import ./codec_base
import ./inflate_fast2

{.push boundChecks: off, overflowChecks: off, rangeChecks: off.}

const
  WindowSize* = 32 * 1024
  FlushSize* = 16 * 1024
  InputPad = 64                 # zero tail bytes for safe 8-byte loads
  OutMargin = 320               # match-copy overrun + max length slack

type
  NeedInputError = object of CatchableError
    ## Internal control-flow signal: real input bits ran out. Never a
    ## PackitError and never escapes a public feed/finish boundary.

  Phase = enum
    phHeader,                   # at a block start: BFINAL/BTYPE
    phStoredHdr,                # stored block: align + LEN/NLEN
    phStoredData,               # stored block: copying payload
    phData                      # fixed/dynamic Huffman symbol loop

  EReader = object
    pos*: int                   # next byte to load into `buf`
    buf*: uint64                # buffered bits, LSB-first (real bits only)
    cnt*: int                   # valid real bits in `buf`
    inEnd*: int                 # real input length (before zero padding)

  InflateCore* = object
    br*: EReader
    inBuf*: seq[byte]           # accumulated unconsumed input + InputPad zeros
    inReal*: int                # real compressed bytes in inBuf (rest is pad)
    window*: seq[byte]          # history tail + unflushed pending output
    winLen*: int                # valid bytes in window
    flushMark*: int             # window index up to which was sink-emitted
    tabs*: Fast2Tables
    tabsKind*: int              # -1 none, 0 fixed, 1 dynamic
    phase*: Phase
    bfinal*: bool
    btype*: int
    storedRem*: int             # remaining stored-block payload bytes
    total*: uint64              # total decompressed bytes (all flushes)
    maxOut*: uint64
    sink*: DataSink
    done*: bool
    started*: bool

  DecodeResult* = enum
    drNeedInput,                # suspended: feed more input and call again
    drDone                      # final block fully decoded

# ---------------------------------------------------------------------------
# Exact persistent bit reader. `inBuf` carries InputPad readable zero bytes
# after inReal so the unconditional 8-byte load never overruns the allocation;
# only actually-available real bytes are counted, so truncated input is
# detected precisely (no fabricated consumable bits).
# ---------------------------------------------------------------------------

template dropBits(br: var EReader; n: int) =
  br.buf = br.buf shr n
  br.cnt -= n

proc refillExact(br: var EReader; ip: ptr UncheckedArray[byte]) =
  while br.cnt <= 56 and br.pos < br.inEnd:
    var w: uint64
    copyMem(addr w, addr ip[br.pos], 8)
    var added = (64 - br.cnt) div 8
    let avail = br.inEnd - br.pos
    if added > avail:
      added = avail
    if added < 8:
      w = w and ((1'u64 shl (added * 8)) - 1'u64)
    br.buf = br.buf or (w shl br.cnt)
    br.pos += added
    br.cnt += added * 8

proc needExact(br: var EReader; ip: ptr UncheckedArray[byte]; n: int) {.inline.} =
  if br.cnt < n:
    refillExact(br, ip)
    if br.cnt < n:
      raise new(NeedInputError)

proc takeExact(br: var EReader; ip: ptr UncheckedArray[byte]; n: int): int {.inline.} =
  if n == 0:
    return 0
  needExact(br, ip, n)
  result = int(br.buf and ((1'u64 shl n) - 1'u64))
  dropBits(br, n)

proc consumedWhole*(br: EReader): int {.inline.} =
  # Whole input bytes fully consumed: loaded bytes minus buffered whole
  # unread bytes. Unread sub-byte tail bits round the stream end up to the
  # next byte boundary (gzip/zlib trailer start).
  let c = br.pos - (br.cnt div 8)
  if c < 0:
    result = 0
  elif c > br.inEnd:
    result = br.inEnd
  else:
    result = c

# ---------------------------------------------------------------------------
# Input buffer ownership: append chunks, keep the zero-pad invariant, and
# discard fully-consumed whole bytes (adjusting the persistent cursor).
# ---------------------------------------------------------------------------

proc maintainPad(core: var InflateCore; realLen: int) =
  # inBuf has realLen real bytes followed by InputPad zero bytes; seq len is
  # realLen + InputPad. Ensure capacity and zero the pad region.
  let totalLen = realLen + InputPad
  if core.inBuf.len < totalLen:
    var nb = newSeqUninit[byte](totalLen)
    if realLen > 0 and core.inBuf.len > 0:
      let copy = min(realLen, core.inBuf.len)
      copyMem(addr nb[0], addr core.inBuf[0], copy)
    core.inBuf = move(nb)
  else:
    core.inBuf.setLen(totalLen)
  zeroMem(addr core.inBuf[realLen], InputPad)
  core.inReal = realLen

proc appendInput*(core: var InflateCore; chunk: openArray[byte]) =
  if chunk.len == 0:
    return
  let oldReal = core.inReal
  maintainPad(core, oldReal + chunk.len)
  copyMem(addr core.inBuf[oldReal], unsafeAddr chunk[0], chunk.len)
  # Re-zero pad (copyMem of chunk cannot reach it, but be explicit).
  zeroMem(addr core.inBuf[oldReal + chunk.len], InputPad)

proc initCore*(sink: DataSink; maxOut: uint64 = 0'u64): InflateCore =
  result.sink = sink
  result.maxOut = maxOut
  result.tabsKind = -1
  result.phase = phHeader
  result.br = EReader(pos: 0, buf: 0'u64, cnt: 0, inEnd: 0)
  result.window = @[]
  result.winLen = 0
  result.flushMark = 0
  result.total = 0'u64
  result.done = false
  result.started = false
  maintainPad(result, 0)
  initTables(result.tabs)

proc discardConsumedInput*(core: var InflateCore) =
  ## Drop whole consumed bytes before the persistent cursor to bound the
  ## accumulated input. The reader register (`buf`/`cnt`) always survives:
  ## a partial trailing byte's unread bits live there and must resume. This
  ## mirrors the proven InflateStream discard/compaction invariant.
  let c = consumedWhole(core.br)
  if c <= 0:
    return
  let real = core.inReal
  if c < real:
    let remaining = real - c
    copyMem(addr core.inBuf[0], addr core.inBuf[c], remaining)
    maintainPad(core, remaining)
  else:
    # All fed bytes are at/before the rounded consumed boundary; the decoder
    # may still hold a few buffered register bits waiting for more input.
    # Clear only the byte buffer, never buf/cnt.
    maintainPad(core, 0)
  core.br.pos -= c
  # buf/cnt intentionally unchanged.

proc unconsumedTail*(core: InflateCore): seq[byte] =
  ## Real bytes fed but not whole-consumed (trailer / next member).
  let c = consumedWhole(core.br)
  if c >= core.inReal:
    return @[]
  let n = core.inReal - c
  var tail = newSeqUninit[byte](n)
  copyMem(addr tail[0], addr core.inBuf[c], n)
  tail

# ---------------------------------------------------------------------------
# Output window: growth, limit checks, sink flush + 32 KiB history.
# ---------------------------------------------------------------------------

proc ensureWindow(core: var InflateCore; need: int) =
  if need <= core.window.len:
    return
  let cap = max(need, max(core.window.len * 2, 4096))
  var nw = newSeqUninit[byte](cap)
  if core.winLen > 0:
    copyMem(addr nw[0], addr core.window[0], core.winLen)
  core.window = move(nw)

proc checkLimit(core: var InflateCore; add: int) =
  if core.maxOut > 0'u64 and core.total + uint64(add) > core.maxOut:
    raise packitLimit("Decompressed size exceeds limit (" & $core.maxOut & " bytes)")

proc compactHistory(core: var InflateCore) =
  ## After a sink flush, retain the last WindowSize bytes as back-reference
  ## history. Compaction is amortized: only move once the window has grown
  ## several spans long (matching the previous InflateStream/InflateState
  ## thresholds), so a small block does not trigger a 32 KiB copy each time.
  if core.winLen > WindowSize * 4:
    let keep = WindowSize
    let drop = core.winLen - keep
    copyMem(addr core.window[0], addr core.window[drop], keep)
    core.winLen = keep
  core.flushMark = core.winLen

proc flushWindow(core: var InflateCore; force: bool) =
  if core.sink.isNil:
    return
  let pending = core.winLen - core.flushMark
  if pending <= 0:
    return
  if not force and pending < FlushSize:
    return
  core.sink(core.window.toOpenArray(core.flushMark, core.winLen - 1))
  core.flushMark = core.winLen
  compactHistory(core)

proc emitLiteral(core: var InflateCore; b: byte) =
  checkLimit(core, 1)
  ensureWindow(core, core.winLen + 1 + OutMargin)
  core.window[core.winLen] = b
  inc core.winLen
  inc core.total
  if core.sink != nil and core.winLen - core.flushMark >= FlushSize:
    flushWindow(core, false)

proc copyMatchWindow(core: var InflateCore; dist, length: int) =
  if dist <= 0 or dist > core.winLen:
    raise packitCodec("Invalid back-reference distance")
  checkLimit(core, length)
  ensureWindow(core, core.winLen + length + OutMargin)
  let op = cast[ptr UncheckedArray[byte]](addr core.window[0])
  let start = core.winLen - dist
  if dist >= 8 and length >= 8 and core.winLen + length + OutMargin <= core.window.len:
    # Fast unrolled copy; may overrun the logical match end, but OutMargin
    # keeps every store inside the allocation and it is overwritten/ignored.
    discard copyMatchFast(op, core.winLen, dist, length)
    core.winLen += length
  else:
    var s = start
    var q = core.winLen
    let stop = q + length
    while q < stop:
      core.window[q] = core.window[s]
      inc q
      inc s
    core.winLen = q
  inc core.total, uint64(length)
  if core.sink != nil and core.winLen - core.flushMark >= FlushSize:
    flushWindow(core, false)

# ---------------------------------------------------------------------------
# Huffman symbol decode (exact reader). Mirrors fast2.decodeSym/table walk
# but every refill is exact and insufficiency raises NeedInputError. The
# caller wraps each symbol in a snapshot so a mid-symbol suspend is atomic.
# ---------------------------------------------------------------------------

proc dDecodeSym(br: var EReader; ip: ptr UncheckedArray[byte];
                t: Fast2Table; what: string): uint32 =
  if t.empty:
    raise packitCodec("Empty Huffman tree (" & what & ")")
  if br.cnt < t.bits:
    refillExact(br, ip)
  # Whether the primary peek has a full table-width of REAL buffered bits.
  # Near the end of a truncated stream the high peek bits are zero-filled;
  # a short replicated code is still valid, but a long/subtable/invalid
  # prefix then means "need more input", not "malformed".
  let fullPeek = br.cnt >= t.bits
  var e = t.entries[int(br.buf and ((1'u64 shl t.bits) - 1'u64))]
  if (e and ExcFlag) != 0'u32:
    if (e and SubFlag) != 0'u32:
      let tb = int(e and 0xff'u32)
      if tb < 1 or tb > 12 or tb != t.bits:
        raise packitCodec("Invalid Huffman subtable (" & what & ")")
      needExact(br, ip, tb)
      dropBits(br, tb)
      let sb = int((e shr 8) and 0xf'u32)
      if sb < 1 or sb > 7:
        raise packitCodec("Invalid Huffman subtable (" & what & ")")
      # Best-effort top-up only. The sb index width includes don't-care
      # lookahead beyond the actual remaining codeword: subtable replication
      # makes zero high index bits select the same entry, so near end of
      # stream we must NOT hard-require sb real bits (the overread reader
      # supplied zero padding here). The consumed sub codeword length is
      # range-checked with needExact(n) after the sub entry is resolved.
      refillExact(br, ip)
      let base = int(e shr 16)
      let subIdx = base + int(br.buf and ((1'u64 shl sb) - 1'u64))
      if base < 0 or subIdx < 0 or subIdx >= t.entries.len:
        raise packitCodec("Invalid Huffman subtable index (" & what & ")")
      e = t.entries[subIdx]
      if (e and ExcFlag) != 0'u32:
        if (e and SubFlag) != 0'u32:
          raise packitCodec("Invalid Huffman subtable (" & what & ")")
        if (e and InvalidFlag) != 0'u32 or (e and EobFlag) == 0'u32:
          if not fullPeek:
            raise new(NeedInputError)
          raise packitCodec("Invalid Huffman code (" & what & ")")
        let cl = int((e shr 8) and 0xf'u32)
        let n = int(e and 0xff'u32)
        if cl < 1 or cl > 15 or n != cl:
          raise packitCodec("Invalid Huffman code (" & what & ")")
        needExact(br, ip, n)
        dropBits(br, n)
        return e
      let codeLen = int((e shr 8) and 0xf'u32)
      let total = int(e and 0xff'u32)
      if codeLen < 1 or codeLen > sb or total < codeLen:
        raise packitCodec("Invalid Huffman code (" & what & ")")
      needExact(br, ip, codeLen)
      dropBits(br, codeLen)
      return e
    if (e and InvalidFlag) != 0'u32 or (e and EobFlag) == 0'u32:
      # A zero-extended truncated long/invalid prefix is incomplete input;
      # only a full-width real invalid peek is a malformed stream.
      if (e and InvalidFlag) != 0'u32 and not fullPeek:
        raise new(NeedInputError)
      raise packitCodec("Invalid Huffman code (" & what & ")")
    let cl = int((e shr 8) and 0xf'u32)
    let n = int(e and 0xff'u32)
    if cl < 1 or cl > 15 or n != cl:
      raise packitCodec("Invalid Huffman code (" & what & ")")
    needExact(br, ip, n)
    dropBits(br, n)
    return e
  let codeLen = int((e shr 8) and 0xf'u32)
  let total = int(e and 0xff'u32)
  if codeLen < 1 or codeLen > t.bits or total < codeLen:
    raise packitCodec("Invalid Huffman code length (" & what & ")")
  # Exact-reader guard: never consume/drop more codeword bits than are
  # actually buffered real bits. A truncated codeword suspends
  # (NeedInput, rolled back to the symbol boundary) instead of underflowing
  # cnt and decoding zero-fill as fake literals / overrunning the limit.
  needExact(br, ip, codeLen)
  dropBits(br, codeLen)
  e

proc buildDynamicExact(core: var InflateCore; br: var EReader;
                       ip: ptr UncheckedArray[byte]) =
  needExact(br, ip, 14)
  let hlit = takeExact(br, ip, 5) + 257
  let hdist = takeExact(br, ip, 5) + 1
  let hclen = takeExact(br, ip, 4) + 4
  if hlit > 288 or hdist > 32:
    raise packitCodec("Invalid dynamic Huffman header")
  var clLens: array[19, int]
  for i in 0 ..< hclen:
    needExact(br, ip, 3)
    clLens[CodeLenOrder[i]] = takeExact(br, ip, 3)
  buildTable(core.tabs.pre, clLens, PreBits, 2)
  var lens {.noinit.}: array[320, int]
  let numLens = hlit + hdist
  var i = 0
  while i < numLens:
    if br.cnt < 15:
      refillExact(br, ip)
    let e = dDecodeSym(br, ip, core.tabs.pre, "code-length")
    let s = int(e shr 16)
    if s <= 15:
      lens[i] = s; inc i
    elif s == 16:
      if i == 0:
        raise packitCodec("Invalid deflate code length repeat")
      needExact(br, ip, 2)
      let rep = 3 + takeExact(br, ip, 2)
      if i + rep > numLens:
        raise packitCodec("Code length repeat exceeds alphabet")
      let prev = lens[i - 1]
      for _ in 0 ..< rep:
        lens[i] = prev; inc i
    elif s == 17:
      needExact(br, ip, 3)
      let rep = 3 + takeExact(br, ip, 3)
      if i + rep > numLens:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0; inc i
    elif s == 18:
      needExact(br, ip, 7)
      let rep = 11 + takeExact(br, ip, 7)
      if i + rep > numLens:
        raise packitCodec("Code length zero-run exceeds alphabet")
      for _ in 0 ..< rep:
        lens[i] = 0; inc i
    else:
      raise packitCodec("Invalid code length symbol")
  buildTable(core.tabs.lit, lens.toOpenArray(0, hlit - 1), LitBits, 0)
  buildTable(core.tabs.dist, lens.toOpenArray(hlit, numLens - 1), DistBits, 1)
  core.tabsKind = 1

# ---------------------------------------------------------------------------
# Stored blocks (byte-aligned, resumable payload copy).
# ---------------------------------------------------------------------------

proc enterStored(core: var InflateCore; br: var EReader;
                 ip: ptr UncheckedArray[byte]) =
  # Align to the next byte boundary: discard the sub-byte remainder. After
  # this, buffered unread bits are whole bytes and `pos - cnt/8` is the index
  # of the next unread byte in the input buffer.
  dropBits(br, br.cnt and 7)
  let at = br.pos - (br.cnt div 8)
  if at + 4 > br.inEnd:
    raise new(NeedInputError)
  let nlen = int(ip[at]) or (int(ip[at + 1]) shl 8)
  let ncompl = int(ip[at + 2]) or (int(ip[at + 3]) shl 8)
  if (nlen xor 0xffff) != ncompl:
    raise packitCodec("Invalid stored block length")
  # Header consumed bytewise; payload copy starts after LEN/NLEN/NLEN-comp.
  # Any speculatively register-buffered payload bytes are re-read from the
  # input buffer by copyStored, so clearing buf/cnt and moving pos to the
  # payload start is exact.
  br.pos = at + 4
  br.buf = 0
  br.cnt = 0
  core.storedRem = nlen
  core.phase = phStoredData

proc copyStored(core: var InflateCore; br: var EReader;
                ip: ptr UncheckedArray[byte]): DecodeResult =
  while core.storedRem > 0:
    if br.pos >= br.inEnd:
      core.br = br
      return drNeedInput
    let avail = min(core.storedRem, br.inEnd - br.pos)
    checkLimit(core, avail)
    ensureWindow(core, core.winLen + avail + OutMargin)
    copyMem(addr core.window[core.winLen], addr ip[br.pos], avail)
    br.pos += avail
    core.winLen += avail
    core.total += uint64(avail)
    core.storedRem -= avail
    if core.sink != nil and core.winLen - core.flushMark >= FlushSize:
      flushWindow(core, false)
  br.buf = 0; br.cnt = 0
  core.br = br
  drDone

# ---------------------------------------------------------------------------
# Fast symbol loop. Decodes whole symbols while at least 8 real input bytes
# remain, so one refill always provides the 48 bits a literal/length +
# distance pair can need and no NeedInput check is required. Anything
# unusual (EOB, invalid entries, bad distance, output limit, short input)
# restores the symbol-boundary snapshot and returns; the exact path above
# then handles that symbol and raises or suspends as appropriate. It is one
# proc per call, not per symbol, so the (platform-costly) error-flag setup
# of raising procs is paid once.
# ---------------------------------------------------------------------------

const MaxMatchLen = 258

proc fastSymbols(core: var InflateCore; br: var EReader;
                 ip: ptr UncheckedArray[byte]) =
  if core.tabs.lit.empty or core.tabs.dist.empty or core.window.len == 0 or
     br.cnt >= 64:
    return
  let lt = cast[ptr UncheckedArray[uint32]](addr core.tabs.lit.entries[0])
  let ln = core.tabs.lit.entries.len
  let lbits = core.tabs.lit.bits
  let lmask = (1'u64 shl lbits) - 1'u64
  let dt = cast[ptr UncheckedArray[uint32]](addr core.tabs.dist.entries[0])
  let dn = core.tabs.dist.entries.len
  let dbits = core.tabs.dist.bits
  let dmask = (1'u64 shl dbits) - 1'u64
  let hasSink = core.sink != nil
  let lim = if core.maxOut == 0'u64: high(uint64) shr 1 else: core.maxOut
  let inEnd = br.inEnd
  var bb = br.buf
  var bc = br.cnt
  var bp = br.pos
  var s0b = bb
  var s0c = bc
  var s0p = bp
  var wl = core.winLen
  var tot = core.total
  # 	ot is only synchronised at checkpoints: between them it is
  # totBase + (wl - wlBase).
  var totBase = tot
  var wlBase = core.winLen
  var op = cast[ptr UncheckedArray[byte]](addr core.window[0])
  var cap = core.window.len
  var wlStop = 0
  # Symbols are only decoded while `wl < wlStop`: that keeps a full match plus
  # the copy overrun margin inside the window, stays clear of the output
  # limit and stops where the next sink flush is due.
  template computeStop() =
    wlStop = cap - OutMargin - MaxMatchLen
    if hasSink:
      wlStop = min(wlStop, core.flushMark + FlushSize)
    if lim - tot < uint64(MaxMatchLen) + 1'u64:
      wlStop = wl
    elif lim - tot < uint64(1 shl 40):
      wlStop = min(wlStop, wl + int(lim - tot) - MaxMatchLen - 1)
  computeStop()
  block fast:
    while true:
      s0b = bb
      s0c = bc
      s0p = bp
      if bp + 8 > inEnd:
        break fast
      block refill:
        # Branchless refill (libdeflate style): bits above c may be stale
        # copies of upcoming input; every use masks, and the exit path
        # clears them before handing the state back.
        var w: uint64
        copyMem(addr w, addr ip[bp], 8)
        bb = bb or (w shl bc)
        bp += (63 - bc) shr 3
        bc = bc or 56
      if wl >= wlStop:
        tot = totBase + uint64(wl - wlBase)
        core.winLen = wl
        core.total = tot
        if hasSink and wl - core.flushMark >= FlushSize:
          flushWindow(core, false)
          wl = core.winLen
        wlBase = wl
        totBase = tot
        if wl + MaxMatchLen + OutMargin > cap:
          ensureWindow(core, wl + MaxMatchLen + OutMargin)
          op = cast[ptr UncheckedArray[byte]](addr core.window[0])
          cap = core.window.len
        computeStop()
        if wl >= wlStop:
          break fast

      var e = lt[int(bb and lmask)]
      if (e and ExcFlag) != 0'u32:
        if (e and SubFlag) == 0'u32:
          break fast
        let tb = int(e and 0xff'u32)
        let sbits = int((e shr 8) and 0xf'u32)
        bb = bb shr tb
        bc -= tb
        let idx = int(e shr 16) + int(bb and ((1'u64 shl sbits) - 1'u64))
        if idx >= ln:
          break fast
        e = lt[idx]
        if (e and ExcFlag) != 0'u32:
          break fast
      let lcl = int((e shr 8) and 0xf'u32)
      bb = bb shr lcl
      bc -= lcl
      if (e and LitFlag) != 0'u32:
        op[wl] = byte(e shr 16)
        inc wl
        # A refill leaves >= 56 bits: two more plain literals (<= 15 bits each)
        # fit without another refill. No reak fast below, so the snapshot
        # stays consistent with wl.
        let e2 = lt[int(bb and lmask)]
        if (e2 and LitFlag) != 0'u32:
          let c2 = int((e2 shr 8) and 0xf'u32)
          bb = bb shr c2
          bc -= c2
          op[wl] = byte(e2 shr 16)
          inc wl
          let e3 = lt[int(bb and lmask)]
          if (e3 and LitFlag) != 0'u32:
            let c3 = int((e3 shr 8) and 0xf'u32)
            bb = bb shr c3
            bc -= c3
            op[wl] = byte(e3 shr 16)
            inc wl
      else:
        let extra = int(e and 0xff'u32) - lcl
        let length = int(e shr 16) + int(bb and ((1'u64 shl extra) - 1'u64))
        bb = bb shr extra
        bc -= extra

        var d = dt[int(bb and dmask)]
        if (d and ExcFlag) != 0'u32:
          if (d and SubFlag) == 0'u32:
            break fast
          let tb = int(d and 0xff'u32)
          let sbits = int((d shr 8) and 0xf'u32)
          bb = bb shr tb
          bc -= tb
          let idx = int(d shr 16) + int(bb and ((1'u64 shl sbits) - 1'u64))
          if idx >= dn:
            break fast
          d = dt[idx]
          if (d and ExcFlag) != 0'u32:
            break fast
        let dcl = int((d shr 8) and 0xf'u32)
        bb = bb shr dcl
        bc -= dcl
        let dextra = int(d and 0xff'u32) - dcl
        let dist = int(d shr 16) + int(bb and ((1'u64 shl dextra) - 1'u64))
        bb = bb shr dextra
        bc -= dextra
        if dist < 1 or dist > wl:
          break fast
        discard copyMatchFast(op, wl, dist, length)
        wl += length
  br.buf = s0b and ((1'u64 shl s0c) - 1'u64)
  br.cnt = s0c
  br.pos = s0p
  core.winLen = wl
  core.total = totBase + uint64(wl - wlBase)

# ---------------------------------------------------------------------------
# Main resumable decode driver.
# ---------------------------------------------------------------------------

proc decodeAvailable*(core: var InflateCore): DecodeResult =
  ## Decode as much of `core.inBuf` as possible. Returns drNeedInput when more
  ## compressed bytes are required (state persisted; appendInput + call again),
  ## or drDone when the final block and stream end are reached. Malformed or
  ## over-limit input raises PackitCodecError/PackitLimitError.
  if core.done:
    return drDone
  let ip = cast[ptr UncheckedArray[byte]](addr core.inBuf[0])
  var br = core.br
  br.inEnd = core.inReal
  result = drNeedInput

  while true:
    # ---- Block header / stored phases may suspend; roll back to the block
    # start snapshot so a partial header is re-parsed cleanly on resume.
    let blockSnapPos = br.pos
    let blockSnapBuf = br.buf
    let blockSnapCnt = br.cnt
    let blockSnapPhase = core.phase
    let blockSnapStored = core.storedRem
    try:
      case core.phase
      of phHeader:
        needExact(br, ip, 3)
        core.bfinal = takeExact(br, ip, 1) == 1
        core.btype = takeExact(br, ip, 2)
        case core.btype
        of 0:
          core.phase = phStoredHdr
          enterStored(core, br, ip)
          # enterStored moves to phStoredData and may have raised NeedInput.
          if core.phase == phStoredData:
            let r = copyStored(core, br, ip)
            if r == drNeedInput:
              core.phase = phStoredData
              core.br = br
              return drNeedInput
            # stored block complete
            if core.bfinal:
              core.done = true
              flushWindow(core, true)
              core.br = br
              return drDone
            core.phase = phHeader
        of 1:
          if core.tabsKind != 0:
            buildFixedTables(core.tabs)
            core.tabsKind = 0
          core.phase = phData
        of 2:
          buildDynamicExact(core, br, ip)
          core.phase = phData
        else:
          raise packitCodec("Invalid deflate block type")

      of phStoredHdr:
        enterStored(core, br, ip)
        if core.phase == phStoredData:
          let r = copyStored(core, br, ip)
          if r == drNeedInput:
            core.br = br
            return drNeedInput
          if core.bfinal:
            core.done = true
            flushWindow(core, true)
            core.br = br
            return drDone
          core.phase = phHeader

      of phStoredData:
        let r = copyStored(core, br, ip)
        if r == drNeedInput:
          core.br = br
          return drNeedInput
        if core.bfinal:
          core.done = true
          flushWindow(core, true)
          core.br = br
          return drDone
        core.phase = phHeader

      of phData:
        # Huffman symbol loop for the current fixed/dynamic block. Tables and
        # the reader persist in `core` across NeedInput suspensions. EOB ends
        # the block; non-final blocks return to phHeader for the next header.
        while true:
          fastSymbols(core, br, ip)
          # Symbol-boundary snapshot: if input runs out mid-symbol, restore
          # here and resume by re-decoding only this symbol (never the block).
          let sPos = br.pos
          let sBuf = br.buf
          let sCnt = br.cnt
          let sWin = core.winLen
          try:
            let e = dDecodeSym(br, ip, core.tabs.lit, "literal/length")
            if (e and LitFlag) != 0'u32:
              emitLiteral(core, byte(e shr 16))
              continue
            if (e and EobFlag) != 0'u32:
              # End-of-block; the EOB codeword was already consumed by
              # dDecodeSym. Flush any pending output before block boundary.
              flushWindow(core, true)
              if core.bfinal:
                core.done = true
                core.br = br
                return drDone
              core.phase = phHeader
              break
            if (e and ExcFlag) != 0'u32:
              raise packitCodec("Invalid literal/length code")

            # Length / back-reference match.
            let total = int(e and 0xff'u32)
            let codeLen = int((e shr 8) and 0xf'u32)
            let extra = total - codeLen
            if extra < 0 or extra > 5:
              raise packitCodec("Invalid literal/length code")
            let length = int(e shr 16) + takeExact(br, ip, extra)

            let d = dDecodeSym(br, ip, core.tabs.dist, "distance")
            if (d and ExcFlag) != 0'u32:
              raise packitCodec("Invalid distance code")
            let dtotal = int(d and 0xff'u32)
            let dcodeLen = int((d shr 8) and 0xf'u32)
            let dextra = dtotal - dcodeLen
            if dextra < 0 or dextra > 13:
              raise packitCodec("Invalid distance code")
            let dist = int(d shr 16) + takeExact(br, ip, dextra)
            copyMatchWindow(core, dist, length)

          except NeedInputError:
            # Mid-symbol / mid-refill exhaustion: undo partial consumption so
            # the symbol is re-decoded atomically after more input arrives.
            br.pos = sPos
            br.buf = sBuf
            br.cnt = sCnt
            core.winLen = sWin
            core.br = br
            return drNeedInput

        # Non-final block ended: outer loop re-enters at phHeader with the
        # persisted reader and tables to parse the next block header.
        continue

    except NeedInputError:
      # Header / stored-hdr / dynamic-header exhaustion: roll back to the
      # block-start boundary and suspend; the header is re-parsed on resume.
      br.pos = blockSnapPos
      br.buf = blockSnapBuf
      br.cnt = blockSnapCnt
      core.phase = blockSnapPhase
      core.storedRem = blockSnapStored
      core.br = br
      return drNeedInput

  # Unreachable: the outer loop only exits via drDone/drNeedInput returns.
  return drNeedInput

proc finish*(core: var InflateCore) =
  ## Signal end of input. Raises on a truncated stream.
  if core.done:
    flushWindow(core, true)
    return
  let r = decodeAvailable(core)
  if r != drDone or not core.done:
    raise packitCodec("Unexpected end of deflate stream")
  flushWindow(core, true)

# ---------------------------------------------------------------------------
# One-shot whole-buffer adapters (unknown-size output and sink).
# ---------------------------------------------------------------------------

proc feedAll(core: var InflateCore; input: openArray[byte]) =
  core.appendInput(input)
  core.started = true
  let r = decodeAvailable(core)
  if r == drNeedInput or not core.done:
    # Whole complete input fed but decoder wants more: genuinely truncated.
    raise packitCodec("Unexpected end of deflate stream")
  core.finish()

proc inflateStatefulConsumed*(input: openArray[byte]; sink: DataSink;
                              maxOut: uint64 = 0'u64):
    tuple[written: uint64, consumed: int] =
  ## Whole-buffer decompress to `sink` (or growable output when sink is nil),
  ## reporting consumed whole input bytes (supports concatenated members).
  if input.len == 0:
    return (0'u64, 0)
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateStateful requires a little-endian host")
  var core = initCore(sink, maxOut)
  core.feedAll(input)
  let written = core.total
  let consumed = consumedWhole(core.br)
  (written, consumed)

proc inflateStatefulInto*(input: openArray[byte]; dst: var seq[byte];
                          maxOut: uint64 = 0'u64): int {.gcsafe.} =
  ## Unknown-size whole-buffer decompress into a growable `dst`. Uses the
  ## persistent exact core (no known output size required).
  if input.len == 0:
    if dst.len != 0:
      dst.setLen(0)
    return 0
  when cpuEndian == bigEndian:
    raise packitUnsupported("inflateStateful requires a little-endian host")
  var core = initCore(nil, maxOut)
  # sink is nil on this growable whole-buffer path: flushWindow returns at
  # its isNil guard before any indirect closure call, so the shared decode
  # tree is GC-safe here (the closure call only exists in sink/stream mode).
  {.cast(gcsafe).}:
    core.feedAll(input)
  let n = core.winLen
  core.window.setLen(n)
  dst = move(core.window)
  n

{.pop.}
