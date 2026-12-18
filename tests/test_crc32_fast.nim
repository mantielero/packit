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

  test "all available hardware kernels match the reference for all alignments":
    if not crc32HardwareAvailable():
      check true
    else:
      let has256 = crc32VpclmulAvailable()
      let has512 = crc32Vpclmul512Available()
      echo "    vpclmulqdq/avx2 kernel: ", has256,
           " vpclmulqdq/avx512 kernel: ", has512
      var data = newSeq[byte](300000 + 64)
      var x = 0x12345678'u32
      for i in 0 ..< data.len:
        x = x * 1664525'u32 + 1013904223'u32
        data[i] = byte(x shr 24)
      template both(piece: untyped) =
        let want = not crc32Feed(not 0'u32, piece)
        check (not crc32HardwareFeed(not 0'u32, piece)) == want
        check (not crc32HardwareFeed128(not 0'u32, piece)) == want
        if has256:
          check (not crc32HardwareFeed256(not 0'u32, piece)) == want
        if has512:
          check (not crc32HardwareFeed512(not 0'u32, piece)) == want
        let seeded = not crc32Feed(0xdeadbeef'u32, piece)
        check (not crc32HardwareFeed(0xdeadbeef'u32, piece)) == seeded
        check (not crc32HardwareFeed128(0xdeadbeef'u32, piece)) == seeded
        if has256:
          check (not crc32HardwareFeed256(0xdeadbeef'u32, piece)) == seeded
        if has512:
          check (not crc32HardwareFeed512(0xdeadbeef'u32, piece)) == seeded
      # Every length 16..600 at several misalignments.
      for off in [0, 1, 7, 15, 16, 31, 33]:
        for n in 16 .. 600:
          both(data.toOpenArray(off, off + n - 1))
      # Larger lengths around the 8*VL / 16*VL loop boundaries.
      for off in [0, 3, 16, 17, 31]:
        for n in [1023, 1024, 1025, 2047, 2048, 2049, 4095, 4096, 4097,
                  8191, 8192, 8193, 65535, 65536, 65537, 65567, 100001,
                  200003, 300000]:
          both(data.toOpenArray(off, off + n - 1))
      # Misaligned large inputs take the alignment prologue (> 64 KiB).
      for off in 1 .. 40:
        both(data.toOpenArray(off, off + 140000 - 1))
      # Chunked feeding gives the same state as one shot.
      var c = not 0'u32
      var pos = 0
      var step = 17
      while pos < 250000:
        let n = min(step, 250000 - pos)
        c = if n >= 16: crc32HardwareFeed(c, data.toOpenArray(pos, pos + n - 1))
            else: crc32Feed(c, data.toOpenArray(pos, pos + n - 1))
        pos += n
        step = step * 3 div 2 + 1
        if step > 70000: step = 19
      check (not c) == not crc32Feed(not 0'u32, data.toOpenArray(0, 249999))
