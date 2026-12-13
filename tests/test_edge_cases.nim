import std/unittest
import std/os
import std/streams
import packit
import helpers/zip_test_utils

suite "security and corruption edge cases":
  test "extractAll rejects path traversal":
    let base = makeSimpleZipBytes("safe.txt", "ok")
    var crafted = base
    let needle = bytes("safe.txt")
    let bad = bytes("../evilt") # 8 bytes
    var pos = 0
    var replaced = 0
    while true:
      let p = findBytes(crafted, needle, pos)
      if p < 0: break
      for i in 0 ..< bad.len:
        crafted[p + i] = bad[i]
      inc replaced
      pos = p + bad.len
    check replaced >= 1
    let z = openZipBytes(crafted)
    withTempDir(proc(dir: string) =
      expect PackitFormatError:
        z.extractAll(dir)
    )

  test "extractAll rejects absolute paths":
    let base = makeSimpleZipBytes("safe.txt", "ok")
    var crafted = base
    let needle = bytes("safe.txt")
    let bad = bytes("/etc/pwt") # 8 bytes
    var pos = 0
    var replaced = 0
    while true:
      let p = findBytes(crafted, needle, pos)
      if p < 0: break
      for i in 0 ..< bad.len:
        crafted[p + i] = bad[i]
      inc replaced
      pos = p + bad.len
    check replaced >= 1
    let z = openZipBytes(crafted)
    withTempDir(proc(dir: string) =
      expect PackitFormatError:
        z.extractAll(dir)
    )

  test "extractAll rejects backslash traversal":
    let base = makeSimpleZipBytes("safe.txt", "ok")
    var crafted = base
    let needle = bytes("safe.txt")
    let bad = bytes("..\\evilx") # 8 bytes
    var pos = 0
    var replaced = 0
    while true:
      let p = findBytes(crafted, needle, pos)
      if p < 0: break
      for i in 0 ..< bad.len:
        crafted[p + i] = bad[i]
      inc replaced
      pos = p + bad.len
    check replaced >= 1
    let z = openZipBytes(crafted)
    withTempDir(proc(dir: string) =
      expect PackitFormatError:
        z.extractAll(dir)
    )

  test "corrupt deflate stream raises clean error":
    let data = makeSimpleZipBytes("a.txt", "hello hello hello hello hello", ccDeflate)
    # Corrupt several bytes near the payload area to force decode/CRC failure.
    var bad = data
    let mid = bad.len div 2
    for off in [0, 1, 2, 3, 5, 8, 13]:
      let idx = min(bad.len - 1, mid + off)
      bad[idx] = byte(bad[idx] xor 0xff)
    var raised = false
    try:
      let z = openZipBytes(bad)
      discard z.readEntryData("a.txt")
    except PackitError:
      raised = true
    except CatchableError:
      raised = false
    check raised

  test "truncated zip at random cut points fails cleanly":
    let valid = makeSimpleZipBytes("hello.txt", "Hello from truncation test", ccDeflate)
    # deterministic sample of cut points
    var cuts: seq[int] = @[0, 1, 2, 4, 10]
    var i = valid.len - 1
    while i > 0 and cuts.len < 30:
      cuts.add(i)
      i = i - 7
    for cut in cuts:
      if cut >= valid.len: continue
      let sliced = truncateBytes(valid, cut)
      var okClean = false
      try:
        let z = openZipBytes(sliced)
        for e in z.getEntries():
          if e.kind == ekFile:
            discard z.readEntryData(e.name)
        # An empty/partial parse may happen only in rare tolerant cases; that's not a crash.
        okClean = true
      except PackitError:
        okClean = true
      except CatchableError:
        okClean = false
      check okClean
