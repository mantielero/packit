## ZIP encryption tests: ZipCrypto (pure Nim) + WinZip AES (optional).
##
## ZipCrypto needs no build flag. AES tests only run with
## `-d:packitAes`; without it they assert the unsupported path.

import std/unittest
import std/os
import std/streams
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc encryptedPayload(): seq[byte] =
  result = bytes("zipcrypto end-to-end payload ")
  for i in 0 ..< 1000:
    result.add(bytes("abc-"))

suite "ZipCrypto encryption":
  test "write/read roundtrip with deflate and store":
    let zipPath = getTempDir() / "packit_zipcrypto.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    let payload = encryptedPayload()

    var wopts = defaultZipWriteOptions()
    wopts.encryption = encZipCrypto
    wopts.password = "s3cret"
    var w = newZipFileWriter(zipPath, wopts)
    w.addEntry("data.txt", payload, compression = ccDeflate)
    w.addEntry("stored.txt", bytes("stored secret"), compression = ccStore)
    w.addDir("folder/")
    w.close()

    var ropts = defaultZipReadOptions()
    ropts.password = "s3cret"
    var z = openZipFile(zipPath, ropts)
    check z.entryCount() == 3
    check z.readEntryData("data.txt") == payload
    check asString(z.readEntryData("stored.txt")) == "stored secret"
    check z.readEntryData("folder/").len == 0
    # Streaming read honours encryption too.
    let outStream = newStringStream()
    check z.readEntryTo("data.txt", outStream) == uint64(payload.len)
    check outStream.data == asString(payload)
    z.close()

  test "wrong password raises PackitAuthError; missing password is unsupported":
    let zipPath = getTempDir() / "packit_zipcrypto_pw.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var wopts = defaultZipWriteOptions()
    wopts.encryption = encZipCrypto
    wopts.password = "right"
    var w = newZipFileWriter(zipPath, wopts)
    w.addEntry("a.txt", bytes("secret"), compression = ccDeflate)
    w.close()

    var wrongOpts = defaultZipReadOptions()
    wrongOpts.password = "wrong"
    var z = openZipFile(zipPath, wrongOpts)
    var authRaised = false
    try:
      discard z.readEntryData("a.txt")
    except PackitAuthError:
      authRaised = true
    check authRaised
    z.close()

    var z2 = openZipFile(zipPath)
    var unsupportedRaised = false
    try:
      discard z2.readEntryData("a.txt")
    except PackitUnsupportedError:
      unsupportedRaised = true
    check unsupportedRaised
    z2.close()

  test "encrypted write requires a password":
    let zipPath = getTempDir() / "packit_zipcrypto_nopw.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var wopts = defaultZipWriteOptions()
    wopts.encryption = encZipCrypto
    var w = newZipFileWriter(zipPath, wopts)
    var raised = false
    try:
      w.addEntry("a.txt", bytes("x"))
    except PackitUnsupportedError:
      raised = true
    check raised
    w.close()

  test "streaming ZipCrypto roundtrip (deflate + store, chunked)":
    let zipPath = getTempDir() / "packit_zipcrypto_stream.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var payload = bytes("streaming encrypted payload ")
    for i in 0 ..< 3000:
      payload.add(bytes("chunk-"))

    var wopts = defaultZipWriteOptions()
    wopts.encryption = encZipCrypto
    wopts.password = "s3cret"
    var w = newZipFileWriter(zipPath, wopts)
    let e = w.startEntry("data.txt", compression = ccDeflate)
    var off = 0
    while off < payload.len:
      let n = min(997, payload.len - off)
      e.writeEntry(payload.toOpenArray(off, off + n - 1))
      off += n
    discard e.finishEntry()
    let es = w.startEntry("stored.txt", compression = ccStore)
    es.writeEntry(bytes("stored streaming secret"))
    discard es.finishEntry()
    w.close()

    var ropts = defaultZipReadOptions()
    ropts.password = "s3cret"
    var z = openZipFile(zipPath, ropts)
    check z.readEntryData("data.txt") == payload
    check asString(z.readEntryData("stored.txt")) == "stored streaming secret"
    check z.getEntry("data.txt").compressedSize > 12'u64
    z.close()

  test "raw-copy of encrypted entries needs no password and preserves ciphertext":
    let srcZip = getTempDir() / "packit_rawenc_src.zip"
    let dstZip = getTempDir() / "packit_rawenc_dst.zip"
    defer:
      if fileExists(srcZip): removeFile(srcZip)
      if fileExists(dstZip): removeFile(dstZip)
    var payload = bytes("rawcopy encrypted payload ")
    for i in 0 ..< 2000:
      payload.add(bytes("abc-"))

    var wopts = defaultZipWriteOptions()
    wopts.encryption = encZipCrypto
    wopts.password = "s3cret"
    var w = newZipFileWriter(srcZip, wopts)
    w.addEntry("data.txt", payload, compression = ccDeflate)
    w.close()

    # No password on the source reader: raw-copy must not decrypt.
    var zsrc = openZipFile(srcZip)
    var dw = newZipFileWriter(dstZip)
    zsrc.copyEntriesTo(dw)
    dw.close()
    let rawSrc = zsrc.readEntryRaw("data.txt")
    zsrc.close()

    var ropts = defaultZipReadOptions()
    ropts.password = "s3cret"
    var zdst = openZipFile(dstZip, ropts)
    check zdst.readEntryRaw("data.txt") == rawSrc
    check zdst.readEntryData("data.txt") == payload
    zdst.close()

  test "no encryption by default even with a password set":
    let zipPath = getTempDir() / "packit_noenc.zip"
    defer:
      if fileExists(zipPath): removeFile(zipPath)
    var wopts = defaultZipWriteOptions()
    wopts.password = "ignored"
    var w = newZipFileWriter(zipPath, wopts)
    w.addEntry("a.txt", bytes("plain"), compression = ccStore)
    w.close()
    var z = openZipFile(zipPath)
    check asString(z.readEntryData("a.txt")) == "plain"
    z.close()

