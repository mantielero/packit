## XZ encoder tests: roundtrips, checks, streaming, multi-block, filters,
## options validation and optional interoperability with the xz CLI.

import std/[unittest, os, streams, osproc]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
import packit/codecs/xz_input
import packit/codecs/xz_enc
import packit/codecs/xz_dec
import packit/codecs/xz_varint

const DataDir = currentSourcePath().parentDir() / "data/xz"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: openArray[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

proc lzma2Filter(prop: byte = 0'u8): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[prop])

proc filterChain(filters: varargs[XzFilter]): seq[XzFilter] =
  for f in filters:
    result.add f
  result.add lzma2Filter(xzLzma2PropForDict(64'u32 * 1024'u32))

proc bcj(id: XzFilterId; start: uint32 = 0'u32;
         aligned: bool = false): XzFilter =
  if aligned:
    XzFilter(id: id, properties: @[
      byte(start and 0xff'u32), byte((start shr 8) and 0xff'u32),
      byte((start shr 16) and 0xff'u32), byte((start shr 24) and 0xff'u32)])
  else:
    XzFilter(id: id, properties: @[])

proc delta(dist: int): XzFilter =
  XzFilter(id: XzFilterDelta, properties: @[byte(dist - 1)])

proc makePayload(n: int; seed = 11'u32): seq[byte] =
  var state = seed
  proc next(): uint32 =
    state = state xor (state shl 13)
    state = state xor (state shr 17)
    state = state xor (state shl 5)
    state
  result = newSeq[byte](n)
  var i = 0
  while i < n:
    if i > 32 and (next() mod 3'u32) != 0'u32:
      let run = min(int(next() mod 80'u32) + 4, n - i)
      let back = int(next() mod uint32(min(i, 4096))) + 1
      for k in 0 ..< run:
        result[i + k] = result[i + k - back]
      i += run
    else:
      let run = min(int(next() mod 24'u32) + 1, n - i)
      for k in 0 ..< run:
        result[i + k] = byte(32'u32 + (next() mod 64'u32))
      i += run

proc indexRecordCount(stream: seq[byte]): int =
  let footer = xzParseFooter(stream.toOpenArray(stream.len - 12, stream.len - 1))
  let start = stream.len - 12 - int(footer.indexSize)
  var pos = start + 1
  int(decodeXzVarint(stream, pos))

suite "XZ encoder":
  test "roundtrip levels on multiple payload shapes":
    let fixture = readFixture("sample.bin")
    let payloads = @[
      newSeq[byte](0),
      @[byte 7],
      bytes("hello xz! " & "hello xz! "),
      makePayload(3000, 3),
      makePayload(40_000, 9),
      fixture]
    for level in [0, 1, 3, 6, 9]:
      var opts = defaultXzOptions()
      opts.level = level
      for payload in payloads:
        let compressed = xzCompress(payload, opts)
        check compressed.len >= 32
        check compressed[0] == 0xfd'u8
        check xzDecompress(compressed) == payload

  test "every supported check type roundtrips and records the ID":
    let payload = makePayload(8000, 21)
    for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
      var opts = defaultXzOptions()
      opts.level = 1
      opts.check = checkId
      let compressed = xzCompress(payload, opts)
      check compressed[7] == xzCheckIdByte(checkId)
      check xzDecompress(compressed) == payload
      # Corrupting a stored check byte is detected when checks are on.
      if checkId != xcNone:
        var bad = compressed
        let footer = xzParseFooter(
          bad.toOpenArray(bad.len - 12, bad.len - 1))
        let start = bad.len - 12 - int(footer.indexSize)
        bad[start - 1] = bad[start - 1] xor 0x80'u8
        expect PackitChecksumError:
          discard xzDecompress(bad)

  test "writer output is independent of write chunking":
    let payload = makePayload(20_000, 33)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 1000'u64
    opts.check = xcCrc32
    let expected = xzCompress(payload, opts)
    check indexRecordCount(expected) == 20
    for chunk in [1, 7, 333, 999, 1000, 1001, 4096, 65536, payload.len]:
      let ss = newStringStream()
      var w = initXzStreamWriter(ss, opts)
      var pos = 0
      while pos < payload.len:
        let n = min(chunk, payload.len - pos)
        w.write(payload.toOpenArray(pos, pos + n - 1))
        pos += n
      w.finish()
      check bytes(ss.data) == expected

  test "block boundary splitting and exact multiples":
    let payload = makePayload(3000, 44)
    var opts = defaultXzOptions()
    opts.level = 1
    opts.blockSize = 1000'u64
    let exact = xzCompress(payload, opts)
    check indexRecordCount(exact) == 3
    check xzDecompress(exact) == payload

    let plusOne = payload & @[byte 99]
    let more = xzCompress(plusOne, opts)
    check indexRecordCount(more) == 4
    check xzDecompress(more) == plusOne

    opts.blockSize = 1'u64
    let tiny = xzCompress(bytes("abc"), opts)
    check indexRecordCount(tiny) == 3
    check xzDecompress(tiny) == bytes("abc")

  test "stream and sink overloads":
    let payload = makePayload(5000, 55)
    var opts = defaultXzOptions()
    opts.level = 1
    let compressed = xzCompress(payload, opts)
    check xzCompress(newStringStream(asString(payload)), opts) == compressed

    let inStream = newStringStream(asString(payload))
    let outStream = newStringStream()
    check xzCompressToStream(inStream, outStream, opts) == uint64(payload.len)
    check bytes(outStream.data) == compressed

    # Empty stream input.
    let emptyOut = newStringStream()
    check xzCompressToStream(newStringStream(""), emptyOut, opts) == 0'u64
    check xzDecompress(bytes(emptyOut.data)) == newSeq[byte](0)

    let decodedStream = newStringStream()
    check xzDecompressToStream(compressed, decodedStream) ==
      uint64(payload.len)
    check bytes(decodedStream.data) == payload

    let fromStream = newStringStream(asString(compressed))
    let toStream = newStringStream()
    check xzDecompressToStream(fromStream, toStream) == uint64(payload.len)
    check bytes(toStream.data) == payload

    var sinkOut: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        sinkOut.add(chunk)
    check xzDecompressToSink(compressed, sink) ==
      uint64(payload.len)
    check sinkOut == payload

  test "custom Delta and BCJ filter chains roundtrip":
    let payload = readFixture("filters_input.bin")
    let chains = @[
      @[delta(1)],
      @[delta(4)],
      @[delta(16)],
      @[delta(256)],
      @[bcj(XzFilterX86)],
      @[bcj(XzFilterPowerPC)],
      @[bcj(XzFilterIA64)],
      @[bcj(XzFilterARM)],
      @[bcj(XzFilterARMThumb)],
      @[bcj(XzFilterSPARC)],
      @[bcj(XzFilterARM64)],
      @[bcj(XzFilterRISCV)],
      @[bcj(XzFilterX86, 3'u32, true)],
      @[bcj(XzFilterARM64, 16'u32, true)],
      @[bcj(XzFilterRISCV, 8'u32, true)],
      @[bcj(XzFilterX86), delta(4)],
      @[bcj(XzFilterRISCV), delta(8)]]
    for chain in chains:
      var opts = defaultXzOptions()
      opts.level = 1
      opts.filters = filterChain(chain)
      let compressed = xzCompress(payload, opts)
      check xzDecompress(compressed) == payload

  test "large multi-chunk stream preserves LZMA2 state and dictionary":
    var payload: seq[byte] = @[]
    for i in 0 ..< 2000:
      payload.add(bytes("chunked state preservation line " & $i & "\n"))
      if i mod 10 == 0:
        payload.add(makePayload(32, uint32(i + 1)))
    # Force several 64 KiB encoder chunks and dictionary wrap with 64 KiB.
    var opts = defaultXzOptions()
    opts.level = 1
    opts.filters = filterChain()
    let compressed = xzCompress(payload, opts)
    check xzDecompress(compressed) == payload
    check compressed.len < payload.len

    # Also level 0 uses uncompressed LZMA2 chunks.
    var level0 = defaultXzOptions()
    level0.level = 0
    let raw0 = xzCompress(payload.toOpenArray(0, 20_000), level0)
    check xzDecompress(raw0) == payload[0 .. 20_000]

  test "encoder option validation and lifecycle":
    let payload = bytes("options")
    var opts = defaultXzOptions()
    opts.level = 10
    expect PackitFormatError:
      discard xzCompress(payload, opts)
    opts.level = -1
    expect PackitFormatError:
      discard xzCompress(payload, opts)

    opts = defaultXzOptions()
    opts.filters = @[delta(4)]
    expect PackitFormatError:
      discard xzCompress(payload, opts)
    opts.filters = @[lzma2Filter(), delta(4)]
    expect PackitFormatError:
      discard xzCompress(payload, opts)
    opts.filters = @[XzFilter(id: XzFilterId(0x44'u64), properties: @[]),
                     lzma2Filter()]
    expect PackitUnsupportedError:
      discard xzCompress(payload, opts)
    opts.filters = @[XzFilter(id: XzFilterLZMA2, properties: @[0xC0'u8])]
    expect PackitFormatError:
      discard xzCompress(payload, opts)

    opts = defaultXzOptions()
    opts.level = 1
    opts.maxMemoryUsage = 64'u64 * 1024'u64
    expect PackitLimitError:
      discard xzCompress(payload, opts)

    let ss = newStringStream()
    var w = initXzStreamWriter(ss, defaultXzOptions())
    w.write(payload)
    w.finish()
    w.finish()
    expect PackitCodecError:
      w.write(payload)
    check xzDecompress(bytes(ss.data)) == payload

    # Custom dictionary size is reflected in the LZMA2 property.
    opts = defaultXzOptions()
    opts.level = 1
    opts.dictionarySize = 64'u32 * 1024'u32
    let custom = xzCompress(payload, opts)
    let hdrSize = (int(custom[12]) + 1) * 4
    let hdr = xzParseBlockHeader(custom.toOpenArray(12, 12 + hdrSize - 1))
    check xzLzma2DictSize(hdr.filters[^1].properties[0]) == 64'u32 * 1024'u32
    check xzDecompress(custom) == payload

  test "interoperability with xz CLI when available":
    let xzBin = findExe("xz")
    if xzBin.len == 0:
      skip()
    else:
      let payload = readFixture("filters_input.bin")
      let tmp = getTempDir() / ("packit_xz_interop_" & $getCurrentProcessId() & ".xz")
      let outPath = getTempDir() / ("packit_xz_interop_" & $getCurrentProcessId() & ".out")
      defer:
        for p in [tmp, outPath]:
          if fileExists(p):
            removeFile(p)

      var opts = defaultXzOptions()
      opts.level = 1
      opts.check = xcSha256
      writeFile(tmp, asString(xzCompress(payload, opts)))
      let testRes = execCmdEx(quoteShell(xzBin) & " -t " & quoteShell(tmp))
      check testRes.exitCode == 0
      # Redirect decoded binary output to a file: capturing it in memory
      # corrupts non-text bytes through the shell/pipe on Windows.
      let decRes = execCmdEx(quoteShell(xzBin) & " -dc " & quoteShell(tmp) &
        " > " & quoteShell(outPath))
      check decRes.exitCode == 0
      check bytes(readFile(outPath)) == payload

      # Filter chain output must also be accepted by xz.
      opts.filters = filterChain(bcj(XzFilterX86), delta(4))
      writeFile(tmp, asString(xzCompress(payload, opts)))
      let filterRes = execCmdEx(quoteShell(xzBin) & " -dc " & quoteShell(tmp) &
        " > " & quoteShell(outPath))
      check filterRes.exitCode == 0
      check bytes(readFile(outPath)) == payload
