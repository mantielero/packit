## zstd codec + ZIP method 93 tests.
##
## Without `-d:packitZstd` this suite only asserts that `ccZstd`
## raises a clear unsupported error (the pure-Nim default build never
## links libzstd). With the flag it exercises the full backend.

import std/unittest
import std/os
import std/streams
import std/strutils
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

suite "zstd codec (optional backend)":
  when defined(packitZstd):
    test "codec roundtrip at several levels":
      let codec = makeCodec(ccZstd)
      check codec.kind == ccZstd
      check codec.name == "zstd"
      let payload = bytes("zstd roundtrip payload, repeated repeated repeated")
      for lvl in [-3, 0, 1, 3, 6, 19]:
        var opts = defaultCodecOptions()
        opts.level = CompressionLevel(lvl)
        let comp = codec.compress(payload, opts)
        check comp.len > 0
        check codec.decompress(comp, opts) == payload

    test "empty payload roundtrips":
      let codec = makeCodec(ccZstd)
      let comp = codec.compress(newSeq[byte](0))
      check comp.len > 0
      check codec.decompress(comp).len == 0

    test "decompress limit is enforced before allocation when size is known":
      let codec = makeCodec(ccZstd)
      let payload = bytes("0123456789abcdef")
      let comp = codec.compress(payload)
      var opts = defaultCodecOptions()
      opts.maxDecompressedSize = 4
      var raised = false
      try:
        discard codec.decompress(comp, opts)
      except PackitLimitError:
        raised = true
      check raised

    test "forged frame content size is rejected before allocation":
      # Minimal zstd header with a 2.5 GB declared Frame_Content_Size.
      var frame = @[byte(0x28), 0xB5, 0x2F, 0xFD, 0x80, 0x00]
      let fcs = 2_500_000_000'u32
      for k in 0 ..< 4:
        frame.add(byte((fcs shr (8 * k)) and 0xff'u32))
      let codec = makeCodec(ccZstd)
      var limited = defaultCodecOptions()
      limited.maxDecompressedSize = 1024'u64
      expect PackitLimitError:
        discard codec.decompress(frame, limited)
      var noLimit = defaultCodecOptions()
      expect PackitCodecError:
        discard codec.decompress(frame, noLimit)

    test "decompressToSink and stream APIs roundtrip":
      let codec = makeCodec(ccZstd)
      let payload = bytes("streamed zstd payload with some repetition repetition")
      let comp = codec.compress(payload)
      var got: seq[byte] = @[]
      let sink: DataSink = proc(chunk: openArray[byte]) =
        if chunk.len > 0:
          got.add(chunk)
      check codec.decompressToSink(comp, sink) == uint64(payload.len)
      check got == payload

      let src = newStringStream(asString(payload))
      let dst = newStringStream()
      codec.compressStream(src, dst)
      check dst.data.len > 0
      dst.setPosition(0)
      let back = newStringStream()
      codec.decompressStream(dst, back)
      check back.data == asString(payload)

    test "ZIP method 93 write/read roundtrip":
      let zipPath = getTempDir() / "packit_zstd.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      var payload = bytes("zstd zip payload ")
      for i in 0 ..< 2000:
        payload.add(bytes("repeat-"))

      var w = newZipFileWriter(zipPath,
        ZipWriteOptions(compression: ccZstd, level: CompressionLevel(3), comment: ""))
      w.addEntry("data.txt", payload, compression = ccZstd)
      w.addEntry("plain.txt", bytes("store me"), compression = ccStore)
      w.close()

      var z = openZipFile(zipPath)
      check z.entryCount() == 2
      check z.getEntry("data.txt").codec == ccZstd
      check z.readEntryData("data.txt") == payload
      check asString(z.readEntryData("plain.txt")) == "store me"
      z.close()

    test "in-place append over a zstd archive":
      let zipPath = getTempDir() / "packit_zstd_splice.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      var w = newZipFileWriter(zipPath)
      w.addEntry("a.txt", bytes("first zstd"), compression = ccZstd)
      w.close()

      var aw = openZipAppendWriter(zipPath)
      aw.addEntry("b.txt", bytes("second zstd"), compression = ccZstd)
      aw.close()

      var z = openZipFile(zipPath)
      check z.entryCount() == 2
      check asString(z.readEntryData("a.txt")) == "first zstd"
      check asString(z.readEntryData("b.txt")) == "second zstd"
      z.close()
  else:
    test "ccZstd is unsupported without -d:packitZstd":
      var raised = false
      try:
        discard makeCodec(ccZstd)
      except PackitUnsupportedError as e:
        raised = true
        check e.msg.contains("packitZstd")
      check raised
