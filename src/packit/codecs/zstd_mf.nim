## Zstandard encoder: compression parameters per level (the libzstd 1.5.7
## tables for levels 1-9) and the fast / double-fast match finders. They run
## over one block of a contiguous input and fill a `SeqStore`. Non-raising.

import ./zstd_common
import ./zstd_seqstore

{.push checks: off, raises: [].}

type
  ZStrat* = enum
    zsFast, zsDfast, zsGreedy, zsLazy, zsLazy2

  ZParams* = object
    wlog*, clog*, hlog*, slog*, mml*, tlen*: int
    strat*: ZStrat

  MatchFinder* = object
    p*: ZParams
    hash*: seq[uint32]    ## short hash (fast, dfast) or head table (lazy)
    hash2*: seq[uint32]   ## long hash (dfast)
    chain*: seq[uint32]   ## chain table (greedy / lazy)
    tags*: seq[uint8]     ## 8-bit tags of the row hash table (lazy levels)
    nextUpd*: int         ## next position to insert into the match tables

const
  MaxLevel* = 9
  MinLevel* = 1

type CRow = tuple[w, c, h, s, l, t: int, st: ZStrat]

const Tables: array[4, array[MaxLevel + 1, CRow]] = [
  [ (19, 12, 13, 1, 6, 1, zsFast),
    (19, 13, 14, 1, 7, 0, zsFast),
    (20, 15, 16, 1, 6, 0, zsFast),
    (21, 16, 17, 1, 5, 0, zsDfast),
    (21, 18, 18, 1, 5, 0, zsDfast),
    (21, 18, 19, 3, 5, 2, zsGreedy),
    (21, 18, 19, 3, 5, 4, zsLazy),
    (21, 19, 20, 4, 5, 8, zsLazy),
    (21, 19, 20, 4, 5, 16, zsLazy2),
    (22, 20, 21, 4, 5, 16, zsLazy2) ],
  [ (18, 12, 13, 1, 5, 1, zsFast),
    (18, 13, 14, 1, 6, 0, zsFast),
    (18, 14, 14, 1, 5, 0, zsDfast),
    (18, 16, 16, 1, 4, 0, zsDfast),
    (18, 16, 17, 3, 5, 2, zsGreedy),
    (18, 17, 18, 5, 5, 2, zsGreedy),
    (18, 18, 19, 3, 5, 4, zsLazy),
    (18, 18, 19, 4, 4, 4, zsLazy),
    (18, 18, 19, 4, 4, 8, zsLazy2),
    (18, 18, 19, 5, 4, 8, zsLazy2) ],
  [ (17, 12, 12, 1, 5, 1, zsFast),
    (17, 12, 13, 1, 6, 0, zsFast),
    (17, 13, 15, 1, 5, 0, zsFast),
    (17, 15, 16, 2, 5, 0, zsDfast),
    (17, 17, 17, 2, 4, 0, zsDfast),
    (17, 16, 17, 3, 4, 2, zsGreedy),
    (17, 16, 17, 3, 4, 4, zsLazy),
    (17, 16, 17, 3, 4, 8, zsLazy2),
    (17, 16, 17, 4, 4, 8, zsLazy2),
    (17, 16, 17, 5, 4, 8, zsLazy2) ],
  [ (14, 12, 13, 1, 5, 1, zsFast),
    (14, 14, 15, 1, 5, 0, zsFast),
    (14, 14, 15, 1, 4, 0, zsFast),
    (14, 14, 15, 2, 4, 0, zsDfast),
    (14, 14, 14, 4, 4, 2, zsGreedy),
    (14, 14, 14, 3, 4, 4, zsLazy),
    (14, 14, 14, 4, 4, 8, zsLazy2),
    (14, 14, 14, 6, 4, 8, zsLazy2),
    (14, 14, 14, 8, 4, 8, zsLazy2),
    (14, 15, 14, 5, 4, 8, zsLazy2) ] ]

