import std/unittest
import std/os
import packit
import helpers/zip_test_utils

suite "limits":
  test "maxEntryDecompressed blocks large output":
    let tmp = getTempDir() / "packit_lim_entry.zip"
    defer: removeFile(tmp)
    var w = newZipFileWriter(tmp)
    w.addEntry("big.txt", bytes("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")) # 40 bytes
    w.close()

    var opts = defaultZipReadOptions()
    opts.maxEntryDecompressed = 10'u64
    var z = openZipFile(tmp, opts)
    defer: z.close()
    expect PackitLimitError:
      discard z.readEntryData("big.txt")

  test "maxTotalDecompressed blocks extractAll":
    let tmp = getTempDir() / "packit_lim_total.zip"
    let outDir = getTempDir() / "packit_lim_total_out"
    defer:
      removeFile(tmp)
      removeDir(outDir)
    var w = newZipFileWriter(tmp)
    w.addEntry("a.txt", bytes("aaaaaaaaaaaaaaaaaaaa")) # 20
    w.addEntry("b.txt", bytes("bbbbbbbbbbbbbbbbbbbb")) # 20
    w.close()

    var opts = defaultZipReadOptions()
    opts.maxTotalDecompressed = 30'u64
    var z = openZipFile(tmp, opts)
    defer: z.close()
    expect PackitLimitError:
      z.extractAll(outDir)

  test "maxCompressionRatio blocks bomb-like payload":
    let tmp = getTempDir() / "packit_lim_ratio.zip"
    defer: removeFile(tmp)
    # Highly compressible data
    var payload = newSeq[byte](100_000)
    for i in 0 ..< payload.len:
      payload[i] = 0'u8
    var w = newZipFileWriter(tmp, ZipWriteOptions(compression: ccDeflate, level: CompressionLevel(9)))
    w.addEntry("zeros.bin", payload)
    w.close()

    var opts = defaultZipReadOptions()
    opts.maxCompressionRatio = 10'u32 # 100k / compressed should be much larger than 10
    var z = openZipFile(tmp, opts)
    defer: z.close()
    expect PackitLimitError:
      discard z.readEntryData("zeros.bin")

  test "codec decompress limit is enforced":
    var payload = newSeq[byte](1000)
    for i in 0 ..< payload.len:
      payload[i] = byte(i mod 256)
    let c = newDeflateCodec()
    let compressed = c.compress(payload)
    var opts = defaultCodecOptions()
    opts.maxDecompressedSize = 100'u64
    expect PackitLimitError:
      discard c.decompress(compressed, opts)

  test "truncated central directory / eocd fails cleanly":
    let valid = makeSimpleZipBytes("x.txt", "payload", ccDeflate)
    # cut near end (EOCD/central dir area)
    for cut in [valid.len - 1, valid.len - 10, valid.len - 22, max(0, valid.len - 40)]:
      if cut <= 0 or cut >= valid.len: continue
      let sliced = truncateBytes(valid, cut)
      var clean = false
      try:
        let z = openZipBytes(sliced)
        for e in z.getEntries():
          if e.kind == ekFile:
            discard z.readEntryData(e.name)
        clean = true
      except PackitError:
        clean = true
      except Defect:
        clean = false
      check clean

  test "oversized declared output is limited (ratio/size guard)":
    # Create a valid compressed stream then enforce tiny limits at codec level.
    var payload = newSeq[byte](20000)
    for i in 0 ..< payload.len:
      payload[i] = byte('A')
    let c = newDeflateCodec()
    let compressed = c.compress(payload)
    var o = defaultCodecOptions()
    o.maxDecompressedSize = 1024
    expect PackitLimitError:
      discard c.decompress(compressed, o)

  test "declared expectedSize is rejected before allocation":
    let payload = bytes("0123456789abcdef")
    let codecs: seq[Codec] = @[Codec(newDeflateCodec()), makeCodec(ccDeflate)]
    for codec in codecs:
      let compressed = codec.compress(payload)
      var limited = defaultCodecOptions()
      limited.maxDecompressedSize = 1024'u64
      limited.expectedSize = 2_500_000_000'u64
      expect PackitLimitError:
        discard codec.decompress(compressed, limited)
      var dst: seq[byte] = @[]
      expect PackitLimitError:
        discard codec.decompressInto(compressed, dst, limited)

      var noLimit = defaultCodecOptions()
      noLimit.expectedSize = 2_500_000_000'u64
      expect PackitCodecError:
        discard codec.decompress(compressed, noLimit)
      dst = @[]
      expect PackitCodecError:
        discard codec.decompressInto(compressed, dst, noLimit)
