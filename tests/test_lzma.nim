## Standalone LZMA_Alone (`.lzma`) tests: header parsing, known and unknown
## sizes, streaming/sink APIs, xz CLI fixtures/interop, limits, and hostile
## inputs (truncation, trailing data, mutation and junk).

import std/[unittest, os, streams, osproc]
import packit
import packit/codecs/lzma_alone

const DataDir = currentSourcePath().parentDir() / "data/lzma"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: openArray[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

proc tempPath(name: string): string =
  getTempDir() / ("packit_lzma_" & $getCurrentProcessId() & "_" & name)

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

suite "LZMA standalone container":
  test "header helpers parse and encode":
    let props = LzmaProperties(lc: 3'u8, lp: 0'u8, pb: 2'u8,
                               dictionarySize: 8'u32 * 1024 * 1024)
    let unknownHdr = encodeLzmaAloneHeader(props, LzmaAloneUnknownSize)
    let parsedUnknown = parseLzmaAloneHeader(unknownHdr)
    check parsedUnknown.props.lc == 3'u8
    check parsedUnknown.props.lp == 0'u8
    check parsedUnknown.props.pb == 2'u8
    check parsedUnknown.props.dictionarySize == 8'u32 * 1024 * 1024
    check not parsedUnknown.sizeKnown
    check parsedUnknown.uncompressedSize == LzmaAloneUnknownSize

    let knownHdr = encodeLzmaAloneHeader(props, 12345'u64)
    let parsedKnown = parseLzmaAloneHeader(knownHdr)
    check parsedKnown.sizeKnown
    check parsedKnown.uncompressedSize == 12345'u64
    check knownHdr[0] == 0x5D'u8
    check knownHdr[1] == 0'u8 and knownHdr[2] == 0'u8 and
      knownHdr[3] == 0x80'u8 and knownHdr[4] == 0'u8

    expect PackitFormatError:
      discard parseLzmaAloneHeader(newSeq[byte](12))
    var bad = knownHdr
    bad[0] = 225'u8
    expect PackitFormatError:
      discard parseLzmaAloneHeader(bad)
    bad = knownHdr
    for i in 1 .. 4:
      bad[i] = 0'u8
    expect PackitFormatError:
      discard parseLzmaAloneHeader(bad)

    expect PackitFormatError:
      discard encodeLzmaAloneHeader(
        LzmaProperties(lc: 3'u8, lp: 2'u8, pb: 2'u8,
                       dictionarySize: 4096'u32), 0'u64)
    expect PackitFormatError:
      discard encodeLzmaAloneHeader(
        LzmaProperties(lc: 3'u8, lp: 0'u8, pb: 2'u8,
                       dictionarySize: 0'u32), 0'u64)

  test "roundtrip levels on multiple payload shapes":
    let payloads = @[
      newSeq[byte](0),
      @[byte 7],
      bytes("hello lzma! hello lzma! hello lzma!"),
      makePayload(3000, 3),
      makePayload(20_000, 9)]
    for level in [0, 1, 3, 6, 9]:
      var opts = defaultLzmaOptions()
      opts.level = level
      for payload in payloads:
        let compressed = lzmaCompress(payload, opts)
        check compressed.len >= 13
        let hdr = parseLzmaAloneHeader(compressed)
        check not hdr.sizeKnown
        check hdr.uncompressedSize == LzmaAloneUnknownSize
        check hdr.props.lc == 3'u8
        check hdr.props.lp == 0'u8
        check hdr.props.pb == 2'u8
        check hdr.props.dictionarySize == lzmaDefaultDictionarySize(level)
        check lzmaDecompress(compressed) == payload
        check lzmaDecompress(newStringStream(asString(compressed))) == payload

  test "multi-chunk streaming preserves model, dictionary and range coder":
    # Larger than two 64 KiB writer staging chunks and larger than the
    # dictionary so matches cross chunk boundaries and dictionary wrap-around.
    let payload = makePayload(170_000, 123)
    for level in [0, 1, 6]:
      var opts = defaultLzmaOptions()
      opts.level = level
      opts.dictionarySize = 65_536'u32
      let compressed = lzmaCompress(payload, opts)
      let hdr = parseLzmaAloneHeader(compressed)
      check hdr.props.dictionarySize == 65_536'u32
      check lzmaDecompress(compressed) == payload

      let inStream = newStringStream(asString(payload))
      let outStream = newStringStream()
      check lzmaCompressToStream(inStream, outStream, opts) ==
        uint64(payload.len)
      check bytes(outStream.data) == compressed

      var knownOpts = opts
      knownOpts.uncompressedSize = uint64(payload.len)
      let known = lzmaCompress(payload, knownOpts)
      check parseLzmaAloneHeader(known).sizeKnown
      check lzmaDecompress(known) == payload

  test "fixtures generated by xz CLI decode with all APIs":
    let expected = readFixture("sample.bin")
    check expected.len == 77_264
    let cases = [
      ("sample_unknown.lzma", 3'u8, 0'u8, 2'u8, 8'u32 * 1024 * 1024),
      ("sample_lc4.lzma", 4'u8, 0'u8, 0'u8, 8'u32 * 1024 * 1024),
      ("sample_dict64k.lzma", 3'u8, 0'u8, 2'u8, 65_536'u32)]
    for (name, lc, lp, pb, dictSize) in cases:
      let data = readFixture(name)
      let hdr = parseLzmaAloneHeader(data)
      check hdr.props.lc == lc
      check hdr.props.lp == lp
      check hdr.props.pb == pb
      check hdr.props.dictionarySize == dictSize
      check not hdr.sizeKnown
      check lzmaDecompress(data) == expected
      check lzmaDecompress(newStringStream(asString(data))) == expected

      var sinkOut: seq[byte] = @[]
      let sink: DataSink = proc(chunk: openArray[byte]) =
        if chunk.len > 0:
          sinkOut.add(chunk)
      check lzmaDecompressToSink(data, sink) == uint64(expected.len)
      check sinkOut == expected

      var sinkOut2: seq[byte] = @[]
      let sink2: DataSink = proc(chunk: openArray[byte]) =
        if chunk.len > 0:
          sinkOut2.add(chunk)
      check lzmaDecompressToSink(newStringStream(asString(data)), sink2) ==
        uint64(expected.len)
      check sinkOut2 == expected

      let outStream = newStringStream()
      check lzmaDecompressToStream(data, outStream) == uint64(expected.len)
      check bytes(outStream.data) == expected

  test "known-size headers, end markers and writer chunking":
    let payload = makePayload(5000, 33)
    for level in [0, 1, 6]:
      var opts = defaultLzmaOptions()
      opts.level = level
      let unknown = lzmaCompress(payload, opts)
      check not parseLzmaAloneHeader(unknown).sizeKnown

      var knownOpts = opts
      knownOpts.uncompressedSize = uint64(payload.len)
      let known = lzmaCompress(payload, knownOpts)
      let hdr = parseLzmaAloneHeader(known)
      check hdr.sizeKnown
      check hdr.uncompressedSize == uint64(payload.len)
      check lzmaDecompress(known) == payload
      check known.len <= unknown.len

      # Empty known-size stream.
      var emptyOpts = opts
      emptyOpts.uncompressedSize = 0'u64
      let emptyKnown = lzmaCompress([], emptyOpts)
      check parseLzmaAloneHeader(emptyKnown).sizeKnown
      check parseLzmaAloneHeader(emptyKnown).uncompressedSize == 0'u64
      check lzmaDecompress(emptyKnown).len == 0

      # Writer output is independent of write chunk sizes (64 KiB staging).
      for chunk in [1, 7, 333, 4096, 65_536, payload.len]:
        let ss = newStringStream()
        var w = initLzmaStreamWriter(ss, opts)
        var pos = 0
        while pos < payload.len:
          let n = min(chunk, payload.len - pos)
          w.write(payload.toOpenArray(pos, pos + n - 1))
          pos += n
        w.finish()
        w.finish()
        check bytes(ss.data) == unknown
        expect PackitCodecError:
          w.write(payload)

        let ss2 = newStringStream()
        var wk = initLzmaStreamWriter(ss2, knownOpts)
        pos = 0
        while pos < payload.len:
          let n = min(chunk, payload.len - pos)
          wk.write(payload.toOpenArray(pos, pos + n - 1))
          pos += n
        wk.finish()
        check bytes(ss2.data) == known

      # Declared-size mismatches are rejected.
      var wrong = opts
      wrong.uncompressedSize = uint64(payload.len + 1)
      expect PackitFormatError:
        discard lzmaCompress(payload, wrong)
      wrong.uncompressedSize = uint64(payload.len - 1)
      expect PackitFormatError:
        discard lzmaCompress(payload, wrong)
      let shortOut = newStringStream()
      var sw = initLzmaStreamWriter(shortOut, knownOpts)
      sw.write(payload.toOpenArray(0, 99))
      expect PackitFormatError:
        sw.finish()
      let shortOut2 = newStringStream()
      var sw2 = initLzmaStreamWriter(shortOut2, knownOpts)
      expect PackitFormatError:
        sw2.write(payload & @[byte 1])

  test "stream and sink overloads":
    let payload = makePayload(7000, 55)
    var opts = defaultLzmaOptions()
    opts.level = 1
    let compressed = lzmaCompress(payload, opts)
    check lzmaCompress(newStringStream(asString(payload)), opts) == compressed

    let inStream = newStringStream(asString(payload))
    let outStream = newStringStream()
    check lzmaCompressToStream(inStream, outStream, opts) ==
      uint64(payload.len)
    check bytes(outStream.data) == compressed

    let emptyOut = newStringStream()
    check lzmaCompressToStream(newStringStream(""), emptyOut, opts) == 0'u64
    check lzmaDecompress(bytes(emptyOut.data)) == newSeq[byte](0)

    let decodedStream = newStringStream()
    check lzmaDecompressToStream(compressed, decodedStream) ==
      uint64(payload.len)
    check bytes(decodedStream.data) == payload

    let fromStream = newStringStream(asString(compressed))
    let toStream = newStringStream()
    check lzmaDecompressToStream(fromStream, toStream) ==
      uint64(payload.len)
    check bytes(toStream.data) == payload

    var sinkOut: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        sinkOut.add(chunk)
    check lzmaDecompressToSink(compressed, sink) == uint64(payload.len)
    check sinkOut == payload

  test "interoperability with xz CLI when available":
    let xzBin = findExe("xz")
    if xzBin.len == 0:
      skip()
    else:
      let payload = readFixture("sample.bin")
      let tmp = tempPath("interop.lzma")
      let rawPath = tempPath("interop.bin")
      # xz -d writes the input name without the .lzma suffix.
      let outPath = tempPath("interop")
      let genOut = rawPath & ".lzma"
      defer:
        for p in [tmp, rawPath, outPath, genOut]:
          if fileExists(p):
            removeFile(p)
      writeFile(rawPath, asString(payload))

      var opts = defaultLzmaOptions()
      opts.level = 1
      for known in [false, true]:
        opts.uncompressedSize =
          if known: uint64(payload.len) else: LzmaAloneUnknownSize
        writeFile(tmp, asString(lzmaCompress(payload, opts)))
        let res = execCmdEx(quoteShell(xzBin) &
          " --format=lzma -d -k -f " & quoteShell(tmp))
        check res.exitCode == 0
        check bytes(readFile(outPath)) == payload

      # xz-generated stream with non-default properties decodes too.
      let gen = execCmdEx(quoteShell(xzBin) &
        " --format=lzma --lzma1=lc=2,lp=2,pb=1 -k -f " & quoteShell(rawPath))
      check gen.exitCode == 0
      let generated = bytes(readFile(genOut))
      let hdr = parseLzmaAloneHeader(generated)
      check hdr.props.lc == 2'u8
      check hdr.props.lp == 2'u8
      check hdr.props.pb == 1'u8
      check lzmaDecompress(generated) == payload

  test "limits and option validation":
    let expected = readFixture("sample.bin")
    let data = readFixture("sample_unknown.lzma")

    var opts = defaultLzmaDecodeOptions()
    opts.maxDecompressedSize = uint64(expected.len)
    check lzmaDecompress(data, opts) == expected
    opts.maxDecompressedSize = uint64(expected.len - 1)
    expect PackitLimitError:
      discard lzmaDecompress(data, opts)
    opts.maxDecompressedSize = 100'u64
    expect PackitLimitError:
      discard lzmaDecompress(data, opts)

    # Known-size headers are rejected before decoding when over the limit.
    var knownOpts = defaultLzmaOptions()
    knownOpts.level = 1
    knownOpts.uncompressedSize = uint64(expected.len)
    let known = lzmaCompress(expected, knownOpts)
    var decOpts = defaultLzmaDecodeOptions()
    decOpts.maxDecompressedSize = uint64(expected.len - 1)
    expect PackitLimitError:
      discard lzmaDecompress(known, decOpts)

    decOpts = defaultLzmaDecodeOptions()
    decOpts.maxCompressionRatio = 20.0
    check lzmaDecompress(data, decOpts) == expected
    decOpts.maxCompressionRatio = 5.0
    expect PackitLimitError:
      discard lzmaDecompress(data, decOpts)

    decOpts = defaultLzmaDecodeOptions()
    decOpts.maxMemoryUsage = 1024'u64 * 1024'u64 # fixture uses 8 MiB dict
    expect PackitLimitError:
      discard lzmaDecompress(data, decOpts)
    decOpts.maxMemoryUsage = 2'u64 * 1024'u64 * 1024'u64
    check lzmaDecompress(known, decOpts) == expected

    # Header with an enormous dictionary is rejected before allocation.
    var hugeDict = data
    for i in 1 .. 4:
      hugeDict[i] = 0xFF'u8
    expect PackitLimitError:
      discard lzmaDecompress(hugeDict)

    var enc = defaultLzmaOptions()
    enc.level = 10
    expect PackitFormatError:
      discard lzmaCompress(bytes("x"), enc)
    enc.level = -1
    expect PackitFormatError:
      discard lzmaCompress(bytes("x"), enc)
    enc = defaultLzmaOptions()
    enc.lc = 3
    enc.lp = 2
    expect PackitFormatError:
      discard lzmaCompress(bytes("x"), enc)
    enc = defaultLzmaOptions()
    enc.dictionarySize = 1000'u32
    expect PackitFormatError:
      discard lzmaCompress(bytes("x"), enc)
    enc = defaultLzmaOptions()
    enc.dictionarySize = 0x8000_0000'u32
    expect PackitFormatError:
      discard lzmaCompress(bytes("x"), enc)
    enc = defaultLzmaOptions()
    enc.level = 1
    enc.maxMemoryUsage = 64'u64 * 1024'u64
    expect PackitLimitError:
      discard lzmaCompress(bytes("x"), enc)

    let nilInput = Stream(nil)
    let nilOutput = Stream(nil)
    expect PackitIOError:
      discard lzmaCompress(nilInput)
    expect PackitIOError:
      discard lzmaCompressToStream(nilInput, newStringStream())
    expect PackitIOError:
      discard lzmaCompressToStream(newStringStream(), nilOutput)
    expect PackitIOError:
      discard lzmaDecompress(nilInput)
    var unusedOut: seq[byte] = @[]
    let unusedSink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        unusedOut.add(chunk)
    expect PackitIOError:
      discard lzmaDecompressToSink(nilInput, unusedSink)
    expect PackitIOError:
      discard lzmaDecompressToStream(data, nilOutput)

  test "truncation and malformed inputs fail cleanly":
    var payload: seq[byte] = @[]
    for i in 0 ..< 300:
      payload.add(byte((i * 29 + 7) mod 256))
    for i in 0 ..< 40:
      payload.add(byte('A'))
    let valid = lzmaCompress(payload)
    check lzmaDecompress(valid) == payload
    for cut in 0 ..< valid.len:
      expect PackitFormatError:
        discard lzmaDecompress(valid.toOpenArray(0, cut - 1))
    let fixture = readFixture("sample_unknown.lzma")
    for cut in 0 ..< 12:
      expect PackitFormatError:
        discard lzmaDecompress(fixture.toOpenArray(0, cut))

    # Trailing data after a complete stream is rejected.
    expect PackitFormatError:
      discard lzmaDecompress(valid & @[0'u8])
    expect PackitFormatError:
      discard lzmaDecompress(valid & bytes("JUNK"))
    var knownOpts = defaultLzmaOptions()
    knownOpts.level = 1
    knownOpts.uncompressedSize = uint64(payload.len)
    let known = lzmaCompress(payload, knownOpts)
    expect PackitFormatError:
      discard lzmaDecompress(known & @[0'u8, 0'u8])

    # An unknown-size/end-marker stream relabeled as known-size leaves trailing
    # end-marker bytes after the declared output.
    var relabeled = valid
    for i in 0 ..< 8:
      relabeled[5 + i] = byte((uint64(payload.len) shr (8 * i)) and 0xFF'u64)
    expect PackitFormatError:
      discard lzmaDecompress(relabeled)

    # Empty / too-short inputs and junk only raise PackitError subclasses.
    for junk in [newSeq[byte](0), @[0'u8], newSeq[byte](12),
                 @[0x5D'u8, 0, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]]:
      expect PackitFormatError:
        discard lzmaDecompress(junk)

    proc xorshift(state: var uint32): uint32 =
      var x = state
      x = x xor (x shl 13)
      x = x xor (x shr 17)
      x = x xor (x shl 5)
      state = x
      x

    var state = 0x5EED1234'u32
    for _ in 0 ..< 200:
      var mutated = valid
      let n = 1 + int(xorshift(state) mod 5'u32)
      for _ in 0 ..< n:
        let pos = int(xorshift(state) mod uint32(mutated.len))
        mutated[pos] = byte(xorshift(state) and 0xff'u32)
      try:
        discard lzmaDecompress(mutated)
      except PackitError:
        discard

    for _ in 0 ..< 100:
      let n = int(xorshift(state) mod 256'u32)
      var junk = newSeq[byte](n)
      for i in 0 ..< n:
        junk[i] = byte(xorshift(state) and 0xff'u32)
      try:
        discard lzmaDecompress(junk)
      except PackitError:
        discard