proc getParams*(level: int; srcSize: int): ZParams =
  ## libzstd's `ZSTD_getCParams` for a known source size (levels clamped to
  ## 1..9), including the window / hash / chain log reduction for small input.
  let lv = max(MinLevel, min(MaxLevel, level))
  let t =
    if srcSize <= 16 * 1024: 3
    elif srcSize <= 128 * 1024: 2
    elif srcSize <= 256 * 1024: 1
    else: 0
  let r = Tables[t][lv]
  result = ZParams(wlog: r.w, clog: r.c, hlog: r.h, slog: r.s, mml: r.l,
                   tlen: r.t, strat: r.st)
  let srcLog = max(highBit32(uint32(max(srcSize - 1, 1))) + 1, 6)
  if result.wlog > srcLog:
    result.wlog = srcLog
  if result.wlog < 10:
    result.wlog = 10
  if result.hlog > result.wlog + 1:
    result.hlog = result.wlog + 1
  if result.clog > result.wlog:
    result.clog = result.wlog
  if result.clog < 6:
    result.clog = 6
  if result.hlog < 6:
    result.hlog = 6

const RowMinWindowLog = 14

proc rebase*(m: var MatchFinder; delta: int) =
  ## All stored positions move down by delta (0 = empty after the shift).
  ## The chain table is indexed by position modulo its size and is only used
  ## for windows of 16 KiB or less, which never slide.
  let d = uint32(delta)
  for i in 0 ..< m.hash.len:
    let e = m.hash[i]
    m.hash[i] = if e > d: e - d else: 0'u32
  for i in 0 ..< m.hash2.len:
    let e = m.hash2[i]
    m.hash2[i] = if e > d: e - d else: 0'u32
  m.nextUpd = max(m.nextUpd - delta, 1)

proc initMf*(m: var MatchFinder; p: ZParams) =
  m.p = p
  m.nextUpd = 1
  m.hash = newSeq[uint32](1 shl p.hlog)
  case p.strat
  of zsFast:
    m.hash2 = @[]
    m.chain = @[]
  of zsDfast:
    m.hash2 = newSeq[uint32](1 shl p.hlog)
    m.hash = newSeq[uint32](1 shl p.clog)
    m.chain = @[]
  else:
    m.hash2 = @[]
    if p.wlog > RowMinWindowLog:
      m.chain = @[]
      m.tags = newSeq[uint8](1 shl p.hlog)
    else:
      m.chain = newSeq[uint32](1 shl p.clog)

type Src = ptr UncheckedArray[byte]

