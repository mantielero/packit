## Zstandard encoder: the sequences section (table mode selection among
## predefined / RLE / FSE-compressed / repeat, table descriptions and the
## interleaved reverse bit stream). Non-raising.

import ./zstd_common
import ./zstd_fse
import ./zstd_fse_enc
import ./zstd_seqstore

{.push checks: off, raises: [].}

const
  MaxSymK = [MaxLLCode, MaxOFCode, MaxMLCode]
  MaxLogK = [LLMaxLog, OFMaxLog, MLMaxLog]
  DefLogK = [LLDefaultLog, OFDefaultLog, MLDefaultLog]
  ModeShift = [6, 4, 2]
  Huge = 1.0e18

type
  SeqEncCtx* = object
    ## Kind index: 0 literal length, 1 offset, 2 match length.
    llc, ofc, mlc: seq[uint8]
    predCT, newCT, prevCT: array[3, FseCTable]
    prevValid: array[3, bool]
    prevNorm, pendNorm: array[3, NormCounts]
    prevSyms, pendSyms: array[3, int]
    prevLog, pendLog: array[3, int]
    pendMode: array[3, int]       ## -1: untouched by the pending block
    pendHdr: array[3, array[128, byte]]
    pendHdrSz: array[3, int]

proc defaultNormLen(k: int): int =
  case k
  of 0: LLDefaultNorm.len
  of 1: OFDefaultNorm.len
  else: MLDefaultNorm.len

proc defaultCost(k: int; count: array[64, uint32]; maxSym: int): float =
  case k
  of 0: fseCostBits(LLDefaultNorm, LLDefaultLog, count, maxSym)
  of 1: fseCostBits(OFDefaultNorm, OFDefaultLog, count, maxSym)
  else: fseCostBits(MLDefaultNorm, MLDefaultLog, count, maxSym)

proc initSeqEnc*(c: var SeqEncCtx; blockCap: int = BlockMax) =
  let cap = blockCap div MinMatch + 8
  c.llc = newSeq[uint8](cap)
  c.ofc = newSeq[uint8](cap)
  c.mlc = newSeq[uint8](cap)
  buildFseCTable(c.predCT[0], LLDefaultNorm, LLDefaultNorm.len, LLDefaultLog)
  buildFseCTable(c.predCT[1], OFDefaultNorm, OFDefaultNorm.len, OFDefaultLog)
  buildFseCTable(c.predCT[2], MLDefaultNorm, MLDefaultNorm.len, MLDefaultLog)
  for k in 0 ..< 3:
    c.prevValid[k] = false
    c.pendMode[k] = -1

proc chooseTable(c: var SeqEncCtx; k: int; count: array[64, uint32];
                 maxSym, nbSeq: int): int =
  ## Mode 0..3 for kind `k`, or -1 when no table can code the symbols.
  var most = 0'u32
  for s in 0 .. maxSym:
    if count[s] > most:
      most = count[s]
  if int(most) == nbSeq:
    buildFseCTableRle(c.newCT[k], maxSym)
    c.pendHdr[k][0] = byte(maxSym)
    c.pendHdrSz[k] = 1
    return 1
  let basicCost = defaultCost(k, count, maxSym)
  var repCost = Huge
  if c.prevValid[k]:
    repCost = fseCostBits(c.prevNorm[k], c.prevLog[k], count, maxSym)
  var newCost = Huge
  let log0 = fseOptimalTableLog(MaxLogK[k], nbSeq, maxSym, 2)
  var norm: NormCounts
  let lg = fseNormalize(norm, log0, count, nbSeq, maxSym, nbSeq >= 2048)
  if lg > 0:
    let nh = writeNCount(cast[ptr UncheckedArray[byte]](addr c.pendHdr[k][0]),
                         norm, maxSym + 1, lg)
    if nh > 0:
      c.pendHdrSz[k] = nh
      newCost = float(nh * 8) + fseCostBits(norm, lg, count, maxSym)
  if repCost >= Huge and basicCost >= Huge and newCost >= Huge:
    return -1
  if repCost <= basicCost and repCost <= newCost:
    return 3
  if basicCost <= newCost:
    return 0
  buildFseCTable(c.newCT[k], norm, maxSym + 1, lg)
  c.pendNorm[k] = norm
  c.pendSyms[k] = maxSym + 1
  c.pendLog[k] = lg
  2

proc commitSeqTables*(c: var SeqEncCtx) =
  ## Call once the block that `encodeSeqSection` described was emitted.
  for k in 0 ..< 3:
    case c.pendMode[k]
    of 2:
      c.prevCT[k] = c.newCT[k]
      c.prevNorm[k] = c.pendNorm[k]
      c.prevSyms[k] = c.pendSyms[k]
      c.prevLog[k] = c.pendLog[k]
      c.prevValid[k] = true
    of 0, 1:
      c.prevValid[k] = false
    else:
      discard
    c.pendMode[k] = -1

