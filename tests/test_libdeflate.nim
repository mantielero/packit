## libdeflate backend tests (optional, `-d:packitLibdeflate`).
##
## Without the flag this suite only asserts the pure-Nim fallback is
## selected. With the flag it exercises the C backend through the
## generic Codec interface and ZIP round-trips.

import std/unittest
import std/os
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

suite "libdeflate backend (optional)":
  when defined(packitLibdeflate):
    test "codec roundtrip at several levels":
      let codec = makeCodec(ccDeflate)
      check codec.name == "deflate+libdeflate"
      let payload = bytes("libdeflate roundtrip payload, repeated repeated repeated")
      for lvl in [0, 1, 6, 9, 12]:
        var opts = defaultCodecOptions()
        opts.level = CompressionLevel(lvl)
        let comp = codec.compress(payload, opts)
        check comp.len > 0
        check codec.decompress(comp, opts) == payload

    test "empty payload and limits":
      let codec = makeCodec(ccDeflate)
      check codec.decompress(codec.compress(newSeq[byte](0))).len == 0
      let payload = bytes("0123456789abcdef")
      let comp = codec.compress(payload)
      var lim = defaultCodecOptions()
      lim.maxDecompressedSize = 4
      var raised = false
      try:
        discard codec.decompress(comp, lim)
      except CatchableError:
        raised = true
      check raised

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
    test "pure-Nim deflate is the default without the flag":
      let codec = makeCodec(ccDeflate)
      check codec.name == "deflate"
      let payload = bytes("pure nim fallback")
      check codec.decompress(codec.compress(payload)) == payload