template hashMls(src: Src; i: int; mls: static int; bits: int): int =
  when mls == 4:
    int((load32(src, i) * 2654435761'u32) shr uint32(32 - bits))
  elif mls == 5:
    int(((load64(src, i) shl 24) * 889523592379'u64) shr uint64(64 - bits))
  elif mls == 6:
    int(((load64(src, i) shl 16) * 227718039650203'u64) shr uint64(64 - bits))
  elif mls == 7:
    int(((load64(src, i) shl 8) * 58295818150454627'u64) shr uint64(64 - bits))
  else:
    int((load64(src, i) * 0xCF1BBCDCB7A56463'u64) shr uint64(64 - bits))

proc countMatch(src: Src; a, b, limit: int): int {.inline.} =
  ## Common bytes of `src[a..]` and `src[b..]`, with `a` bounded by `limit`.
  var n = 0
  while a + n + 8 <= limit:
    let x = load64(src, a + n) xor load64(src, b + n)
    if x != 0'u64:
      return n + (lowBit64(x) shr 3)
    n += 8
  while a + n < limit and src[a + n] == src[b + n]:
    inc n
  n

# ---------------------------------------------------------------------------
# Shared block state: the sequence store is mirrored into locals while a
# block is scanned (repeat offsets, write pointers) and written back once.

template setupStore() {.dirty.} =
  var r1 = st.rep[0]
  var r2 = st.rep[1]
  var r3 = st.rep[2]
  let sq = cast[ptr UncheckedArray[SeqRec]](addr st.recs[0])
  var ns = st.n
  let lbase = cast[Src](addr st.lits[0])
  var nl = st.nLit
  let wild = stop + 16 <= total

template litCopy(a, cnt: untyped) {.dirty.} =
  block:
    let nn = cnt
    if wild and nn <= 64:
      var i = 0
      while i < nn:
        copyMem(addr lbase[nl + i], addr src[a + i], 16)
        i += 16
    else:
      copyMem(addr lbase[nl], addr src[a], nn)
    nl += nn

template finishStore() {.dirty.} =
  if stop > anchor:
    copyMem(addr lbase[nl], addr src[anchor], stop - anchor)
    nl += stop - anchor
  st.rep[0] = r1
  st.rep[1] = r2
  st.rep[2] = r3
  st.n = ns
  st.nLit = nl

# ---------------------------------------------------------------------------
# fast

proc fastBlock(m: var MatchFinder; st: var SeqStore; src: Src; start, stop,
               total: int; mls: static int) =
  let hlog = m.p.hlog
  let window = 1 shl m.p.wlog
  let tbl = cast[ptr UncheckedArray[uint32]](addr m.hash[0])
  let ilimit = stop - 8
  setupStore()
  var ip = start
  var anchor = start
  if ip == 0:
    ip = 1
  while ip < ilimit:
    let h = hashMls(src, ip, mls, hlog)
    let cand = int(tbl[h])
    tbl[h] = uint32(ip)
    var mstart = -1
    var moff = 0
    var mlen = 0
    if int(r1) <= ip + 1 and load32(src, ip + 1) == load32(src, ip + 1 - int(r1)):
      mstart = ip + 1
      moff = int(r1)
      mlen = 4
    elif cand > 0 and ip - cand <= window and load32(src, cand) == load32(src, ip):
      mstart = ip
      moff = ip - cand
      mlen = 4
    if mstart < 0:
      ip += 1 + ((ip - anchor) shr 8)
      continue
    var mp = mstart - moff
    while mstart > anchor and mp > 0 and src[mstart - 1] == src[mp - 1]:
      dec mstart
      dec mp
      inc mlen
    mlen += countMatch(src, mstart + mlen, mp + mlen, stop)
    litCopy(anchor, mstart - anchor)
    emitSeq(sq, ns, r1, r2, r3, mstart - anchor, uint32(moff), mlen)
    ip = mstart + mlen
    anchor = ip
    if ip <= ilimit:
      tbl[hashMls(src, mstart + 2, mls, hlog)] = uint32(mstart + 2)
      tbl[hashMls(src, ip - 2, mls, hlog)] = uint32(ip - 2)
      while ip <= ilimit:
        let o2 = int(r2)
        if o2 > ip or load32(src, ip) != load32(src, ip - o2):
          break
        let rl = countMatch(src, ip + 4, ip + 4 - o2, stop) + 4
        tbl[hashMls(src, ip, mls, hlog)] = uint32(ip)
        emitSeq(sq, ns, r1, r2, r3, 0, uint32(o2), rl)
        ip += rl
        anchor = ip
  finishStore()

# ---------------------------------------------------------------------------
# dfast

proc dfastBlock(m: var MatchFinder; st: var SeqStore; src: Src; start, stop,
                total: int; mls: static int) =
  let hLong = m.p.hlog
  let hShort = m.p.clog
  let window = 1 shl m.p.wlog
  let tl = cast[ptr UncheckedArray[uint32]](addr m.hash2[0])
  let ts = cast[ptr UncheckedArray[uint32]](addr m.hash[0])
  let ilimit = stop - 8
  setupStore()
  var ip = start
  var anchor = start
  if ip == 0:
    ip = 1
  while ip < ilimit:
    let h2 = hashMls(src, ip, 8, hLong)
    let h1 = hashMls(src, ip, mls, hShort)
    let candL = int(tl[h2])
    let candS = int(ts[h1])
    tl[h2] = uint32(ip)
    ts[h1] = uint32(ip)
    var mstart = -1
    var moff = 0
    var mlen = 0
    if int(r1) <= ip + 1 and load32(src, ip + 1) == load32(src, ip + 1 - int(r1)):
      mstart = ip + 1
      moff = int(r1)
      mlen = countMatch(src, ip + 5, ip + 5 - moff, stop) + 4
    elif candL > 0 and ip - candL <= window and
         load64(src, candL) == load64(src, ip):
      mstart = ip
      moff = ip - candL
      mlen = countMatch(src, ip + 8, candL + 8, stop) + 8
    elif candS > 0 and ip - candS <= window and
         load32(src, candS) == load32(src, ip):
      mstart = ip
      moff = ip - candS
      mlen = 4
      # A long match one byte later is usually better.
      let h3 = hashMls(src, ip + 1, 8, hLong)
      let cand3 = int(tl[h3])
      tl[h3] = uint32(ip + 1)
      if cand3 > 0 and ip + 1 - cand3 <= window and
         load64(src, cand3) == load64(src, ip + 1):
        mstart = ip + 1
        moff = ip + 1 - cand3
        mlen = countMatch(src, ip + 9, cand3 + 8, stop) + 8
      else:
        mlen = countMatch(src, ip + 4, candS + 4, stop) + 4
    if mstart < 0:
      ip += 1 + ((ip - anchor) shr 8)
      continue
    var mp = mstart - moff
    while mstart > anchor and mp > 0 and src[mstart - 1] == src[mp - 1]:
      dec mstart
      dec mp
      inc mlen
    litCopy(anchor, mstart - anchor)
    emitSeq(sq, ns, r1, r2, r3, mstart - anchor, uint32(moff), mlen)
    let cur = ip
    ip = mstart + mlen
    anchor = ip
    if ip <= ilimit:
      tl[hashMls(src, cur + 2, 8, hLong)] = uint32(cur + 2)
      ts[hashMls(src, cur + 2, mls, hShort)] = uint32(cur + 2)
      tl[hashMls(src, ip - 2, 8, hLong)] = uint32(ip - 2)
      ts[hashMls(src, ip - 2, mls, hShort)] = uint32(ip - 2)
      while ip <= ilimit:
        let o2 = int(r2)
        if o2 > ip or load32(src, ip) != load32(src, ip - o2):
          break
        let rl = countMatch(src, ip + 4, ip + 4 - o2, stop) + 4
        ts[hashMls(src, ip, mls, hShort)] = uint32(ip)
        tl[hashMls(src, ip, 8, hLong)] = uint32(ip)
        emitSeq(sq, ns, r1, r2, r3, 0, uint32(o2), rl)
        ip += rl
        anchor = ip
  finishStore()

# ---------------------------------------------------------------------------
# greedy / lazy / lazy2 over a hash chain

proc builtinPrefetch(p: pointer; rw: cint = 0; locality: cint = 3)
  {.importc: "__builtin_prefetch", nodecl.}

{.emit: """
#include <string.h>
#if defined(__SSE2__)
#include <emmintrin.h>
#endif
static inline unsigned packit_row_tags16(const unsigned char *p, unsigned tag) {
#if defined(__SSE2__)
  __m128i t = _mm_loadu_si128((const __m128i *)p);
  return (unsigned)_mm_movemask_epi8(_mm_cmpeq_epi8(t, _mm_set1_epi8((char)tag)));
#else
  unsigned long long a, b, x, y, t, u;
  const unsigned long long rep = 0x0101010101010101ULL * (tag & 255u);
  const unsigned long long lo7 = 0x7F7F7F7F7F7F7F7FULL;
  memcpy(&a, p, 8);
  memcpy(&b, p + 8, 8);
  x = a ^ rep;
  y = b ^ rep;
  t = ~(((x & lo7) + lo7) | x | lo7);
  u = ~(((y & lo7) + lo7) | y | lo7);
  return (unsigned)((((t >> 7) * 0x0102040810204080ULL) >> 56) |
                    ((((u >> 7) * 0x0102040810204080ULL) >> 56) << 8));
#endif
}
""".}

proc rowTags16(p: pointer; tag: cuint): cuint
  {.importc: "packit_row_tags16", nodecl.}

proc lazyBlock(m: var MatchFinder; st: var SeqStore; src: Src; start, stop,
               total: int; mls: static int; depth: static int;
               useRow: static bool) =
  let window = 1 shl m.p.wlog
  let hlog = m.p.hlog
  let hashT = cast[ptr UncheckedArray[uint32]](addr m.hash[0])
  let attempts = 1 shl m.p.slog
  var nextUpd = m.nextUpd
  var skipping = false
  var bOff = 0
  let ilimit = stop - 8
  setupStore()
  var ip = start
  var anchor = start
  if ip == 0:
    ip = 1

  when useRow:
    let rowLog = clamp(m.p.slog, 4, 5)
    let rowEntries = 1 shl rowLog
    let rowMask = rowEntries - 1
    let rowBits = hlog - rowLog
    let hbits = rowBits + 8
    let tagT = cast[ptr UncheckedArray[uint8]](addr m.tags[0])
    let rowAttempts = 1 shl min(m.p.slog, rowLog)

    template rowInsert(rel: int; tg: uint32; pos: int) =
      block:
        let trow = cast[ptr UncheckedArray[uint8]](addr tagT[rel])
        var nx = (int(trow[0]) - 1) and rowMask
        if nx == 0:
          nx = rowMask
        trow[0] = uint8(nx)
        trow[nx] = uint8(tg)
        hashT[rel + nx] = uint32(pos)

    template rowPrefetch(hh: int) =
      block:
        let prel = (hh shr 8) shl rowLog
        builtinPrefetch(addr hashT[prel])
        builtinPrefetch(addr tagT[prel])
        if rowLog == 5:
          builtinPrefetch(addr hashT[prel + 16])

    template insertRange(ra, rb: int) =
      block:
        var ri = ra
        let re = rb
        if re - ri > 16:
          var hcache {.noinit.}: array[8, int]
          for kk in 0 ..< 8:
            let hh = hashMls(src, ri + kk, mls, hbits)
            hcache[kk] = hh
            rowPrefetch(hh)
          while ri + 8 < re:
            let hh = hcache[ri and 7]
            let hn = hashMls(src, ri + 8, mls, hbits)
            hcache[ri and 7] = hn
            rowPrefetch(hn)
            rowInsert((hh shr 8) shl rowLog, uint32(hh and 255), ri)
            inc ri
          while ri < re:
            let hh = hcache[ri and 7]
            rowInsert((hh shr 8) shl rowLog, uint32(hh and 255), ri)
            inc ri
        else:
          while ri < re:
            let hh = hashMls(src, ri, mls, hbits)
            rowInsert((hh shr 8) shl rowLog, uint32(hh and 255), ri)
            inc ri

    template hcFind(ipv: int; resLen: var int) =
      block:
        let cur = ipv
        if skipping:
          nextUpd = cur
        else:
          var idx = nextUpd
          if cur - idx > 384:
            insertRange(idx, idx + 96)
            idx = cur - 32
          insertRange(idx, cur)
        when defined(zstdProf):
          inc profT[0]
        let h = hashMls(src, cur, mls, hbits)
        let rel = (h shr 8) shl rowLog
        let tg = uint32(h and 255)
        let trow = cast[ptr UncheckedArray[uint8]](addr tagT[rel])
        let head = int(trow[0]) and rowMask
        var msk = uint32(rowTags16(addr trow[0], cuint(tg)))
        if rowLog == 5:
          msk = msk or (uint32(rowTags16(addr trow[16], cuint(tg))) shl 16)
          msk = (msk shr head) or (msk shl (32 - head))
        else:
          msk = ((msk shr head) or (msk shl (16 - head))) and 0xFFFF'u32
        var cand {.noinit.}: array[32, uint32]
        var nc = 0
        var left = rowAttempts
        while msk != 0'u32 and left > 0:
          let pos = (head + lowBit64(uint64(msk))) and rowMask
          msk = msk and (msk - 1'u32)
          if pos == 0:
            continue
          let mi = hashT[rel + pos]
          builtinPrefetch(addr src[int(mi)])
          cand[nc] = mi
          inc nc
          when defined(zstdProf):
            inc profT[2]
          dec left
        rowInsert(rel, tg, cur)
        nextUpd = cur + 1
        let lowLimit = if cur > window: cur - window else: 1
        var ml = 3
        var k = 0
        while k < nc:
          let mi = int(cand[k])
          if mi < lowLimit:
            break
          if src[mi + ml] == src[cur + ml]:
            when defined(zstdProf):
              inc profT[3]
            let cl = countMatch(src, cur, mi, stop)
            if cl > ml:
              ml = cl
              bOff = cur - mi
              if cur + cl == stop:
                break
          inc k
        resLen = ml
  else:
    let chainT = cast[ptr UncheckedArray[uint32]](addr m.chain[0])
    let chainMask = (1 shl m.p.clog) - 1

    template hcFind(ipv: int; resLen: var int) =
      block:
        let cur = ipv
        var idx = nextUpd
        if skipping and cur - idx > 8:
          idx = cur - 1
        while idx < cur:
          let h = hashMls(src, idx, mls, hlog)
          chainT[idx and chainMask] = hashT[h]
          hashT[h] = uint32(idx)
          inc idx
        nextUpd = cur
        var mi = int(hashT[hashMls(src, cur, mls, hlog)])
        let lowLimit = if cur > window: cur - window else: 1
        let minChain = if cur > chainMask + 1: cur - (chainMask + 1) else: 0
        var ml = 3
        var left = attempts
        while mi >= lowLimit and left > 0:
          if src[mi + ml] == src[cur + ml]:
            let cl = countMatch(src, cur, mi, stop)
            if cl > ml:
              ml = cl
              bOff = cur - mi
              if cur + cl == stop:
                break
          if mi <= minChain:
            break
          mi = int(chainT[mi and chainMask])
          dec left
        resLen = ml
  template obHigh(rep: bool; off: int): int =
    if rep: 0 else: highBit32(uint32(off + 3))

  while ip < ilimit:
    var mlen = 0
    var mrep = true
    var mOff = int(r1)
    var mstart = ip + 1
    var skipSearch = false
    if int(r1) <= ip + 1 and load32(src, ip + 1) == load32(src, ip + 1 - int(r1)):
      mlen = countMatch(src, ip + 5, ip + 5 - int(r1), stop) + 4
      when depth == 0:
        skipSearch = true
    if not skipSearch:
      var l2 = 0
      when useRow:
        if skipping:
          let np = ip + ((ip - anchor) shr 8) + 1
          if np < ilimit:
            rowPrefetch(hashMls(src, np, mls, hbits))
      hcFind(ip, l2)
      if l2 > mlen:
        mlen = l2
        mstart = ip
        mOff = bOff
        mrep = false
      if mlen < 4:
        let step = ((ip - anchor) shr 8) + 1
        ip += step
        skipping = step > 8
        continue
      when depth >= 1:
        while ip < ilimit:
          inc ip
          if int(r1) <= ip and load32(src, ip) == load32(src, ip - int(r1)):
            let mlRep = countMatch(src, ip + 4, ip + 4 - int(r1), stop) + 4
            let gain2 = mlRep * 3
            let gain1 = mlen * 3 - obHigh(mrep, mOff) + 1
            if mlRep >= 4 and gain2 > gain1:
              mlen = mlRep
              mrep = true
              mOff = int(r1)
              mstart = ip
          hcFind(ip, l2)
          var gain2 = l2 * 4 - highBit32(uint32(bOff + 3))
          var gain1 = mlen * 4 - obHigh(mrep, mOff) + 4
          if l2 >= 4 and gain2 > gain1:
            mlen = l2
            mrep = false
            mOff = bOff
            mstart = ip
            continue
          when depth == 2:
            if ip < ilimit:
              inc ip
              if int(r1) <= ip and load32(src, ip) == load32(src, ip - int(r1)):
                let mlRep = countMatch(src, ip + 4, ip + 4 - int(r1), stop) + 4
                let g2 = mlRep * 4
                let g1 = mlen * 4 - obHigh(mrep, mOff) + 1
                if mlRep >= 4 and g2 > g1:
                  mlen = mlRep
                  mrep = true
                  mOff = int(r1)
                  mstart = ip
              hcFind(ip, l2)
              gain2 = l2 * 4 - highBit32(uint32(bOff + 3))
              gain1 = mlen * 4 - obHigh(mrep, mOff) + 7
              if l2 >= 4 and gain2 > gain1:
                mlen = l2
                mrep = false
                mOff = bOff
                mstart = ip
                continue
          break
    if not mrep:
      var mp = mstart - mOff
      while mstart > anchor and mp > 0 and src[mstart - 1] == src[mp - 1]:
        dec mstart
        dec mp
        inc mlen
    litCopy(anchor, mstart - anchor)
    emitSeq(sq, ns, r1, r2, r3, mstart - anchor, uint32(mOff), mlen)
    ip = mstart + mlen
    anchor = ip
    skipping = false
    while ip <= ilimit:
      let o2 = int(r2)
      if o2 > ip or load32(src, ip) != load32(src, ip - o2):
        break
      let rl = countMatch(src, ip + 4, ip + 4 - o2, stop) + 4
      emitSeq(sq, ns, r1, r2, r3, 0, uint32(o2), rl)
      ip += rl
      anchor = ip
  m.nextUpd = nextUpd
  finishStore()

template lazyDispatch(d: static int) {.dirty.} =
  if m.p.wlog > RowMinWindowLog:
    case clamp(m.p.mml, 4, 6)
    of 4: lazyBlock(m, st, src, start, stop, total, 4, d, true)
    of 5: lazyBlock(m, st, src, start, stop, total, 5, d, true)
    else: lazyBlock(m, st, src, start, stop, total, 6, d, true)
  else:
    case clamp(m.p.mml, 4, 6)
    of 4: lazyBlock(m, st, src, start, stop, total, 4, d, false)
    of 5: lazyBlock(m, st, src, start, stop, total, 5, d, false)
    else: lazyBlock(m, st, src, start, stop, total, 6, d, false)

proc findMatches*(m: var MatchFinder; st: var SeqStore; src: Src;
                  start, stop, total: int) =
  ## Fills `st` (literals and sequences) for `src[start ..< stop]`; `total`
  ## is the input length. Earlier bytes of `src` are history for matches.
  case m.p.strat
  of zsFast:
    case m.p.mml
    of 4: fastBlock(m, st, src, start, stop, total, 4)
    of 5: fastBlock(m, st, src, start, stop, total, 5)
    of 6: fastBlock(m, st, src, start, stop, total, 6)
    else: fastBlock(m, st, src, start, stop, total, 7)
  of zsDfast:
    case m.p.mml
    of 4: dfastBlock(m, st, src, start, stop, total, 4)
    of 5: dfastBlock(m, st, src, start, stop, total, 5)
    of 6: dfastBlock(m, st, src, start, stop, total, 6)
    else: dfastBlock(m, st, src, start, stop, total, 7)
  of zsGreedy: lazyDispatch(0)
  of zsLazy: lazyDispatch(1)
  of zsLazy2: lazyDispatch(2)