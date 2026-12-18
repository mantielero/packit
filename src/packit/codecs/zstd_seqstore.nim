## Zstandard encoder: the per-block sequence store filled by the match
## finders (literals + (literal length, offset code, match length) triples)
## and the repeat-offset bookkeeping that mirrors the decoder exactly.

import ./zstd_common

{.push checks: off, raises: [].}

const
  MinMatch* = 3
  SeqCap* = BlockMax div MinMatch + 8   ## upper bound of sequences per block

proc buildLLCodes(): array[64, uint8] {.compileTime.} =
  for ll in 0 ..< 64:
    var c = 0
    while c + 1 < 25 and int(LLBase[c + 1]) <= ll:
      inc c
    result[ll] = uint8(c)

proc buildMLCodes(): array[128, uint8] {.compileTime.} =
  for m in 0 ..< 128:
    var c = 0
    while c + 1 < 43 and int(MLBase[c + 1]) - 3 <= m:
      inc c
    result[m] = uint8(c)

const
  LLCodeTab = buildLLCodes()
  MLCodeTab = buildMLCodes()

proc llCode*(ll: uint32): int {.inline.} =
  if ll < 64'u32: int(LLCodeTab[ll]) else: highBit32(ll) + 19

proc mlCode*(mlBase: uint32): int {.inline.} =
  ## `mlBase` = match length - 3.
  if mlBase < 128'u32: int(MLCodeTab[mlBase]) else: highBit32(mlBase) + 36

type
  SeqRec* = object
    ll*, ml*, off*: uint32   ## literal length, match length - 3, offBase

  SeqStore* = object
    lits*: seq[byte]       ## literal bytes (BlockMax + slack)
    nLit*: int
    recs*: seq[SeqRec]
    n*: int
    rep*: array[3, uint32]

proc initSeqStore*(s: var SeqStore; blockCap: int = BlockMax) =
  s.lits = newSeq[byte](blockCap + 64)
  s.recs = newSeq[SeqRec](blockCap div MinMatch + 8)
  s.n = 0
  s.nLit = 0
  s.rep = [1'u32, 4'u32, 8'u32]

proc resetBlock*(s: var SeqStore) {.inline.} =
  s.n = 0
  s.nLit = 0

template emitSeq*(sq: ptr UncheckedArray[SeqRec]; ns: var int;
                  r1, r2, r3: var uint32; llen: int; offset: uint32;
                  mlen: int) =
  ## Records one sequence whose literals were already copied. `offset` is
  ## the real distance; it is turned into the repeat-offset code the decoder
  ## interprets identically, and the three repeat registers follow it.
  block:
    let o = offset
    let l = llen
    var code: uint32
    if l > 0:
      if o == r1:
        code = 1
      elif o == r2:
        code = 2
      elif o == r3:
        code = 3
      else:
        code = o + 3
    else:
      if o == r2:
        code = 1
      elif o == r3:
        code = 2
      elif r1 > 1'u32 and o == r1 - 1'u32:
        code = 3
      else:
        code = o + 3
    if code > 3'u32:
      r3 = r2
      r2 = r1
      r1 = o
    else:
      let idx = int(code) - 1 + (if l == 0: 1 else: 0)
      if idx == 1:
        let t = r2
        r2 = r1
        r1 = t
      elif idx == 2:
        let t = r3
        r3 = r2
        r2 = r1
        r1 = t
      elif idx == 3:
        r3 = r2
        r2 = r1
        r1 = r1 - 1'u32
    sq[ns].ll = uint32(l)
    sq[ns].ml = uint32(mlen - MinMatch)
    sq[ns].off = code
    inc ns

proc copyLits*(s: var SeqStore; src: ptr UncheckedArray[byte]; n: int) {.inline.} =
  if n > 0:
    copyMem(addr s.lits[s.nLit], src, n)
    s.nLit += n

proc storeSeq*(s: var SeqStore; ll: int; offset: uint32; mlen: int) {.inline.} =
  emitSeq(cast[ptr UncheckedArray[SeqRec]](addr s.recs[0]), s.n,
          s.rep[0], s.rep[1], s.rep[2], ll, offset, mlen)