suite "WinZip AES encryption":
  when defined(packitAes):
    test "streaming AES roundtrip (chunked deflate + store)":
      let zipPath = getTempDir() / "packit_aes_stream.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      var payload = bytes("streaming aes payload ")
      for i in 0 ..< 4000:
        payload.add(bytes("xyz-"))
      var wopts = defaultZipWriteOptions()
      wopts.encryption = encAes
      wopts.password = "S3cretPw"
      var w = newZipFileWriter(zipPath, wopts)
      let e = w.startEntry("data.txt", compression = ccDeflate)
      var off = 0
      while off < payload.len:
        let n = min(733, payload.len - off)
        e.writeEntry(payload.toOpenArray(off, off + n - 1))
        off += n
      discard e.finishEntry()
      let es = w.startEntry("stored.txt", compression = ccStore)
      es.writeEntry(bytes("aes stored streaming"))
      discard es.finishEntry()
      w.close()

      var ropts = defaultZipReadOptions()
      ropts.password = "S3cretPw"
      var z = openZipFile(zipPath, ropts)
      check z.readEntryData("data.txt") == payload
      check asString(z.readEntryData("stored.txt")) == "aes stored streaming"
      z.close()

    test "write/read roundtrip (AES-256)":
      let zipPath = getTempDir() / "packit_aes.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      let payload = encryptedPayload()
      var wopts = defaultZipWriteOptions()
      wopts.encryption = encAes
      wopts.password = "s3cret"
      var w = newZipFileWriter(zipPath, wopts)
      w.addEntry("data.txt", payload, compression = ccDeflate)
      w.close()

      var ropts = defaultZipReadOptions()
      ropts.password = "s3cret"
      var z = openZipFile(zipPath, ropts)
      check z.readEntryData("data.txt") == payload
      z.close()

    const AesDir = currentSourcePath().parentDir() / "data/zip_aes"

    test "reads AES-256 archives created by 7-Zip (deflate + store)":
      let text = bytes(readFile(AesDir / "text.txt"))
      let bin = bytes(readFile(AesDir / "bin.dat"))
      var ropts = defaultZipReadOptions()
      ropts.password = "FixturePw"
      for name in ["aes256.zip", "aes256_store.zip"]:
        var z = openZipFile(AesDir / name, ropts)
        check z.readEntryData("text.txt") == text
        check z.readEntryData("bin.dat") == bin
        z.close()

    test "7-Zip fixture: wrong password and tampered data are rejected":
      var bad = defaultZipReadOptions()
      bad.password = "nope"
      var z = openZipFile(AesDir / "aes256.zip", bad)
      var raised = false
      try:
        discard z.readEntryData("text.txt")
      except PackitAuthError:
        raised = true
      check raised
      z.close()

      var raw = bytes(readFile(AesDir / "aes256_store.zip"))
      # Flip a ciphertext byte inside the first entry (after the local header).
      raw[raw.len div 4] = raw[raw.len div 4] xor 0x55'u8
      var ropts = defaultZipReadOptions()
      ropts.password = "FixturePw"
      var z2 = openZipBytes(raw, ropts)
      raised = false
      try:
        discard z2.readEntryData("text.txt")
        discard z2.readEntryData("bin.dat")
      except PackitAuthError:
        raised = true
      check raised
      z2.close()
  else:
    test "AES write is unsupported without -d:packitAes":
      let zipPath = getTempDir() / "packit_aes_off.zip"
      defer:
        if fileExists(zipPath): removeFile(zipPath)
      var wopts = defaultZipWriteOptions()
      wopts.encryption = encAes
      wopts.password = "s3cret"
      var w = newZipFileWriter(zipPath, wopts)
      var raised = false
      try:
        w.addEntry("a.txt", bytes("x"))
      except PackitUnsupportedError:
        raised = true
      check raised
      w.close()
