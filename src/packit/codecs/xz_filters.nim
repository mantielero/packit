## Stateful XZ pre-filters (Delta and BCJ) over a block's data stream.
##
## XZ stores filters in encoding order with LZMA2 last. On decompression the
## LZMA2 output passes through the remaining filters in reverse order. Each
## filter may buffer a bounded instruction/word tail between chunks.

import ../errors
import ./xz_common
import ./lzma_delta
import ./lzma_bcj

type
  XzFilterState* = object
    kind*: XzFilterId
    delta*: DeltaFilter
    bcj*: BcjFilter

proc initXzFilterState*(filter: XzFilter; isEncoder: bool): XzFilterState =
  validateXzFilterProps(filter)
  result.kind = filter.id
  if uint64(filter.id) == uint64(XzFilterDelta):
    result.delta = initDeltaFilter(xzDeltaDistance(filter), isEncoder)
  elif xzFilterIsBCJ(filter.id):
    result.bcj = initBcjFilter(filter.id, filter.properties, isEncoder)
  else:
    raise packitUnsupported("Unsupported XZ filter: " & xzFilterName(filter.id))

proc process*(f: var XzFilterState; data: openArray[byte]): seq[byte] =
  if data.len == 0:
    return @[]
  if uint64(f.kind) == uint64(XzFilterDelta):
    f.delta.processDelta(data)
  elif xzFilterIsBCJ(f.kind):
    f.bcj.process(data)
  else:
    raise packitUnsupported("Unsupported XZ filter: " & xzFilterName(f.kind))

proc finish*(f: var XzFilterState): seq[byte] =
  if uint64(f.kind) == uint64(XzFilterDelta):
    @[]
  elif xzFilterIsBCJ(f.kind):
    f.bcj.finish()
  else:
    @[]

type
  XzFilterChain* = object
    ## Filters in application order (closest to LZMA2 first).
    states*: seq[XzFilterState]

proc initXzFilterChain*(filters: openArray[XzFilter]; isEncoder: bool): XzFilterChain =
  ## Build the post-LZMA2 chain from a validated block filter list.
  ## The last filter must be LZMA2 and is not included in the chain.
  if filters.len == 0:
    raise packitFormat("XZ block has no filters")
  let last = filters.len - 1
  if uint64(filters[last].id) != uint64(XzFilterLZMA2):
    raise packitFormat("The last XZ filter must be LZMA2")
  result.states = newSeq[XzFilterState](last)
  # Filters before LZMA2 are stored filter[0]..filter[last-1] in encoding
  # order. Encoding applies them in that order; decoding applies them in
  # reverse order (starting from the one closest to LZMA2).
  for i in 0 ..< last:
    let fi = if isEncoder: i else: last - 1 - i
    result.states[i] = initXzFilterState(filters[fi], isEncoder)

proc process*(chain: var XzFilterChain; data: openArray[byte]): seq[byte] =
  if chain.states.len == 0:
    if data.len == 0:
      return @[]
    result = newSeq[byte](data.len)
    if data.len > 0:
      copyMem(addr result[0], unsafeAddr data[0], data.len)
    return
  var cur = newSeq[byte](data.len)
  if data.len > 0:
    copyMem(addr cur[0], unsafeAddr data[0], data.len)
  for i in 0 ..< chain.states.len:
    cur = chain.states[i].process(cur)
    if cur.len == 0:
      return @[]
  result = cur

proc finish*(chain: var XzFilterChain): seq[byte] =
  ## Flush buffered tails through the remaining filters in order.
  if chain.states.len == 0:
    return @[]
  for i in 0 ..< chain.states.len:
    var cur = chain.states[i].finish()
    if cur.len == 0:
      continue
    for j in i + 1 ..< chain.states.len:
      cur = chain.states[j].process(cur)
      if cur.len == 0:
        break
    if cur.len > 0:
      result.add(cur)
