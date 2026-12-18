## Own Zstandard encoder (levels 1-9): frame and block writer on top of the
## match finders, the literals encoder and the sequences encoder. See
## `ZSTD_PLAN.md`. Whole-buffer API; streaming is a later step.

import ../errors
import ./zstd_common
import ./zstd_seqstore
import ./zstd_huf_enc
import ./zstd_seq_enc
import ./zstd_mf

{.push checks: off.}

type
  Src = ptr UncheckedArray[byte]

  EncState* = object
    mf: MatchFinder
    st: SeqStore
    sq: SeqEncCtx
    lit: LitCtx
    cb: seq[byte]       ## compressed block under construction
    tmp: seq[byte]      ## literals scratch

proc initEncState*(es: var EncState; p: ZParams; blockSize: int) =
  initMf(es.mf, p)
  let bcap = max(blockSize, 64)
  initSeqStore(es.st, bcap)
  initSeqEnc(es.sq, bcap)
  es.cb = newSeq[byte](bcap + 1024)
  es.tmp = newSeq[byte](bcap + 512)

proc rebaseHistory*(es: var EncState; delta: int) =
  ## The caller moved its buffer down by delta bytes: shift every stored
  ## position accordingly.
  rebase(es.mf, delta)

proc compressBound*(n: int): int =
  ## Upper bound of the compressed size of `n` input bytes.
  n + 3 * (n div BlockMax + 1) + 32

proc isRle(src: Src; start, stop: int): bool =
  let b = src[start]
  if src[stop - 1] != b or src[start + ((stop - start) shr 1)] != b:
    return false
  let pat = uint64(b) * 0x0101010101010101'u64
  var i = start
  while i + 8 <= stop:
    if load64(src, i) != pat:
      return false
    i += 8
  while i < stop:
    if src[i] != b:
      return false
    inc i
  true

proc putBlockHeader*(o: Src; op: var int; last: bool; typ, size: int) {.inline.} =
  let v = uint32(size shl 3) or uint32(typ shl 1) or (if last: 1'u32 else: 0'u32)
  o[op] = byte(v and 0xFF)
  o[op + 1] = byte((v shr 8) and 0xFF)
  o[op + 2] = byte((v shr 16) and 0xFF)
  op += 3

proc tryCompressed(es: var EncState; blen, minGain: int): int =
  ## Fills `es.cb` with literals + sequences; size, or -1 when it is not
  ## smaller than the raw block by `minGain`.
  let cap = blen - minGain - 1
  if cap < 8:
    return -1
  let cb = cast[Src](addr es.cb[0])
  when defined(zstdProf):
    let tp0 = rdtsc()
  let lsz = encodeLiterals(cb, es.lit, cast[Src](addr es.st.lits[0]),
                           es.st.nLit, cast[Src](addr es.tmp[0]))
  when defined(zstdProf):
    profT[5] += rdtsc() - tp0
  if lsz + 1 > cap:
    return -1
  when defined(zstdProf):
    let tp1 = rdtsc()
  let ssz = encodeSeqSection(es.sq, cast[Src](addr cb[lsz]), cap - lsz, es.st)
  when defined(zstdProf):
    profT[6] += rdtsc() - tp1
  if ssz < 0 or lsz + ssz > cap:
    return -1
  lsz + ssz

proc encodeBlock*(es: var EncState; src: Src; start, stop, total: int; last: bool;
                 o: Src; op: var int) =
  let blen = stop - start
  if blen == 0:
    putBlockHeader(o, op, last, 0, 0)
    return
  if blen >= 2 and isRle(src, start, stop):
    putBlockHeader(o, op, last, 1, blen)
    o[op] = src[start]
    inc op
    return
  let repSave = es.st.rep
  let litSave = es.lit
  resetBlock(es.st)
  when defined(zstdProf):
    let tp0 = rdtsc()
  findMatches(es.mf, es.st, src, start, stop, total)
  when defined(zstdProf):
    profT[4] += rdtsc() - tp0
    profT[7] += uint64(es.st.n)
  let minGain = (blen shr 6) + 2
  let csz = tryCompressed(es, blen, minGain)
  if csz > 0:
    commitSeqTables(es.sq)
    putBlockHeader(o, op, last, 2, csz)
    copyMem(addr o[op], addr es.cb[0], csz)
    op += csz
  else:
    es.st.rep = repSave
    es.lit = litSave
    putBlockHeader(o, op, last, 0, blen)
    copyMem(addr o[op], addr src[start], blen)
    op += blen

proc putLe*(o: Src; op: var int; v: uint64; n: int) {.inline.} =
  for i in 0 ..< n:
    o[op + i] = byte((v shr (8 * i)) and 0xFF'u64)
  op += n

proc writeFrameHeader(o: Src; op: var int; n, wlog: int; single, checksum: bool) =
  putLe(o, op, uint64(ZstdMagic), 4)
  var flag: int
  var fcsBytes: int
  if single and n < 256:
    flag = 0
    fcsBytes = 1
  elif n < 65536 + 256:
    flag = 1
    fcsBytes = 2
  elif uint64(n) < (1'u64 shl 32):
    flag = 2
    fcsBytes = 4
  else:
    flag = 3
    fcsBytes = 8
  var fhd = (flag shl 6) or (if checksum: 4 else: 0)
  if single:
    fhd = fhd or 0x20
  o[op] = byte(fhd)
  inc op
  if not single:
    o[op] = byte((wlog - 10) shl 3)
    inc op
  let v = if fcsBytes == 2: uint64(n - 256) else: uint64(n)
  putLe(o, op, v, fcsBytes)

proc writeStreamHeader*(o: Src; op: var int; wlog: int; checksum: bool) =
  ## Frame header for a stream of unknown length: window descriptor, no
  ## content size.
  putLe(o, op, uint64(ZstdMagic), 4)
  o[op] = byte(if checksum: 4 else: 0)
  o[op + 1] = byte((wlog - 10) shl 3)
  op += 2

proc zstdCompress*(input: openArray[byte]; level: int = 3;
                   checksum: bool = true): seq[byte] =
  ## One Zstandard frame with the content size recorded. Levels 1-9 are
  ## supported; other values are clamped into that range. Raises
  ## `PackitLimitError` for inputs of 4 GiB or more.
  let n = input.len
  if uint64(n) >= (1'u64 shl 32) - 1'u64:
    raise packitLimit("zstd: input of 4 GiB or more is not supported")
  var p = getParams(level, n)
  let single = n <= (1 shl p.wlog)
  var blockSize = BlockMax
  if single:
    if n < blockSize:
      blockSize = max(n, 1)
  elif (1 shl p.wlog) < blockSize:
    blockSize = 1 shl p.wlog
  var es: EncState
  initEncState(es, p, blockSize)
  result = newSeqUninit[byte](compressBound(n) + 64)
  let o = cast[Src](addr result[0])
  var op = 0
  writeFrameHeader(o, op, n, p.wlog, single, checksum)
  if n == 0:
    putBlockHeader(o, op, true, 0, 0)
  else:
    let src = cast[Src](unsafeAddr input[0])
    var pos = 0
    while pos < n:
      let stop = min(n, pos + blockSize)
      encodeBlock(es, src, pos, stop, n, stop == n, o, op)
      pos = stop
    if checksum:
      var x = initXxh64()
      update(x, src, n)
      putLe(o, op, digest(x) and 0xFFFFFFFF'u64, 4)
  if n == 0 and checksum:
    putLe(o, op, digest(initXxh64()) and 0xFFFFFFFF'u64, 4)
  result.setLen(op)
