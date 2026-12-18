## I/O helpers for packit.
##
## Provides little-endian primitives, in-memory cursor readers/writers,
## and small utilities used by containers and codecs.

import std/streams
import std/os
import ./errors
import ./codecs/crc32_fast

type
  ByteReader* = object
    ## Simple cursor over an immutable byte buffer.
    data*: seq[byte]
    pos*: int

  ByteWriter* = object
    ## Growable in-memory byte buffer.
    data*: seq[byte]

proc initByteReader*(data: sink seq[byte]): ByteReader =
  ## Create a reader over `data`.
  ByteReader(data: data, pos: 0)

proc initByteWriter*(initialCap: int = 0): ByteWriter =
  ## Create an empty writer.
  if initialCap > 0:
    result = ByteWriter(data: newSeqOfCap[byte](initialCap))
  else:
    result = ByteWriter(data: @[])

proc eof*(r: ByteReader): bool {.inline.} =
  r.pos >= r.data.len

proc remaining*(r: ByteReader): int {.inline.} =
  max(0, r.data.len - r.pos)

proc canRead*(r: ByteReader; n: int): bool {.inline.} =
  n >= 0 and r.pos + n <= r.data.len

proc readU8*(r: var ByteReader): uint8 =
  if not r.canRead(1):
    raise packitFormat("Unexpected end of data while reading u8")
  result = r.data[r.pos]
  inc r.pos

proc peekU8*(r: ByteReader; offset: int = 0): uint8 =
  let idx = r.pos + offset
  if idx < 0 or idx >= r.data.len:
    raise packitFormat("Peek out of range")
  r.data[idx]

proc readBytes*(r: var ByteReader; n: int): seq[byte] =
  if n < 0 or not r.canRead(n):
    raise packitFormat("Unexpected end of data while reading bytes")
  if n == 0:
    return @[]
  result = newSeq[byte](n)
  copyMem(addr result[0], addr r.data[r.pos], n)
  inc r.pos, n

proc skip*(r: var ByteReader; n: int) =
  if n < 0 or not r.canRead(n):
    raise packitFormat("Unexpected end of data while skipping bytes")
  inc r.pos, n

proc readU16LE*(r: var ByteReader): uint16 =
  if not r.canRead(2):
    raise packitFormat("Unexpected end of data while reading u16")
  let p = r.pos
  result = uint16(r.data[p]) or (uint16(r.data[p + 1]) shl 8)
  inc r.pos, 2

proc readU32LE*(r: var ByteReader): uint32 =
  if not r.canRead(4):
    raise packitFormat("Unexpected end of data while reading u32")
  let p = r.pos
  result = uint32(r.data[p]) or (uint32(r.data[p + 1]) shl 8) or
           (uint32(r.data[p + 2]) shl 16) or (uint32(r.data[p + 3]) shl 24)
  inc r.pos, 4

proc readU64LE*(r: var ByteReader): uint64 =
  if not r.canRead(8):
    raise packitFormat("Unexpected end of data while reading u64")
  let p = r.pos
  result = 0'u64
  for i in 0 .. 7:
    result = result or (uint64(r.data[p + i]) shl (8 * i))
  inc r.pos, 8

proc readStr*(r: var ByteReader; n: int): string =
  if n < 0 or not r.canRead(n):
    raise packitFormat("Unexpected end of data while reading string")
  if n == 0:
    return ""
  result = newString(n)
  copyMem(addr result[0], addr r.data[r.pos], n)
  inc r.pos, n

proc writeU8*(w: var ByteWriter; v: uint8) {.inline.} =
  w.data.add(v)

proc writeBytes*(w: var ByteWriter; b: openArray[byte]) =
  if b.len > 0:
    let start = w.data.len
    w.data.setLen(start + b.len)
    copyMem(addr w.data[start], unsafeAddr b[0], b.len)

proc writeStr*(w: var ByteWriter; s: string) =
  if s.len > 0:
    let start = w.data.len
    w.data.setLen(start + s.len)
    copyMem(addr w.data[start], unsafeAddr s[0], s.len)

