## XZ robustness: differential testing against the xz CLI, mutation/truncation
## fuzzing, metadata consistency and decode-limit regression tests.

import std/[os, osproc, streams, strutils, unittest]
import packit
import packit/codecs/xz_common
import packit/codecs/xz_format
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

proc makePayload(n: int; seed = 0x1234'u32): seq[byte] =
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

proc xzFilter(prop: byte): XzFilter =
  XzFilter(id: XzFilterLZMA2, properties: @[prop])

proc writeU32LE(data: var openArray[byte]; pos: int; value: uint32) =
  data[pos] = byte(value and 0xff'u32)
  data[pos + 1] = byte((value shr 8) and 0xff'u32)
  data[pos + 2] = byte((value shr 16) and 0xff'u32)
  data[pos + 3] = byte((value shr 24) and 0xff'u32)

proc tmpFile(name: string): string =
  getTempDir() / ("packit_xz_robust_" & $getCurrentProcessId() & "_" & name)

proc runXzDec(xzBin, path: string): tuple[exitCode: int, output: seq[byte]] =
  # execCmdEx mangles binary stdout, so redirect to a file and read it back.
  let outPath = path & ".decoded"
  defer:
    if fileExists(outPath): removeFile(outPath)
  let res = execCmdEx(quoteShell(xzBin) & " -dc -- " & quoteShell(path) &
                      " > " & quoteShell(outPath))
  result.exitCode = res.exitCode
  if res.exitCode == 0 and fileExists(outPath):
    result.output = readFileBytes(outPath)

proc xzSupportsRiscv(xzBin: string): bool =
  ## Capability probe: ``--riscv`` was added in XZ Utils 5.6. Older CLIs reject
  ## the option, so tests that shell out to ``xz --riscv`` must be skipped
  ## instead of failing as codec regressions.
  if xzBin.len == 0:
    return false
  let inPath = tmpFile("riscv_probe_in.bin")
  let outPath = tmpFile("riscv_probe_out.xz")
  defer:
    if fileExists(inPath): removeFile(inPath)
    if fileExists(outPath): removeFile(outPath)
  writeFile(inPath, "packit riscv probe\n")
  let res = execCmdEx(quoteShell(xzBin) &
    " --riscv=start=4 -c " & quoteShell(inPath) & " > " & quoteShell(outPath))
  result = res.exitCode == 0 and fileExists(outPath)

proc xzStreamInfoAccepted(data: openArray[byte]): bool =
  try:
    let info = xzStreamInfo(data)
    doAssert info.blockInfos.len == info.blocks.len
    doAssert info.streamChecks.len == info.streamCount
    doAssert info.compressedSize + info.paddingSize == uint64(data.len)
    true
  except PackitError:
    false

proc packitDecodeOutcome(data: openArray[byte]):
    tuple[ok: bool, output: seq[byte], error: string] =
  try:
    result.output = xzDecompress(data)
    result.ok = true
  except PackitError as e:
    result.ok = false
    result.error = e.msg

suite "XZ robustness":
  test "encoder output round-trips through the xz CLI":
    let xzBin = findExe("xz")
    if xzBin.len == 0:
      check true
    else:
      let payload = makePayload(30_000, 0x51ED)
      let path = tmpFile("encoder_diff.xz")
      defer:
        if fileExists(path): removeFile(path)

      var streams: seq[(string, seq[byte])] = @[]
      for level in [0, 1, 6, 9]:
        var opts = defaultXzOptions()
        opts.level = level
        opts.check = xcCrc64
        streams.add(("level" & $level, xzCompress(payload, opts)))
      for checkId in [xcNone, xcCrc32, xcCrc64, xcSha256]:
        var opts = defaultXzOptions()
        opts.level = 1
        opts.check = checkId
        streams.add(("check" & $checkId, xzCompress(payload, opts)))
      var multi = defaultXzOptions()
      multi.level = 1
      multi.blockSize = 4096'u64
      multi.check = xcSha256
      streams.add(("multi", xzCompress(payload, multi)))
      var filt = defaultXzOptions()
      filt.level = 1
      filt.filters = @[
        XzFilter(id: XzFilterDelta, properties: @[4'u8]),
        XzFilter(id: XzFilterRISCV,
                 properties: @[4'u8, 0'u8, 0'u8, 0'u8]),
        xzFilter(xzLzma2PropForDict(1'u32 * 1024'u32 * 1024'u32))]
      streams.add(("filters", xzCompress(payload, filt)))
      var concat: seq[byte] = @[]
      concat.add(streams[0][1])
      concat.add(@[0'u8, 0'u8, 0'u8, 0'u8])
      concat.add(streams[1][1])
      concat.add(@[0'u8, 0'u8, 0'u8, 0'u8])
      streams.add(("concat", concat))

      for (label, compressed) in streams:
        checkpoint("encoder stream " & label)
        let expected =
          if label == "concat": payload & payload
          else: payload
        check xzDecompress(compressed) == expected
        let info = xzStreamInfo(compressed)
        check info.uncompressedSize == uint64(expected.len)
        check info.compressedSize + info.paddingSize == uint64(compressed.len)
        if label == "concat":
          check info.streamCount == 2
          check info.paddingSize == 8'u64
        writeFile(path, asString(compressed))
        let testRes = execCmdEx(quoteShell(xzBin) & " -t -- " & quoteShell(path))
        check testRes.exitCode == 0
        let decRes = runXzDec(xzBin, path)
        check decRes.exitCode == 0
        check decRes.output == expected

  test "xz CLI generated streams decode identically across options":
    let xzBin = findExe("xz")
    if xzBin.len == 0:
      check true
    else:
      let payload = makePayload(40_000, 0xA1B2)
      let inPath = tmpFile("cli_input.bin")
      let outPath = tmpFile("cli_output.xz")
      defer:
        if fileExists(inPath): removeFile(inPath)
        if fileExists(outPath): removeFile(outPath)
      writeFile(inPath, asString(payload))

      var optionSets = @[
        "--check=none -1",
        "--check=crc32 -3",
        "--check=sha256 --block-size=4096 -6",
        "--delta=dist=4 --lzma2=preset=1,dict=1MiB",
        "--x86 --lzma2=preset=6,dict=8MiB"
      ]
      let haveRiscv = xzSupportsRiscv(xzBin)
      if haveRiscv:
        optionSets.add("--riscv=start=16 --lzma2=preset=1,dict=1MiB")
        optionSets.add("--riscv=start=4 --delta=dist=8 --lzma2=preset=3,dict=4MiB --block-size=6000")
      for opts in optionSets:
        let cmd = quoteShell(xzBin) & " -c " & opts & " " &
          quoteShell(inPath) & " > " & quoteShell(outPath)
        let res = execCmdEx(cmd)
        check res.exitCode == 0
        let compressed = readFileBytes(outPath)
        check xzDecompress(compressed) == payload
        check xzDecompress(newStringStream(asString(compressed))) == payload
        var sinkOut: seq[byte] = @[]
        let sink: DataSink = proc(chunk: openArray[byte]) =
          if chunk.len > 0:
            sinkOut.add(chunk)
        check xzDecompressToSink(compressed, sink) == uint64(payload.len)
        check sinkOut == payload
        let outStream = newStringStream()
        check xzDecompressToStream(compressed, outStream) == uint64(payload.len)
        check bytes(outStream.data) == payload
        let info = xzStreamInfo(compressed)
        check info.uncompressedSize == uint64(payload.len)
        check info.compressedSize == uint64(compressed.len)

  test "differential mutation and truncation fuzz against xz CLI":
    let xzBin = findExe("xz")
    let haveRiscv = xzBin.len > 0 and xzSupportsRiscv(xzBin)
    let payload = makePayload(1800, 0xBEEF)
    var optsA = defaultXzOptions()
    optsA.level = 1
    optsA.blockSize = 400'u64
    optsA.check = xcCrc64
    let streamA = xzCompress(payload, optsA)
    var optsB = defaultXzOptions()
    optsB.level = 1
    optsB.check = xcSha256
    optsB.filters = @[
      XzFilter(id: XzFilterX86, properties: @[]),
      XzFilter(id: XzFilterDelta, properties: @[1'u8]),
      xzFilter(xzLzma2PropForDict(64'u32 * 1024'u32))]
    let streamB = xzCompress(payload, optsB)
    let streamC = readFixture("filters_riscv_sha256_start.xz")
    let bases = @[("multi_crc64", streamA), ("filtered_sha256", streamB),
                  ("riscv_fixture", streamC)]

    proc xorshift(state: var uint32): uint32 =
      var x = state
      x = x xor (x shl 13)
      x = x xor (x shr 17)
      x = x xor (x shl 5)
      state = x
      x

    var cases: seq[tuple[label: string, data: seq[byte]]] = @[]
    for (name, base) in bases:
      # Untouched and validly padded/concat variants must stay accepted.
      cases.add((name & ":base", base))
      cases.add((name & ":pad4", base & @[0'u8, 0'u8, 0'u8, 0'u8]))
      cases.add((name & ":concat_pad", base & @[0'u8, 0'u8, 0'u8, 0'u8] & base))
      # Truncations at structural boundaries and interior positions.
      var cuts = @[0, 1, 5, 11, 12, 13, 15, 20, base.len div 2,
                   max(0, base.len - 12), max(0, base.len - 1)]
      if base.len > 3:
        cuts.add(base.len - 3)
      for c in cuts:
        if c >= 0 and c < base.len:
          cases.add((name & ":cut:" & $c,
                     if c == 0: @[]
                     else: base[0 ..< c]))
      # Single-byte flips at structural boundaries.
      var flipPositions = @[0, 1, 5, 6, 7, 8, 11, 12, 13, base.len div 2,
                            max(0, base.len - 13), max(0, base.len - 12),
                            max(0, base.len - 2), max(0, base.len - 1)]
      for pos in flipPositions:
        if pos >= 0 and pos < base.len:
          var m = base
          m[pos] = m[pos] xor 0x5A'u8
          cases.add((name & ":flip:" & $pos, m))
      # Deterministic multi-byte mutations and insertions/deletions.
      var state = 0xC0FFEE'u32 + uint32(base.len)
      for iter in 0 ..< 28:
        var m = base
        let kind = xorshift(state) mod 3'u32
        if kind == 0'u32 and m.len > 0:
          let n = 1 + int(xorshift(state) mod 3'u32)
          for _ in 0 ..< n:
            let pos = int(xorshift(state) mod uint32(m.len))
            m[pos] = byte(xorshift(state) and 0xff'u32)
        elif kind == 1'u32 and m.len > 0:
          let pos = int(xorshift(state) mod uint32(m.len))
          m.delete(pos)
        else:
          let pos = int(xorshift(state) mod uint32(m.len + 1))
          let b = byte(xorshift(state) and 0xff'u32)
          m.insert(b, pos)
        cases.add((name & ":mut:" & $iter, m))

    var okCases = 0
    var failCases = 0
    let path = tmpFile("fuzz_case.xz")
    defer:
      if fileExists(path): removeFile(path)
    for c in cases:
      checkpoint("fuzz case " & c.label)
      let packit = packitDecodeOutcome(c.data)
      let infoOk = xzStreamInfoAccepted(c.data)
      if packit.ok:
        check infoOk
      if xzBin.len == 0:
        continue
      if c.label.startsWith("riscv_fixture:") and not haveRiscv:
        # Old xz CLIs cannot decode the RISC-V filter at all; packit coverage
        # above still runs and the packit-only fixture test checks decoding.
        continue
      writeFile(path, asString(c.data))
      let refRes = runXzDec(xzBin, path)
      let refOk = refRes.exitCode == 0
      if packit.ok:
        inc okCases
      elif not refOk:
        inc failCases
      if packit.ok != refOk:
        checkpoint("outcome mismatch for " & c.label &
          " packit=" & $packit.ok & " xz=" & $refOk &
          " xzExit=" & $refRes.exitCode & " packitErr=" & packit.error)
      check packit.ok == refOk
      if packit.ok and refOk:
        check packit.output == refRes.output

    if xzBin.len == 0:
      # Still exercise all packit paths without the external reference.
      check okCases >= 0
    else:
      # Sanity: the corpus must contain both accepted and rejected cases.
      check okCases > 0
      check failCases > 0

  test "recent RISC-V fixtures and unsupported-feature fixtures":
    let expected = readFixture("filters_input.bin")
    for (name, blocks, checkId) in [
        ("filters_riscv_sha256_start.xz", 3, xcSha256),
        ("filters_riscv_delta_start.xz", 1, xcCrc32)]:
      let data = readFixture(name)
      check xzDecompress(data) == expected
      let info = xzStreamInfo(data)
      check info.streamCount == 1
      check info.blocks.len == blocks
      check info.blockInfos.len == blocks
      check info.check == checkId
      check info.uncompressedSize == uint64(expected.len)
      check info.compressedSize == uint64(data.len)
      for blk in info.blockInfos:
        check blk.check == checkId
        check blk.filters.len >= 2
        check blk.filters[^1].id == XzFilterLZMA2

    let riscvSha = xzStreamInfo(readFixture("filters_riscv_sha256_start.xz"))
    check riscvSha.blockInfos[0].filters[0].id == XzFilterRISCV
    check riscvSha.blockInfos[0].filters[0].properties ==
      @[12'u8, 0'u8, 0'u8, 0'u8]
    let riscvDelta = xzStreamInfo(readFixture("filters_riscv_delta_start.xz"))
    check riscvDelta.blockInfos[0].filters.len == 3
    check riscvDelta.blockInfos[0].filters[0].id == XzFilterRISCV
    check riscvDelta.blockInfos[0].filters[0].properties ==
      @[4'u8, 0'u8, 0'u8, 0'u8]
    check riscvDelta.blockInfos[0].filters[1].id == XzFilterDelta
    check riscvDelta.blockInfos[0].filters[2].id == XzFilterLZMA2

    let xzBin = findExe("xz")
    for name in ["unsupported_check_id2.xz", "unsupported_filter_id.xz"]:
      let data = readFixture(name)
      expect PackitUnsupportedError:
        discard xzDecompress(data)
      expect PackitUnsupportedError:
        discard xzStreamInfo(data)
      if xzBin.len > 0:
        let path = tmpFile(name)
        defer:
          if fileExists(path): removeFile(path)
        writeFile(path, asString(data))
        let res = execCmdEx(quoteShell(xzBin) & " -t -- " & quoteShell(path))
        check res.exitCode != 0

  test "forged index sizes and decode limits are rejected cleanly":
    # Valid stream structure around an empty block, but the index claims a
    # huge uncompressed size. Metadata parsing stays non-allocating; decoding
    # must fail cleanly instead of preallocating the claimed size.
    let flags = XzStreamFlags(check: xcNone)
    let hdr = xzBuildBlockHeader(@[xzFilter(xzLzma2PropForDict(64'u32 * 1024'u32))],
                                 false, 0'u64, false, 0'u64)
    let huge = 1'u64 shl 40
    let rec = XzIndexRecord(unpaddedSize: uint64(hdr.len) + 1'u64,
                            uncompressedSize: huge)
    let idx = xzBuildIndex([rec])
    var forged: seq[byte] = @[]
    forged.add(xzBuildStreamHeader(flags))
    forged.add(hdr)
    forged.add(0x00'u8)
    forged.add(@[0'u8, 0'u8, 0'u8])
    forged.add(idx)
    forged.add(xzBuildFooter(flags, uint64(idx.len)))
    let info = xzStreamInfo(forged)
    check info.uncompressedSize == huge
    expect PackitFormatError:
      discard xzDecompress(forged)
    expect PackitFormatError:
      discard xzDecompress(newStringStream(asString(forged)))

    # Limits apply consistently to memory, stream and sink decode paths.
    let payload = makePayload(2200, 0x77AA)
    var encOpts = defaultXzOptions()
    encOpts.level = 1
    encOpts.check = xcCrc64
    encOpts.blockSize = 500'u64
    let compressed = xzCompress(payload, encOpts)
    check xzDecompress(compressed) == payload

    var limitOpts = defaultXzDecodeOptions()
    limitOpts.maxDecompressedSize = uint64(payload.len - 1)
    expect PackitLimitError:
      discard xzDecompress(compressed, limitOpts)
    expect PackitLimitError:
      discard xzDecompress(newStringStream(asString(compressed)), limitOpts)
    var sinkOut: seq[byte] = @[]
    let sink: DataSink = proc(chunk: openArray[byte]) =
      if chunk.len > 0:
        sinkOut.add(chunk)
    expect PackitLimitError:
      discard xzDecompressToSink(compressed, sink, limitOpts)
    expect PackitLimitError:
      discard xzDecompressToStream(compressed, newStringStream(), limitOpts)

    # Exact-size limit succeeds; a ratio cap below the real ratio fails.
    limitOpts = defaultXzDecodeOptions()
    limitOpts.maxDecompressedSize = uint64(payload.len)
    check xzDecompress(compressed, limitOpts) == payload
    limitOpts = defaultXzDecodeOptions()
    limitOpts.maxCompressionRatio = 1.0
    expect PackitLimitError:
      discard xzDecompress(compressed, limitOpts)

    # Dictionary memory cap is checked before allocating (64 KiB dictionary).
    var dictOpts = defaultXzOptions()
    dictOpts.level = 1
    dictOpts.dictionarySize = 64'u32 * 1024'u32
    let dictStream = xzCompress(payload, dictOpts)
    var memOpts = defaultXzDecodeOptions()
    memOpts.maxMemoryUsage = 32'u64 * 1024'u64
    expect PackitLimitError:
      discard xzDecompress(dictStream, memOpts)
