## XZ decoder tests: format fixtures, concatenation/padding, filters, raw
## LZMA2, limits, checks and malformed/truncated/mutated input hardening.

import std/[unittest, os, streams]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
import packit/codecs/xz_input
import packit/codecs/xz_dec
import packit/codecs/lzma2_dec

const DataDir = currentSourcePath().parentDir() / "data/xz"

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc readFixture(name: string): seq[byte] = bytes(readFile(DataDir / name))

proc lzma2Filter(dictProp: byte = 0'u8): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[dictProp])

proc emptyBlockStream(check: XzCheckId; dictProp: byte = 0'u8): seq[byte] =
  ## Minimal valid stream with one empty LZMA2 block (just the end marker).
  let flags = XzStreamFlags(check: check)
  let hdr = xzBuildBlockHeader(@[lzma2Filter(dictProp)], false, 0'u64,
                               false, 0'u64)
  let checkLen = xzCheckSize(check)
  var body: seq[byte] = @[]
  body.add(hdr)
  body.add(0x00'u8) # LZMA2 end marker
  body.add(@[0x00'u8, 0x00'u8, 0x00'u8]) # block padding to 4 bytes
  if checkLen > 0:
    let cv = xzCheckValue(newSeq[byte](0), check)
    for i in 0 ..< checkLen:
      body.add(cv[i])
  let rec = XzIndexRecord(
    unpaddedSize: uint64(hdr.len) + 1'u64 + uint64(checkLen),
    uncompressedSize: 0'u64)
  let idx = xzBuildIndex([rec])
  result.add(xzBuildStreamHeader(flags))
  result.add(body)
  result.add(idx)
  result.add(xzBuildFooter(flags, uint64(idx.len)))

proc idxStart(data: openArray[byte]): int =
  let ftr = xzParseFooter(data.toOpenArray(data.len - 12, data.len - 1))
  data.len - 12 - int(ftr.indexSize)

proc rawDecodeLzma2(fixture: string; dictSize: uint32;
                    opts: XzDecodeOptions = defaultXzDecodeOptions()):
                    seq[byte] =
  var dec = initLzma2Decoder(dictSize, opts.maxMemoryUsage)
  var outBuf: seq[byte] = @[]
  let sink: DataSink = proc(chunk: openArray[byte]) =
    if chunk.len > 0:
      outBuf.add(chunk)
  let src = initMemSource(readFixture(fixture))
  discard dec.decodeLzma2Stream(src, sink, opts.maxDecompressedSize)
  outBuf

suite "XZ decoder":
  test "fixtures with every supported check type":
    let expected = readFixture("sample.bin")
    check expected.len == 77264
    for name in ["sample_none.xz", "sample_crc32.xz",
                 "sample_crc64.xz", "sample_sha256.xz"]:
      let data = readFixture(name)
      check xzDecompress(data) == expected
      check xzDecompress(newStringStream(cast[string](data))) == expected
      # Sink and output stream variants.
      var sinkOut: seq[byte] = @[]
      let sink: DataSink = proc(chunk: openArray[byte]) =
        if chunk.len > 0:
          sinkOut.add(chunk)
      check xzDecompressToSink(data, sink) == uint64(expected.len)
      check sinkOut == expected
      let outStream = newStringStream()
      check xzDecompressToStream(data, outStream) == uint64(expected.len)
      check bytes(outStream.data) == expected

  test "multi-block fixture and stream count":
    let expected = readFixture("sample.bin")
    let data = readFixture("sample_multi_block.xz")
    check xzDecompress(data) == expected
    var outBuf: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        outBuf.add(chunk)
    let res = xzDecodeSource(initMemSource(data), defaultXzDecodeOptions(), sink)
    check res.bytesWritten == uint64(expected.len)
    check res.streams == 1
    check outBuf == expected

  test "fixtures with all Delta and BCJ filters":
    let expected = readFixture("filters_input.bin")
    let names = [
      "filters_delta1.xz", "filters_delta4.xz", "filters_delta16.xz",
      "filters_delta256.xz", "filters_x86.xz", "filters_powerpc.xz",
      "filters_ia64.xz", "filters_arm.xz", "filters_armthumb.xz",
      "filters_sparc.xz", "filters_arm64.xz", "filters_riscv.xz",
      "filters_x86_start.xz", "filters_arm64_start.xz",
      "filters_riscv_start.xz", "filters_x86_delta.xz",
      "filters_riscv_delta.xz", "filters_riscv_sha256_start.xz",
      "filters_riscv_delta_start.xz"]
    for name in names:
      let data = readFixture(name)
      check xzDecompress(data) == expected
      check xzDecompress(newStringStream(cast[string](data))) == expected

  test "raw LZMA2 fixtures decode directly":
    let expected = readFixture("sample.bin")
    check rawDecodeLzma2("sample_lzma2.raw", 8'u32 * 1024 * 1024) == expected
    check rawDecodeLzma2("sample_lzma2_level0.raw", 256'u32 * 1024'u32) == expected

  test "concatenated streams and stream padding":
    let a = readFixture("sample_crc32.xz")
    let b = readFixture("sample_crc64.xz")
    let c = readFixture("sample_sha256.xz")
    let expected = readFixture("sample.bin")
    var combined: seq[byte] = @[]
    combined.add(a)
    combined.add(@[0'u8, 0'u8, 0'u8, 0'u8])
    combined.add(b)
    combined.add(@[0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8])
    combined.add(c)
    combined.add(@[0'u8, 0'u8, 0'u8, 0'u8])
    var sinkOut: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        sinkOut.add(chunk)
    let res = xzDecodeSource(initMemSource(combined),
                             defaultXzDecodeOptions(), sink)
    check res.streams == 3
    check res.bytesWritten == uint64(expected.len) * 3'u64
    var expected3: seq[byte] = @[]
    for _ in 0 ..< 3:
      expected3.add(expected)
    check sinkOut == expected3
    check xzDecompress(combined) == expected3

    # Chunked stream source must produce the same result.
    check xzDecompress(newStringStream(cast[string](combined))) == expected3

    # Disabling concatenated streams rejects a second stream.
    var noConcat = defaultXzDecodeOptions()
    noConcat.allowConcatenatedStreams = false
    expect PackitUnsupportedError:
      discard xzDecompress(combined, noConcat)

  test "bad stream padding and trailing data":
    let a = readFixture("sample_crc32.xz")
    var bad: seq[byte] = @[]
    bad.add(a)
    bad.add(@[0'u8, 0x00'u8, 0x00]) # 3 zero padding bytes at EOF
    expect PackitFormatError:
      discard xzDecompress(bad)

    bad = @[]
    bad.add(a)
    bad.add(@[0x00'u8, 0x00'u8, 0x00'u8, 0x01'u8]) # non-multiple padding
    bad.add(readFixture("sample_crc64.xz"))
    expect PackitFormatError:
      discard xzDecompress(bad)

    bad = @[]
    bad.add(a)
    bad.add(@[0x01'u8, 0x02'u8, 0x03'u8, 0x04'u8]) # trailing junk
    expect PackitFormatError:
      discard xzDecompress(bad)

    bad = @[]
    bad.add(a)
    bad.add(@[0x00'u8, 0x00'u8, 0x00'u8, 0x00'u8, 0x01'u8])
    expect PackitFormatError:
      discard xzDecompress(bad)

  test "minimal empty block stream and structural validation":
    for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
      let s = emptyBlockStream(checkId)
      check xzDecompress(s) == newSeq[byte](0)

    # Non-zero block padding.
    var s = emptyBlockStream(xcCrc64)
    let hdrSize = (int(s[12]) + 1) * 4
    s[12 + hdrSize + 1] = 0x01'u8
    expect PackitFormatError:
      discard xzDecompress(s)

    # Declared uncompressed size mismatch.
    let flags = XzStreamFlags(check: xcCrc64)
    let badUncomp = xzBuildBlockHeader(@[lzma2Filter()], false, 0'u64,
                                       true, 1'u64)
    let idxRec = XzIndexRecord(
      unpaddedSize: uint64(badUncomp.len) + 1'u64 + 8'u64,
      uncompressedSize: 0'u64)
    let idx = xzBuildIndex([idxRec])
    var st: seq[byte] = @[]
    st.add(xzBuildStreamHeader(flags))
    st.add(badUncomp)
    st.add(0x00'u8)
    st.add(@[0x00'u8, 0x00'u8, 0x00'u8])
    let cv = xzCheckValue(newSeq[byte](0), xcCrc64)
    for i in 0 .. 7:
      st.add(cv[i])
    st.add(idx)
    st.add(xzBuildFooter(flags, uint64(idx.len)))
    expect PackitFormatError:
      discard xzDecompress(st)

    # Declared compressed size mismatch.
    let badComp = xzBuildBlockHeader(@[lzma2Filter()], true, 2'u64,
                                     false, 0'u64)
    let rec2 = XzIndexRecord(
      unpaddedSize: uint64(badComp.len) + 1'u64 + 8'u64,
      uncompressedSize: 0'u64)
    let idx2 = xzBuildIndex([rec2])
    st = @[]
    st.add(xzBuildStreamHeader(flags))
    st.add(badComp)
    st.add(0x00'u8)
    st.add(@[0x00'u8, 0x00'u8, 0x00'u8])
    for i in 0 .. 7:
      st.add(cv[i])
    st.add(idx2)
    st.add(xzBuildFooter(flags, uint64(idx2.len)))
    expect PackitFormatError:
      discard xzDecompress(st)

  test "index, header and footer consistency checks":
    var s = emptyBlockStream(xcCrc64)
    let hdr = xzBuildBlockHeader(@[lzma2Filter()], false, 0'u64,
                                 false, 0'u64)
    let flags = XzStreamFlags(check: xcCrc64)
    let badRec = XzIndexRecord(unpaddedSize: uint64(hdr.len) + 13'u64,
                               uncompressedSize: 0'u64)
    let badIdx = xzBuildIndex([badRec])
    var st: seq[byte] = @[]
    st.add(xzBuildStreamHeader(flags))
    st.add(hdr)
    st.add(0x00'u8)
    st.add(@[0x00'u8, 0x00'u8, 0x00'u8])
    let cv = xzCheckValue(newSeq[byte](0), xcCrc64)
    for i in 0 .. 7:
      st.add(cv[i])
    st.add(badIdx)
    st.add(xzBuildFooter(flags, uint64(badIdx.len)))
    expect PackitFormatError:
      discard xzDecompress(st)

    # Footer flags disagree with the stream header.
    s = emptyBlockStream(xcCrc64)
    let idxLen = idxStart(s)
    var badFooter = xzBuildFooter(XzStreamFlags(check: xcCrc32),
                                  uint64(s.len - 12 - idxLen))
    for i in 0 ..< 12:
      s[s.len - 12 + i] = badFooter[i]
    expect PackitFormatError:
      discard xzDecompress(s)

  test "checksum failures and verifyChecks=false":
    let expected = readFixture("sample.bin")
    for name in ["sample_crc32.xz", "sample_crc64.xz", "sample_sha256.xz"]:
      var data = readFixture(name)
      let indexPos = idxStart(data)
      # The last byte of the block check is immediately before the index.
      data[indexPos - 1] = data[indexPos - 1] xor 0x01'u8
      expect PackitChecksumError:
        discard xzDecompress(data)
      var opts = defaultXzDecodeOptions()
      opts.verifyChecks = false
      check xzDecompress(data, opts) == expected

      # Index CRC32 corruption.
      var idxBad = readFixture(name)
      idxBad[^13] = idxBad[^13] xor 0x01'u8
      expect PackitChecksumError:
        discard xzDecompress(idxBad)

    # Stream header CRC32, block header CRC32 and footer CRC32.
    var data = readFixture("sample_crc64.xz")
    data[8] = data[8] xor 0x01'u8
    expect PackitChecksumError:
      discard xzDecompress(data)

    data = readFixture("sample_crc64.xz")
    let blockHeaderSize = (int(data[12]) + 1) * 4
    data[12 + blockHeaderSize - 1] = data[12 + blockHeaderSize - 1] xor 0x01'u8
    expect PackitChecksumError:
      discard xzDecompress(data)

    data = readFixture("sample_crc64.xz")
    data[data.len - 12] = data[data.len - 12] xor 0x01'u8
    expect PackitChecksumError:
      discard xzDecompress(data)

  test "unsupported check ID and filter ID":
    var s = emptyBlockStream(xcNone)
    s[7] = 0x02'u8 # reserved/unsupported Check ID 2
    let crc = crc32(s.toOpenArray(6, 7))
    s[8] = byte(crc and 0xff'u32)
    s[9] = byte((crc shr 8) and 0xff'u32)
    s[10] = byte((crc shr 16) and 0xff'u32)
    s[11] = byte((crc shr 24) and 0xff'u32)
    expect PackitUnsupportedError:
      discard xzDecompress(s)

  test "decompression limits and memory limits":
    let data = readFixture("sample_crc64.xz")
    let expected = readFixture("sample.bin")

    var opts = defaultXzDecodeOptions()
    opts.maxDecompressedSize = uint64(expected.len)
    check xzDecompress(data, opts) == expected
    opts.maxDecompressedSize = uint64(expected.len - 1)
    expect PackitLimitError:
      discard xzDecompress(data, opts)
    opts.maxDecompressedSize = 100'u64
    expect PackitLimitError:
      discard xzDecompress(data, opts)

    opts = defaultXzDecodeOptions()
    opts.maxCompressionRatio = 20.0
    check xzDecompress(data, opts) == expected
    opts.maxCompressionRatio = 5.0
    expect PackitLimitError:
      discard xzDecompress(data, opts)

    opts = defaultXzDecodeOptions()
    opts.maxMemoryUsage = 1024'u64 * 1024'u64 # fixture uses an 8 MiB dict
    expect PackitLimitError:
      discard xzDecompress(data, opts)

    # A block header declaring a 4 GiB LZMA2 dictionary is rejected before
    # any dictionary storage is allocated.
    expect PackitLimitError:
      discard xzDecompress(emptyBlockStream(xcCrc64, 40'u8))

    # Raw LZMA2 limits.
    expect PackitLimitError:
      discard rawDecodeLzma2("sample_lzma2.raw", 8'u32 * 1024 * 1024,
                             XzDecodeOptions(maxMemoryUsage: 1024'u64 * 1024'u64,
                                             allowConcatenatedStreams: true,
                                             verifyChecks: true))
    var rawOpts = defaultXzDecodeOptions()
    rawOpts.maxDecompressedSize = 100'u64
    expect PackitLimitError:
      discard rawDecodeLzma2("sample_lzma2.raw", 8'u32 * 1024 * 1024, rawOpts)

  test "raw LZMA2 malformed inputs":
    proc decodeRaw(data: openArray[byte]; maxOut = 0'u64;
                   maxIn = 0'u64): seq[byte] =
      var dec = initLzma2Decoder(4096'u32, 1024'u64 * 1024'u64)
      let sink: DataSink = proc(chunk: openArray[byte]) =
        discard
      discard dec.decodeLzma2Stream(initMemSource(data), sink, maxOut, maxIn)
      @[]

    # Missing end marker.
    expect PackitFormatError:
      discard decodeRaw(@[0x01'u8, 0x00'u8, 0x00'u8, 0x41'u8])
    # Invalid control values.
    for c in [3'u8, 0x7F'u8]:
      expect PackitFormatError:
        discard decodeRaw(@[c, 0x00'u8])
    # Compressed chunk before dictionary reset/properties.
    expect PackitFormatError:
      discard decodeRaw(@[0x80'u8, 0x00'u8, 0x00'u8, 0x00'u8, 0x00'u8])
    # Uncompressed chunk size exceeds maxInput.
    expect PackitFormatError:
      discard decodeRaw(@[0x01'u8, 0x00'u8, 0x03'u8, 1'u8, 2'u8, 3'u8, 0x00'u8],
                        maxIn = 4'u64)
    # Uncompressed chunk output exceeds maxOutput.
    expect PackitLimitError:
      discard decodeRaw(@[0x01'u8, 0x00'u8, 0x03'u8, 1'u8, 2'u8, 3'u8, 0x00'u8],
                        maxOut = 2'u64)

  test "truncation at every byte fails cleanly":
    var payload: seq[byte] = @[]
    for i in 0 ..< 300:
      payload.add(byte((i * 29 + 7) mod 256))
    for i in 0 ..< 40:
      payload.add(byte('A'))
    let valid = xzCompress(payload)
    check xzDecompress(valid) == payload
    for cut in 0 ..< valid.len:
      expect PackitFormatError:
        discard xzDecompress(valid.toOpenArray(0, cut - 1))

  test "mutation and random-byte fuzz fail with PackitError only":
    var payload: seq[byte] = @[]
    for i in 0 ..< 600:
      payload.add(byte((i * 17 + (i div 7) * 3) mod 251))
    let valid = xzCompress(payload, XzOptions(level: 1, check: xcCrc64,
                                               blockSize: XzDefaultBlockSize,
                                               dictionarySize: 0'u32,
                                               filters: @[],
                                               maxMemoryUsage: XzDefaultMaxMemoryUsage))
    var opts = defaultXzDecodeOptions()
    opts.maxDecompressedSize = 100_000'u64
    opts.maxMemoryUsage = 4'u64 * 1024'u64 * 1024'u64

    proc xorshift(state: var uint32): uint32 =
      var x = state
      x = x xor (x shl 13)
      x = x xor (x shr 17)
      x = x xor (x shl 5)
      state = x
      x

    var state = 0x5EED1234'u32
    for _ in 0 ..< 500:
      var mutated = valid
      let n = 1 + int(xorshift(state) mod 5'u32)
      for _ in 0 ..< n:
        let pos = int(xorshift(state) mod uint32(mutated.len))
        mutated[pos] = byte(xorshift(state) and 0xff'u32)
      try:
        discard xzDecompress(mutated, opts)
      except PackitError:
        discard

    for _ in 0 ..< 100:
      let n = int(xorshift(state) mod 256'u32)
      var junk = newSeq[byte](n)
      for i in 0 ..< n:
        junk[i] = byte(xorshift(state) and 0xff'u32)
      try:
        discard xzDecompress(junk, opts)
      except PackitError:
        discard
