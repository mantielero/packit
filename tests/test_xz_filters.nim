## XZ pre-filter (Delta and BCJ) chunk-boundary and roundtrip tests.

import std/[unittest, os]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_filters

const DataDir = currentSourcePath().parentDir() / "data/xz"

proc readFixture(name: string): seq[byte] =
  let s = readFile(DataDir / name)
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc lzma2Filter(): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[xzLzma2PropForDict(64'u32 * 1024'u32)])

proc applyChunked(filters: openArray[XzFilter]; data: openArray[byte];
                  chunk: int; isEncoder: bool): seq[byte] =
  var chain = initXzFilterChain(filters, isEncoder)
  var pos = 0
  while pos < data.len:
    let n = min(chunk, data.len - pos)
    let part = chain.process(data.toOpenArray(pos, pos + n - 1))
    if part.len > 0:
      result.add(part)
    pos += n
  let tail = chain.finish()
  if tail.len > 0:
    result.add(tail)

proc filterChain(pre: openArray[XzFilter]): seq[XzFilter] =
  for f in pre:
    result.add f
  result.add lzma2Filter()

proc delta(dist: int): XzFilter =
  XzFilter(id: XzFilterDelta, properties: @[byte(dist - 1)])

proc bcj(id: XzFilterId; start: uint32 = 0'u32): XzFilter =
  if start == 0'u32:
    XzFilter(id: id, properties: @[])
  else:
    XzFilter(id: id, properties: @[
      byte(start and 0xff'u32), byte((start shr 8) and 0xff'u32),
      byte((start shr 16) and 0xff'u32), byte((start shr 24) and 0xff'u32)])

suite "XZ filters":
  test "all Delta and BCJ filters roundtrip across chunk boundaries":
    let payload = readFixture("filters_input.bin")
    let filterChains = @[
      @[delta(1)], @[delta(4)], @[delta(16)], @[delta(256)],
      @[bcj(XzFilterX86)], @[bcj(XzFilterPowerPC)], @[bcj(XzFilterIA64)],
      @[bcj(XzFilterARM)], @[bcj(XzFilterARMThumb)],
      @[bcj(XzFilterSPARC)], @[bcj(XzFilterARM64)],
      @[bcj(XzFilterRISCV)],
      @[bcj(XzFilterX86, 3'u32)], @[bcj(XzFilterARM64, 16'u32)],
      @[bcj(XzFilterRISCV, 8'u32)],
      @[bcj(XzFilterX86), delta(4)],
      @[bcj(XzFilterRISCV), delta(8)]]
    for pre in filterChains:
      let full = filterChain(pre)
      let oneShotEncoded = applyChunked(full, payload, payload.len, true)
      let decoded = applyChunked(full, oneShotEncoded, payload.len, false)
      check decoded == payload
      for chunk in [1, 2, 3, 5, 7, 13, 64, 1000, 4096]:
        # Encoding chunking must not change the filtered byte stream.
        check applyChunked(full, payload, chunk, true) == oneShotEncoded
        # Decoding must invert regardless of chunk boundaries.
        check applyChunked(full, oneShotEncoded, chunk, false) == payload

  test "short inputs exercise filter tails at every length":
    let fullPayload = readFixture("filters_input.bin")
    let filterChains = @[
      @[delta(3)], @[bcj(XzFilterX86)], @[bcj(XzFilterPowerPC)],
      @[bcj(XzFilterIA64)], @[bcj(XzFilterARM)],
      @[bcj(XzFilterARMThumb)], @[bcj(XzFilterSPARC)],
      @[bcj(XzFilterARM64)], @[bcj(XzFilterRISCV)],
      @[bcj(XzFilterX86), delta(7)]]
    for n in [0, 1, 2, 3, 4, 5, 7, 15, 16, 17, 31, 33, 100]:
      let data = fullPayload[0 ..< min(n, fullPayload.len)]
      for pre in filterChains:
        let full = filterChain(pre)
        let oneShot = applyChunked(full, data, max(data.len, 1), true)
        check applyChunked(full, data, 1, true) == oneShot
        check applyChunked(full, oneShot, 1, false) == data

  test "empty chain passes bytes through unchanged":
    let payload = readFixture("filters_input.bin")
    let full = filterChain([])
    let encoded = applyChunked(full, payload, 97, true)
    check encoded == payload
    check applyChunked(full, encoded, 13, false) == payload
    check applyChunked(full, newSeq[byte](0), 1, true).len == 0
