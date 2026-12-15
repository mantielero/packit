## Task D: hardware CRC32 vs portable reference.
##
## The hardware path (PCLMULQDQ folding) must match the slicing-by-8
## reference byte for byte on every length, including continuation
## from a previous state. Skipped (but reported) when the host/compiler
## has no hardware path.
import std/unittest
import packit/io
import packit/codecs/crc32_fast

proc refCrc(data: openArray[byte]; start: uint32 = 0'u32): uint32 =
  var c = not start
  c = crc32Feed(c, data)
  not c

suite "crc32 hardware path":
  test "matches reference across lengths and chunkings":
    if not crc32HardwareAvailable():
      echo "    [SKIP] no hardware CRC32 on this host"
      check true
    else:
      var data = newSeq[byte](70001)
      for i in 0 ..< data.len:
        data[i] = byte((i * 131 + 17) and 0xff)
      # Single-shot lengths around all internal boundaries.
      for n in [0, 1, 2, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128,
                129, 255, 256, 257, 511, 512, 513, 1023, 1024, 1025,
                4096, 16384, 65536, 70001]:
        let piece = data[0 ..< n]
        var c = not 0'u32
        # Contract: hardware handles >=16 bytes; shorter inputs are
        # the caller's fallback (slicing-by-8).
        if n >= 16:
          c = crc32HardwareFeed(c, piece)
        else:
          c = crc32Feed(c, piece)
        check refCrc(piece) == not c
      # Chained states: hardware for a big chunk, reference for the tail.
      var c = not 0'u32
      c = crc32HardwareFeed(c, data[0 ..< 65536])
      c = crc32Feed(c, data[65536 ..< data.len])
      check (not c) == refCrc(data)
