## Test helpers for ZIP security/corruption/truncation cases.

import std/os
import std/tempfiles
import std/streams
import std/strutils
import packit

proc bytes*(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asString*(b: seq[byte]): string =
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

proc withTempDir*(body: proc(dir: string)) =
  let dir = createTempDir("packit_sec_", "")
  try:
    body(dir)
  finally:
    removeDir(dir)

proc makeSimpleZipBytes*(name, content: string; compression: CodecKind = ccDeflate): seq[byte] =
  let tmp = getTempDir() / ("packit_helper_" & $getCurrentProcessId() & "_" & name.replace('/', '_') & ".zip")
  defer:
    if fileExists(tmp): removeFile(tmp)
  var w = newZipFileWriter(tmp, ZipWriteOptions(compression: compression, level: CompressionLevel(6)))
  w.addEntry(name, bytes(content), compression = compression)
  w.close()
  let s = newFileStream(tmp, fmRead)
  if s.isNil:
    raise newException(IOError, "cannot open temp zip")
  try:
    result = readAllBytes(s)
  finally:
    s.close()

proc makeZipBytes*(builder: proc(w: ZipWriter)) : seq[byte] =
  let tmp = getTempDir() / ("packit_helper_" & $getCurrentProcessId() & "_build.zip")
  defer:
    if fileExists(tmp): removeFile(tmp)
  var w = newZipFileWriter(tmp)
  builder(w)
  w.close()
  let s = newFileStream(tmp, fmRead)
  if s.isNil:
    raise newException(IOError, "cannot open temp zip")
  try:
    result = readAllBytes(s)
  finally:
    s.close()

proc truncateBytes*(data: seq[byte]; n: int): seq[byte] =
  let m = max(0, min(n, data.len))
  result = data[0 ..< m]

proc mutateByte*(data: seq[byte]; idx: int; value: byte): seq[byte] =
  result = data
  if idx >= 0 and idx < result.len:
    result[idx] = value

proc findBytes*(haystack: seq[byte]; needle: openArray[byte]; start: int = 0): int =
  if needle.len == 0: return start
  var i = max(0, start)
  while i + needle.len <= haystack.len:
    var ok = true
    for j in 0 ..< needle.len:
      if haystack[i + j] != needle[j]:
        ok = false
        break
    if ok: return i
    inc i
  -1

proc patchCentralEntryUncompressedSize*(data: var seq[byte]; entryName: string;
                                        newSize: uint32) =
  ## Rewrite the central-directory uncompressed size of `entryName`.
  ## Used to exercise forged declared sizes without touching payload bytes.
  var i = 0
  while i + 46 <= data.len:
    if data[i] == 0x50'u8 and data[i + 1] == 0x4b'u8 and
       data[i + 2] == 0x01'u8 and data[i + 3] == 0x02'u8:
      let nameLen = int(data[i + 28]) or (int(data[i + 29]) shl 8)
      if i + 46 + nameLen <= data.len:
        var name = newString(nameLen)
        for k in 0 ..< nameLen:
          name[k] = char(data[i + 46 + k])
        if name == entryName:
          for k in 0 ..< 4:
            data[i + 24 + k] = byte((newSize shr (8 * k)) and 0xff'u32)
          return
    inc i
  doAssert false, "central-directory entry not found: " & entryName

proc isInsideBase*(baseDir, candidate: string): bool =
  let normBase = absolutePath(normalizedPath(baseDir))
  let normOut = absolutePath(normalizedPath(candidate))
  normOut == normBase or normOut.startsWith(normBase & DirSep)
