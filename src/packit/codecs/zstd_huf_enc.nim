## Zstandard Huffman literals, encoder side: length-limited code
## construction, tree description, stream encoding and the literals section.
## Non-raising.

import ./zstd_common
import ./zstd_fse
import ./zstd_fse_enc

{.push checks: off, raises: [].}

const
  HufWeightLogMax = 6

type
  HufCTable* = object
    maxBits*: int
    lastSym*: int                 ## highest symbol with a code
    enc*: array[HufMaxSyms, uint32]   ## (code shl 8) or length; 0 = unused
    lens*: array[HufMaxSyms, uint8]

  Hist* = array[HufMaxSyms, uint32]

proc histogram*(src: ptr UncheckedArray[byte]; n: int; h: var Hist): int =
  ## Fills `h` and returns the highest symbol seen (-1 when n == 0).
  var a, b, c, d: array[HufMaxSyms, uint32]
  var i = 0
  while i + 4 <= n:
    inc a[src[i]]
    inc b[src[i + 1]]
    inc c[src[i + 2]]
    inc d[src[i + 3]]
    i += 4
  while i < n:
    inc a[src[i]]
    inc i
  result = -1
  for s in 0 ..< HufMaxSyms:
    h[s] = a[s] + b[s] + c[s] + d[s]
    if h[s] != 0'u32:
      result = s

proc shellSort(a: var array[HufMaxSyms, uint32]; n: int) =
  const Gaps = [132, 57, 23, 10, 4, 1]
  for gap in Gaps:
    if gap >= n:
      continue
    for i in gap ..< n:
      let v = a[i]
      var j = i
      while j >= gap and a[j - gap] > v:
        a[j] = a[j - gap]
        j -= gap
      a[j] = v