proc encodeSeqSection*(c: var SeqEncCtx; dst: ptr UncheckedArray[byte];
                       cap: int; st: SeqStore): int =
  ## Writes the sequences section; bytes written or -1 when it does not fit
  ## in `cap` (storage needs 40 bytes of slack past `cap`). Pending table
  ## state is applied by `commitSeqTables`.
  let n = st.n
  for k in 0 ..< 3:
    c.pendMode[k] = -1
  var o = 0
  if n < 128:
    dst[0] = byte(n)
    o = 1
  elif n < 0x7F00:
    dst[0] = byte((n shr 8) + 128)
    dst[1] = byte(n and 255)
    o = 2
  else:
    dst[0] = 255
    let v = n - 0x7F00
    dst[1] = byte(v and 255)
    dst[2] = byte(v shr 8)
    o = 3
  if n == 0:
    return o
  var cnt: array[3, array[64, uint32]]
  var maxSym: array[3, int]
  let llc = cast[ptr UncheckedArray[uint8]](addr c.llc[0])
  let ofc = cast[ptr UncheckedArray[uint8]](addr c.ofc[0])
  let mlc = cast[ptr UncheckedArray[uint8]](addr c.mlc[0])
  for i in 0 ..< n:
    let a = llCode(st.recs[i].ll)
    let b = highBit32(st.recs[i].off)
    let m = mlCode(st.recs[i].ml)
    llc[i] = uint8(a)
    ofc[i] = uint8(b)
    mlc[i] = uint8(m)
    inc cnt[0][a]
    inc cnt[1][b]
    inc cnt[2][m]
  for k in 0 ..< 3:
    var ms = 0
    for s in 0 ..< 64:
      if cnt[k][s] != 0'u32:
        ms = s
    maxSym[k] = ms
  var modes: array[3, int]
  for k in 0 ..< 3:
    modes[k] = chooseTable(c, k, cnt[k], maxSym[k], n)
    if modes[k] < 0:
      return -1
    c.pendMode[k] = modes[k]
  dst[o] = byte((modes[0] shl 6) or (modes[1] shl 4) or (modes[2] shl 2))
  inc o
  var lastNCount = 0
  for k in 0 ..< 3:
    if modes[k] == 1 or modes[k] == 2:
      for i in 0 ..< c.pendHdrSz[k]:
        dst[o + i] = c.pendHdr[k][i]
      o += c.pendHdrSz[k]
      if modes[k] == 2:
        lastNCount = c.pendHdrSz[k]
  var ct: array[3, ptr FseCTable]
  for k in 0 ..< 3:
    ct[k] = case modes[k]
      of 0: addr c.predCT[k]
      of 3: addr c.prevCT[k]
      else: addr c.newCT[k]
  var w: WBits
  initWBits(w, cast[ptr UncheckedArray[byte]](addr dst[o]), cap - o)
  var stLL, stOF, stML: uint32
  let last = n - 1
  fseInitState(ct[2][], stML, int(mlc[last]))
  fseInitState(ct[1][], stOF, int(ofc[last]))
  fseInitState(ct[0][], stLL, int(llc[last]))
  addBits(w, uint64(st.recs[last].ll), int(LLExtra[llc[last]]))
  addBits(w, uint64(st.recs[last].ml), int(MLExtra[mlc[last]]))
  flush(w)
  addBits(w, uint64(st.recs[last].off), int(ofc[last]))
  flush(w)
  var i = n - 2
  while i >= 0:
    let lc = int(llc[i])
    let mc = int(mlc[i])
    let oc = int(ofc[i])
    fseEncode(ct[1][], w, stOF, oc)
    fseEncode(ct[2][], w, stML, mc)
    fseEncode(ct[0][], w, stLL, lc)
    let llb = int(LLExtra[lc])
    let mlb = int(MLExtra[mc])
    let tot = llb + mlb + oc
    if tot > 28:
      flush(w)
    addBits(w, uint64(st.recs[i].ll), llb)
    addBits(w, uint64(st.recs[i].ml), mlb)
    if tot > 56:
      flush(w)
    addBits(w, uint64(st.recs[i].off), oc)
    flush(w)
    if w.pos > w.cap:
      return -1
    dec i
  fseFlushState(ct[2][], w, stML)
  fseFlushState(ct[1][], w, stOF)
  fseFlushState(ct[0][], w, stLL)
  let sz = close(w)
  if sz < 0:
    return -1
  if lastNCount > 0 and lastNCount + sz < 4:
    return -1
  o + sz
