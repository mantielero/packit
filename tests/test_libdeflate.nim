## libdeflate backend tests.
##
## `-d:packitLibdeflate` (system libdeflate) and the legacy alias
## `-d:packitLibdeflateSystem` exercise the C backend through the generic
## Codec interface. The default build uses pure-Nim deflate;
## `-d:packitZippyDeflate` selects zippy.

import std/unittest
import std/os
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

suite "libdeflate backend":
  when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
    test "libdeflate backend is selected with the libdeflate flag":
      let codec = makeCodec(ccDeflate)
      check codec.name == "deflate+libdeflate"
      let payload = bytes("libdeflate roundtrip payload, repeated repeated repeated")
      for lvl in [0, 1, 6, 9, 12]:
        var opts = defaultCodecOptions()
        opts.level = CompressionLevel(lvl)
        let comp = codec.compress(payload, opts)
        check comp.len > 0
        check codec.decompress(comp, opts) == payload

    test "empty payload, expectedSize and limits":
      let codec = makeCodec(ccDeflate)
      check codec.decompress(codec.compress(newSeq[byte](0))).len == 0
      let payload = bytes("0123456789abcdef")
      let comp = codec.compress(payload)
      var exact = defaultCodecOptions()
      exact.expectedSize = uint64(payload.len)
      exact.maxDecompressedSize = 1024
      check codec.decompress(comp, exact) == payload
      var lim = defaultCodecOptions()
      lim.maxDecompressedSize = 4
      var raised = false
      try:
        discard codec.decompress(comp, lim)
      except CatchableError:
        raised = true
      check raised

    test "decompressInto reuses caller buffer":
      let codec = makeCodec(ccDeflate)
      let payload = bytes("buffer reuse payload repeated repeated")
      let comp = codec.compress(payload)
      var dst: seq[byte] = @[]
      var opts = defaultCodecOptions()
      opts.expectedSize = uint64(payload.len)
      let n = codec.decompressInto(comp, dst, opts)
      check n == payload.len
      check dst == payload
      # Second call into the same buffer (capacity kept).
      let comp2 = codec.compress(bytes("second"))
      var opts2 = defaultCodecOptions()
      opts2.expectedSize = 6
      check codec.decompressInto(comp2, dst, opts2) == 6
      check dst.toOpenArray(0, 5).toString() == "second"

    test "ZIP roundtrip through libdeflate":
      let zipPath = getTempDir() / "packit_libdeflate.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      var payload = bytes("zip via libdeflate ")
      for i in 0 ..< 5000:
        payload.add(bytes("repeat-"))
      var w = newZipFileWriter(zipPath)
      w.addEntry("data.txt", payload, compression = ccDeflate)
      w.close()
      var z = openZipFile(zipPath)
      check z.readEntryData("data.txt") == payload
      z.close()
  else:
    test "default build selects pure-Nim (or zippy with -d:packitZippyDeflate)":
      let codec = makeCodec(ccDeflate)
      when defined(packitZippyDeflate):
        check codec.name == "deflate+zippy"
      else:
        check codec.name == "deflate"
      let payload = bytes("pure nim default")
      check codec.decompress(codec.compress(payload)) == payload
