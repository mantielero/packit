## Zstandard sequence decoding tables: FSE entries with the value baseline and
## extra-bit count of their symbol baked in, built straight from the
## normalized counts, plus the three predefined tables computed at compile
## time (they are never rebuilt per block).

import ./zstd_common
import ./zstd_fse

{.push checks: off.}

type
  SeqKind* = enum
    skLL, skOF, skML

  SeqEntry* = object
    newState*: uint16
    nbBits*: uint8
    nbAdd*: uint8
    base*: uint32

  SeqTab* = array[FseTableMax, SeqEntry]

proc setBase(e: var SeqEntry; kind: SeqKind; s: int) {.inline.} =
  case kind
  of skLL:
    e.base = LLBase[s]
    e.nbAdd = LLExtra[s]
  of skOF:
    e.base = 1'u32 shl s
    e.nbAdd = uint8(s)
  of skML:
    e.base = MLBase[s]
    e.nbAdd = MLExtra[s]

proc buildSeqTable*(st: var SeqTab; norm: openArray[int16]; symCount, log: int;
                    kind: SeqKind): ZErr =
  if log < 0 or log > FseMaxLog or symCount > NormMax:
    return zeCorrupt
  let size = 1 shl log
  let mask = size - 1
  var next: array[NormMax, uint16]
  var syms: array[FseTableMax, uint8]
  var high = size - 1
  var total = 0
  for s in 0 ..< symCount:
    let c = int(norm[s])
    if c == -1:
      syms[high] = uint8(s)
      dec high
      next[s] = 1
      inc total
    elif c >= 0:
      next[s] = uint16(c)
      total += c
    else:
      return zeCorrupt
  if total != size:
    return zeCorrupt
  let step = (size shr 1) + (size shr 3) + 3
  var pos = 0
  for s in 0 ..< symCount:
    for _ in 0 ..< int(norm[s]):
      syms[pos] = uint8(s)
      pos = (pos + step) and mask
      while pos > high:
        pos = (pos + step) and mask
  if pos != 0:
    return zeCorrupt
  for i in 0 ..< size:
    let s = int(syms[i])
    let ns = int(next[s])
    inc next[s]
    let nb = log - highBit32Ct(uint32(ns))
    st[i].nbBits = uint8(nb)
    st[i].newState = uint16((ns shl nb) - size)
    setBase(st[i], kind, s)
  zeOk

proc buildSeqRle*(st: var SeqTab; sym: uint8; kind: SeqKind) =
  ## Single-symbol table (sequence mode RLE): `log` is 0, no state bits.
  st[0].nbBits = 0
  st[0].newState = 0
  setBase(st[0], kind, int(sym))

func makePredefined(norm: openArray[int16]; log: int; kind: SeqKind): SeqTab =
  discard buildSeqTable(result, norm, norm.len, log, kind)

const
  PredefLL* = makePredefined(LLDefaultNorm, LLDefaultLog, skLL)
  PredefOF* = makePredefined(OFDefaultNorm, OFDefaultLog, skOF)
  PredefML* = makePredefined(MLDefaultNorm, MLDefaultLog, skML)
