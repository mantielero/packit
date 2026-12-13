## Deterministic fuzz-style smoke tests for the ZIP parser and inflate path.
##
## The goal is not exhaustive fuzzing: it is to verify that malformed input
## never crashes the process with a Defect and that failures are clean
## PackitError exceptions.

import std/unittest
import std/streams
import packit

proc bytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc asBytes(s: string): seq[byte] = bytes(s)

proc makeValidZip(): seq[byte] =
  let outStream = newStringStream()
  var w = newZipWriter(outStream)
  w.addEntry("a.txt", asBytes("hello fuzz world"))
  w.addEntry("dir/b.bin", asBytes("0123456789" & "abcdefghij"), compression = ccDeflate)
  w.addEntry("empty.txt", asBytes(""))
  w.close()
  result = asBytes(outStream.data)

proc xorshift32(state: var uint32): uint32 =
  var x = state
  x = x xor (x shl 13)
  x = x xor (x shr 17)
  x = x xor (x shl 5)
  state = x
  x

proc exerciseZip(data: seq[byte]) =
  ## Parse and read entries, tolerating clean packit errors.
  var opts = defaultZipReadOptions()
  opts.maxEntryDecompressed = 1_000_000'u64
  opts.maxCompressionRatio = 1000'u32
  opts.maxTotalDecompressed = 4_000_000'u64
  try:
    var z = openZipBytes(data, opts)
    for i in 0 ..< z.entryCount():
      try:
        discard z.readEntryData(i)
      except PackitError:
        discard
      try:
        let sinkStream = newStringStream()
        discard z.readEntryTo(i, sinkStream)
      except PackitError:
        discard
    z.close()
  except PackitError:
    discard

suite "fuzz smoke":
  test "mutated archives fail cleanly and never hang":
    let valid = makeValidZip()
    var state = 0x12345678'u32
    for iter in 0 ..< 400:
      var mutated = valid
      let mutations = 1 + int(xorshift32(state) mod 6)
      for _ in 0 ..< mutations:
        let pos = int(xorshift32(state) mod uint32(mutated.len))
        mutated[pos] = byte(xorshift32(state) and 0xff'u32)
      exerciseZip(mutated)

  test "truncated archives fail cleanly at every length":
    let valid = makeValidZip()
    for n in 0 ..< valid.len:
      exerciseZip(valid[0 ..< n])

  test "random bytes do not crash the parser":
    var state = 0xdeadbeef'u32
    for _ in 0 ..< 100:
      let n = int(xorshift32(state) mod 512)
      var data = newSeq[byte](n)
      for i in 0 ..< n:
        data[i] = byte(xorshift32(state) and 0xff'u32)
      exerciseZip(data)