proc writeU16LE*(w: var ByteWriter; v: uint16) =
  w.data.add(byte(v and 0xff'u16))
  w.data.add(byte((v shr 8) and 0xff'u16))

proc writeU32LE*(w: var ByteWriter; v: uint32) =
  w.data.add(byte(v and 0xff'u32))
  w.data.add(byte((v shr 8) and 0xff'u32))
  w.data.add(byte((v shr 16) and 0xff'u32))
  w.data.add(byte((v shr 24) and 0xff'u32))

proc writeU64LE*(w: var ByteWriter; v: uint64) =
  for i in 0 .. 7:
    w.data.add(byte((v shr (8 * i)) and 0xff'u64))

proc len*(w: ByteWriter): int {.inline.} = w.data.len

proc toSeq*(s: string): seq[byte] =
  ## Convert a string to bytes (raw).
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc toString*(b: openArray[byte]): string =
  ## Convert bytes to a string (raw).
  result = newString(b.len)
  if b.len > 0:
    copyMem(addr result[0], unsafeAddr b[0], b.len)

# --- CRC32 (IEEE 802.3 / zip) ---

const
  Crc32Poly = 0xedb88320'u32

proc makeCrc32Tables(): array[8, array[256, uint32]] =
  for i in 0'u32 .. 255'u32:
    var c = i
    for _ in 0 .. 7:
      if (c and 1'u32) != 0'u32:
        c = Crc32Poly xor (c shr 1)
      else:
        c = c shr 1
    result[0][i] = c
  for i in 0 .. 255:
    var c = result[0][i]
    for k in 1 .. 7:
      c = result[0][int(c and 0xff'u32)] xor (c shr 8)
      result[k][i] = c

const Crc32Tables* = makeCrc32Tables()
const Crc32Table* = Crc32Tables[0]

when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
  # Fast CRC via vendored/system libdeflate (same build selection as
  # the deflate codec in libdeflate_deflate.nim). Declared here to
  # avoid an io -> codecs import cycle.
  when defined(packitLibdeflateSystem):
    when defined(windows):
      {.passL: "libdeflate.lib".}
    else:
      {.passL: "-ldeflate".}
  else:
    const libdeflateRoot = currentSourcePath().parentDir() & "/third_party/libdeflate"
    {.passC: "-I" & libdeflateRoot.}
    {.compile: "third_party/libdeflate/lib/crc32.c".}
    when defined(amd64) or defined(i386):
      {.compile: "third_party/libdeflate/lib/x86/cpu_features.c".}
    elif defined(arm64) or defined(arm):
      {.compile: "third_party/libdeflate/lib/arm/cpu_features.c".}
  proc cLibdeflateCrc32(crc: cuint; buf: ptr byte; len: csize_t): cuint
    {.cdecl, importc: "libdeflate_crc32", header: "libdeflate.h".}

proc crc32Feed*(c: uint32; data: openArray[byte]): uint32 =
  ## Feed bytes into a raw (unfinalized) CRC32 state (slicing-by-8).
  result = c
  var i = 0
  let n = data.len
  while i + 8 <= n:
    let b0 = result xor (uint32(data[i]) or (uint32(data[i + 1]) shl 8) or
                         (uint32(data[i + 2]) shl 16) or (uint32(data[i + 3]) shl 24))
    let b1 = uint32(data[i + 4]) or (uint32(data[i + 5]) shl 8) or
             (uint32(data[i + 6]) shl 16) or (uint32(data[i + 7]) shl 24)
    result = Crc32Tables[7][int(b0 and 0xff'u32)] xor
             Crc32Tables[6][int((b0 shr 8) and 0xff'u32)] xor
             Crc32Tables[5][int((b0 shr 16) and 0xff'u32)] xor
             Crc32Tables[4][int((b0 shr 24) and 0xff'u32)] xor
             Crc32Tables[3][int(b1 and 0xff'u32)] xor
             Crc32Tables[2][int((b1 shr 8) and 0xff'u32)] xor
             Crc32Tables[1][int((b1 shr 16) and 0xff'u32)] xor
             Crc32Tables[0][int((b1 shr 24) and 0xff'u32)]
    inc(i, 8)
  while i < n:
    result = Crc32Tables[0][int((result xor uint32(data[i])) and 0xff'u32)] xor (result shr 8)
    inc i

{.push checks: off, raises: [].}
proc crc32*(data: openArray[byte]; start: uint32 = 0'u32): uint32 =
  ## Compute CRC-32 over `data`, optionally continuing from `start`.
  ## The returned value is the standard zip CRC32 (finalized).
  ##
  ## Prefers the hardware folding path (PCLMULQDQ/SSE4.1/VPCLMULQDQ,
  ## detected at runtime) for >=16 bytes; otherwise falls back to
  ## libdeflate_crc32 when that backend is enabled (`-d:packitLibdeflate`
  ## or `-d:packitLibdeflateSystem`), or slicing-by-8 in the default build.
  var c = not start
  if crc32HardwareAvailable() and data.len >= 16:
    c = crc32HardwareFeed(c, data)
  else:
    when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
      let ptrArg = if data.len == 0: nil else: unsafeAddr data[0]
      return uint32(cLibdeflateCrc32(cuint(start), ptrArg, csize_t(data.len)))
    else:
      c = crc32Feed(c, data)
  result = not c

{.pop.}

const Adler32Mod = 65521'u32

proc adler32*(data: openArray[byte]; start: uint32 = 1'u32): uint32 =
  ## Compute the Adler-32 checksum (used by zlib streams).
  var a = start and 0xffff'u32
  var b = (start shr 16) and 0xffff'u32
  var i = 0
  while i < data.len:
    # Process in blocks small enough to avoid 32-bit overflow before modulo.
    let stop = min(i + 5552, data.len)
    while i < stop:
      a += uint32(data[i])
      b += a
      inc i
    a = a mod Adler32Mod
    b = b mod Adler32Mod
  result = (b shl 16) or a

{.push checks: off, raises: [].}
proc crc32Update*(state: uint32; data: openArray[byte]): uint32 =
  ## Update a running CRC32 state (already finalized form) with more data.
  ## This allows chunked computation: `crc32Update(crc32(chunk1), chunk2)`.
  if data.len == 0:
    return state
  if crc32HardwareAvailable() and data.len >= 16:
    return not crc32HardwareFeed(not state, data)
  when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
    result = uint32(cLibdeflateCrc32(cuint(state), unsafeAddr data[0],
                                     csize_t(data.len)))
  else:
    var c = not state
    c = crc32Feed(c, data)
    not c

{.pop.}

proc crc32Init*(): uint32 {.inline.} =
  ## Initial raw CRC32 state (not finalized).
  0xffffffff'u32

proc crc32Finish*(c: uint32): uint32 {.inline.} =
  ## Finalize a raw CRC32 state.
  not c

# --- Stream helpers ---

proc readAllBytes*(s: Stream): seq[byte] =
  ## Read all remaining bytes from a std/streams Stream.
  if s.isNil:
    raise packitIO("Stream is nil")
  const chunkSize = 64 * 1024
  var buf {.noinit.}: array[chunkSize, byte]
  result = @[]
  while true:
    let n = s.readData(addr buf[0], chunkSize)
    if n <= 0:
      break
    let start = result.len
    let oldLen = result.len
    result.setLen(oldLen + n)
    copyMem(addr result[start], addr buf[0], n)

proc readFileBytes*(path: string): seq[byte] =
  ## Read a whole file into memory with a single allocation when possible.
  var s = newFileStream(path, fmRead)
  if s.isNil:
    raise packitIO("Cannot open file for reading: " & path)
  try:
    # Fast path: known file size.
    let size = getFileSize(path)
    if size < 0:
      return readAllBytes(s)
    if size > int.high.int64:
      raise packitLimit("File too large to read into memory: " & path)
    let n = int(size)
    if n == 0:
      return @[]
    result = newSeq[byte](n)
    var readTotal = 0
    while readTotal < n:
      let m = s.readData(addr result[readTotal], n - readTotal)
      if m <= 0:
        raise packitIO("Unexpected end of file while reading: " & path)
      inc readTotal, m
  finally:
    s.close()

proc readFileRange*(path: string; offset: int64; nbytes: int): seq[byte] =
  ## Read a byte range from a file (seek + read). Used for lazy ZIP access.
  if nbytes < 0:
    raise packitIO("Negative read size")
  if nbytes == 0:
    return @[]
  var s = newFileStream(path, fmRead)
  if s.isNil:
    raise packitIO("Cannot open file for reading: " & path)
  try:
    s.setPosition(int(offset))
    result = newSeq[byte](nbytes)
    var readTotal = 0
    while readTotal < nbytes:
      let m = s.readData(addr result[readTotal], nbytes - readTotal)
      if m <= 0:
        raise packitIO("Unexpected end of file while reading range: " & path)
      inc readTotal, m
  finally:
    s.close()

proc writeAllBytes*(s: Stream; data: ptr UncheckedArray[byte]; nbytes: int) =
  ## Write bytes to a std/streams Stream.
  if s.isNil:
    raise packitIO("Stream is nil")
  if nbytes <= 0:
    return
  s.writeData(unsafeAddr data[0], nbytes)

proc writeAllBytes*(s: Stream; data: seq[byte]) =
  ## Write all bytes to a std/streams Stream (no extra full-buffer copy).
  if data.len == 0: return
  if s.isNil:
    raise packitIO("Stream is nil")
  writeAllBytes(s, cast[ptr UncheckedArray[byte]](unsafeAddr data[0]), data.len)

proc writeAllBytes*(s: Stream; data: openArray[byte]) =
  ## Write all bytes to a std/streams Stream.
  if data.len == 0:
    return
  var tmp = newSeq[byte](data.len)
  copyMem(addr tmp[0], unsafeAddr data[0], data.len)
  writeAllBytes(s, tmp)