proc buildHufTable*(ct: var HufCTable; h: Hist; maxSym, maxLog: int): bool =
  ## Optimal prefix code limited to `maxLog` bits (complete: Kraft sum is
  ## exactly 1, as the tree description requires). False for < 2 symbols.
  var keys: array[HufMaxSyms, uint32]
  var n = 0
  for s in 0 .. maxSym:
    if h[s] != 0'u32:
      keys[n] = (h[s] shl 8) or uint32(s)
      inc n
  if n < 2:
    return false
  shellSort(keys, n)
  var L = maxLog
  while (1 shl L) < n:
    inc L
  # Two-queue Huffman construction over the sorted leaves.
  var nodeW: array[HufMaxSyms, uint32]
  var nodePar: array[HufMaxSyms, int16]
  var leafPar: array[HufMaxSyms, int16]
  var li = 0
  var ni = 0
  for k in 0 ..< n - 1:
    var w = 0'u32
    for _ in 0 ..< 2:
      let useLeaf = li < n and (ni >= k or (keys[li] shr 8) <= nodeW[ni])
      if useLeaf:
        w += keys[li] shr 8
        leafPar[li] = int16(k)
        inc li
      else:
        w += nodeW[ni]
        nodePar[ni] = int16(k)
        inc ni
    nodeW[k] = w
  var nodeDepth: array[HufMaxSyms, uint8]
  nodeDepth[n - 2] = 0
  var k = n - 3
  while k >= 0:
    nodeDepth[k] = nodeDepth[nodePar[k]] + 1
    dec k
  var cnt: array[24, int]
  for i in 0 ..< n:
    let d = int(nodeDepth[leafPar[i]]) + 1
    inc cnt[min(d, L)]
  var kraft = 0
  for l in 1 .. L:
    kraft += cnt[l] shl (L - l)
  let target = 1 shl L
  while kraft > target:
    let excess = kraft - target
    var l = L - 1
    while l >= 1 and not (cnt[l] > 0 and (1 shl (L - l - 1)) <= excess):
      dec l
    if l < 1:
      l = L - 1
      while l >= 1 and cnt[l] == 0:
        dec l
    dec cnt[l]
    inc cnt[l + 1]
    kraft -= 1 shl (L - l - 1)
  while kraft < target:
    let slack = target - kraft
    var l = L
    while l >= 2 and not (cnt[l] > 0 and (1 shl (L - l)) <= slack):
      dec l
    dec cnt[l]
    inc cnt[l - 1]
    kraft += 1 shl (L - l)
  # Most frequent symbols (the end of `keys`) get the shortest codes.
  var lens: array[HufMaxSyms, uint8]
  var idx = n - 1
  var maxBits = 0
  for l in 1 .. L:
    for _ in 0 ..< cnt[l]:
      lens[keys[idx] and 0xFF'u32] = uint8(l)
      dec idx
      maxBits = l
  # Canonical codes in the order the decoder assigns table slots: weight
  # ascending (length descending), symbol ascending within a weight.
  var count: array[HufMaxBits + 2, uint32]
  for s in 0 .. maxSym:
    if lens[s] != 0'u8:
      inc count[maxBits + 1 - int(lens[s])]
  var nextCode: array[HufMaxBits + 2, uint32]
  var start = 0'u32
  for wt in 1 .. maxBits:
    nextCode[wt] = start shr (wt - 1)
    start += count[wt] shl (wt - 1)
  ct.maxBits = maxBits
  ct.lastSym = maxSym
  for s in 0 ..< HufMaxSyms:
    ct.enc[s] = 0
    ct.lens[s] = 0
  for s in 0 .. maxSym:
    if lens[s] != 0'u8:
      let wt = maxBits + 1 - int(lens[s])
      ct.enc[s] = (nextCode[wt] shl 8) or uint32(lens[s])
      ct.lens[s] = lens[s]
      inc nextCode[wt]
  true

proc hufPayloadBits*(ct: HufCTable; h: Hist; maxSym: int): int =
  ## Bits to code `h`, or a huge value when a symbol has no code.
  var bits = 0
  for s in 0 .. maxSym:
    if h[s] != 0'u32:
      if ct.lens[s] == 0'u8:
        return high(int) div 2
      bits += int(h[s]) * int(ct.lens[s])
  bits

# ---------------------------------------------------------------------------
# Tree description

proc writeWeightsFse(dst: ptr UncheckedArray[byte]; cap: int;
                     wt: ptr UncheckedArray[byte]; n: int): int =
  ## FSE-compressed weights (two interleaved states); 0 when not applicable.
  var count: array[16, uint32]
  var maxW = 0
  for i in 0 ..< n:
    inc count[wt[i]]
    if int(wt[i]) > maxW:
      maxW = int(wt[i])
  if int(count[maxW]) == n or n < 2:
    return 0
  var maxCount = 0'u32
  for s in 0 .. maxW:
    if count[s] > maxCount:
      maxCount = count[s]
  if maxCount == 1'u32:
    return 0
  let log0 = fseOptimalTableLog(HufWeightLogMax, n, maxW, 2)
  var norm: NormCounts
  let log = fseNormalize(norm, log0, count, n, maxW, false)
  if log <= 0:
    return 0
  var hdr: array[160, byte]
  let hsz = writeNCount(cast[ptr UncheckedArray[byte]](addr hdr[0]), norm,
                        maxW + 1, log)
  if hsz <= 0 or hsz >= cap:
    return 0
  var ct: FseCTable
  buildFseCTable(ct, norm, maxW + 1, log)
  var w: WBits
  var sbuf: array[160, byte]
  initWBits(w, cast[ptr UncheckedArray[byte]](addr sbuf[0]), 120)
  var s1, s2: uint32
  var i = n - 1
  # The last two symbols only initialise the states.
  if (n and 1) == 1:
    fseInitState(ct, s1, int(wt[i]))
    fseInitState(ct, s2, int(wt[i - 1]))
    fseEncode(ct, w, s1, int(wt[i - 2]))
    flush(w)
    i -= 3
  else:
    fseInitState(ct, s2, int(wt[i]))
    fseInitState(ct, s1, int(wt[i - 1]))
    i -= 2
  while i >= 1:
    fseEncode(ct, w, s2, int(wt[i]))
    fseEncode(ct, w, s1, int(wt[i - 1]))
    flush(w)
    i -= 2
  fseFlushState(ct, w, s2)
  fseFlushState(ct, w, s1)
  let sz = close(w)
  if sz < 0 or hsz + sz >= cap:
    return 0
  copyMem(addr dst[0], addr hdr[0], hsz)
  copyMem(addr dst[hsz], addr sbuf[0], sz)
  hsz + sz

proc writeHufTree*(dst: ptr UncheckedArray[byte]; ct: HufCTable): int =
  ## Tree description at `dst` (needs 140 bytes); the byte count.
  var wt: array[HufMaxSyms, byte]
  let nExplicit = ct.lastSym
  for s in 0 ..< nExplicit:
    wt[s] = if ct.lens[s] == 0'u8: 0'u8
            else: byte(ct.maxBits + 1 - int(ct.lens[s]))
  let direct = 1 + ((nExplicit + 1) shr 1)
  var fseSz = 0
  if nExplicit >= 8:
    fseSz = writeWeightsFse(cast[ptr UncheckedArray[byte]](addr dst[1]),
                            min(128, direct), cast[ptr UncheckedArray[byte]](addr wt[0]),
                            nExplicit)
  if fseSz > 0 and (nExplicit > 128 or 1 + fseSz < direct):
    dst[0] = byte(fseSz)
    return 1 + fseSz
  if nExplicit > 128:
    return 0
  dst[0] = byte(127 + nExplicit)
  for i in 0 ..< ((nExplicit + 1) shr 1):
    let hi = wt[2 * i]
    let lo = if 2 * i + 1 < nExplicit: wt[2 * i + 1] else: 0'u8
    dst[1 + i] = (hi shl 4) or lo
  direct

# ---------------------------------------------------------------------------
# Stream encoding

proc encodeStream(w: var WBits; ct: HufCTable; src: ptr UncheckedArray[byte];
                  n: int): int =
  ## One reverse-coded stream; its byte count or -1.
  var i = n
  let head = n and 3
  while i > head:
    let e0 = ct.enc[src[i - 1]]
    let e1 = ct.enc[src[i - 2]]
    let e2 = ct.enc[src[i - 3]]
    let e3 = ct.enc[src[i - 4]]
    addBits(w, uint64(e0 shr 8), int(e0 and 0xFF'u32))
    addBits(w, uint64(e1 shr 8), int(e1 and 0xFF'u32))
    addBits(w, uint64(e2 shr 8), int(e2 and 0xFF'u32))
    addBits(w, uint64(e3 shr 8), int(e3 and 0xFF'u32))
    flush(w)
    i -= 4
  while i > 0:
    let e = ct.enc[src[i - 1]]
    addBits(w, uint64(e shr 8), int(e and 0xFF'u32))
    dec i
  close(w)

proc hufEncode1X*(dst: ptr UncheckedArray[byte]; cap: int; ct: HufCTable;
                  src: ptr UncheckedArray[byte]; n: int): int =
  ## Single stream; byte count or -1 when it does not fit in `cap`.
  var w: WBits
  initWBits(w, dst, cap)
  # Leading bytes past `cap` can be written by `flush`; callers keep slack.
  encodeStream(w, ct, src, n)

proc hufEncode4X*(dst: ptr UncheckedArray[byte]; cap: int; ct: HufCTable;
                  src: ptr UncheckedArray[byte]; n: int): int =
  ## Jump table + four streams; byte count or -1.
  if cap < 16:
    return -1
  let seg = (n + 3) shr 2
  var pos = 6
  var sizes: array[4, int]
  for k in 0 ..< 4:
    let off = k * seg
    let len = if k < 3: seg else: n - 3 * seg
    var w: WBits
    initWBits(w, cast[ptr UncheckedArray[byte]](addr dst[pos]), cap - pos)
    let sz = encodeStream(w, ct, cast[ptr UncheckedArray[byte]](addr src[off]), len)
    if sz < 0:
      return -1
    sizes[k] = sz
    pos += sz
  for k in 0 ..< 3:
    if sizes[k] > 65535:
      return -1
    dst[2 * k] = byte(sizes[k] and 0xFF)
    dst[2 * k + 1] = byte(sizes[k] shr 8)
  pos

# ---------------------------------------------------------------------------
# Literals section

type
  LitCtx* = object
    ## Huffman table the decoder currently holds (for treeless blocks).
    prev*: HufCTable
    prevValid*: bool

proc putRawHeader(dst: ptr UncheckedArray[byte]; typ, n: int): int =
  if n < 32:
    dst[0] = byte(typ or (n shl 3))
    1
  elif n < 4096:
    let v = typ or (1 shl 2) or (n shl 4)
    dst[0] = byte(v and 0xFF)
    dst[1] = byte(v shr 8)
    2
  else:
    let v = typ or (3 shl 2) or (n shl 4)
    dst[0] = byte(v and 0xFF)
    dst[1] = byte((v shr 8) and 0xFF)
    dst[2] = byte(v shr 16)
    3

proc encodeLiterals*(dst: ptr UncheckedArray[byte]; ctx: var LitCtx;
                     src: ptr UncheckedArray[byte]; n: int;
                     tmp: ptr UncheckedArray[byte]): int =
  ## Writes the literals section for `src[0 ..< n]` at `dst` (capacity at
  ## least `n + 16`, plus 16 bytes of slack) and returns its size. `tmp`
  ## is scratch of at least `n + 160` bytes. `ctx` is updated only when a
  ## new tree is actually emitted.
  template raw() =
    let h = putRawHeader(dst, 0, n)
    if n > 0:
      copyMem(addr dst[h], src, n)
    return h + n
  if n < 64:
    raw()
  var hist: Hist
  let maxSym = histogram(src, n, hist)
  var largest = 0'u32
  for s in 0 .. maxSym:
    if hist[s] > largest:
      largest = hist[s]
  if int(largest) == n:
    let h = putRawHeader(dst, 1, n)
    dst[h] = src[0]
    return h + 1
  if int(largest) <= (n shr 7) + 4:
    raw()
  var ct: HufCTable
  let log = fseOptimalTableLog(HufMaxBits, n, maxSym, 1)
  if not buildHufTable(ct, hist, maxSym, log):
    raw()
  var treeBuf: array[144, byte]
  let treeSz = writeHufTree(cast[ptr UncheckedArray[byte]](addr treeBuf[0]), ct)
  let overhead = if n < 256: 0 else: 6 + 3
  var useTree = treeSz > 0
  var estNew = high(int)
  if useTree:
    estNew = treeSz + ((hufPayloadBits(ct, hist, maxSym) + 7) shr 3) + overhead
  var estPrev = high(int)
  if ctx.prevValid:
    let pb = hufPayloadBits(ctx.prev, hist, maxSym)
    if pb < high(int) div 4:
      estPrev = ((pb + 7) shr 3) + overhead
  let treeless = estPrev != high(int) and estPrev <= estNew
  if not treeless and not useTree:
    raw()
  let minGain = (n shr 6) + 2
  if min(estPrev, estNew) >= n - minGain:
    raw()
  let tbl = if treeless: addr ctx.prev else: addr ct
  let single = n < 256
  var hdr: int
  if single:
    hdr = 3
  elif n < 1024:
    hdr = 3
  elif n < 16384:
    hdr = 4
  else:
    hdr = 5
  # Body into scratch, then the header (its size is known up front).
  var bodyLen = 0
  if not treeless:
    copyMem(addr tmp[0], addr treeBuf[0], treeSz)
    bodyLen = treeSz
  let body = cast[ptr UncheckedArray[byte]](addr tmp[bodyLen])
  let room = n + 100 - bodyLen
  let sz =
    if single: hufEncode1X(body, room, tbl[], src, n)
    else: hufEncode4X(body, room, tbl[], src, n)
  if sz < 0:
    raw()
  let comp = bodyLen + sz
  if comp >= n - minGain:
    raw()
  let typ = if treeless: 3 else: 2
  var v: uint64
  if single:
    v = uint64(typ) or (uint64(n) shl 4) or (uint64(comp) shl 14)
  elif hdr == 3:
    v = uint64(typ) or (1'u64 shl 2) or (uint64(n) shl 4) or (uint64(comp) shl 14)
  elif hdr == 4:
    v = uint64(typ) or (2'u64 shl 2) or (uint64(n) shl 4) or (uint64(comp) shl 18)
  else:
    v = uint64(typ) or (3'u64 shl 2) or (uint64(n) shl 4) or (uint64(comp) shl 22)
  for i in 0 ..< hdr:
    dst[i] = byte((v shr (8 * i)) and 0xFF'u64)
  copyMem(addr dst[hdr], addr tmp[0], comp)
  if not treeless:
    ctx.prev = ct
    ctx.prevValid = true
  hdr + comp