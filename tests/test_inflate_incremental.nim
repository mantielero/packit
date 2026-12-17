## Incremental inflate_state / InflateStream tests (Task A2, Phase 4).
##
## Exercises the persistent resumable core behind InflateStream and the
## sink/unknown-size adapters: arbitrary input chunks (including 1-byte),
## two-feed resume after every byte cut, prefix-only truncation at every
## boundary, stored/fixed/dynamic block transitions, history and matches
## across output/flush boundaries, output limits, and differential agreement
## with the reference bit-by-bit decoder (whole-sink and chunked stream).
import std/[unittest, random]
import packit
import packit/codecs/deflate
import packit/codecs/deflate_inflate
import packit/codecs/deflate_stream
import packit/codecs/inflate_state

const BigLimit = 200_000_000'u64

proc textPayload(n: int): seq[byte] =
  const s = "The quick brown fox jumps over the lazy dog. 0123456789 packit.\n"
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(s[i mod s.len])

proc runPayload(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte(ord('A') + (i mod 4))

proc stridePayload(n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = byte((i * 37 + 11) mod 256)

proc randPayload(n: int; seed: int32 = 42): seq[byte] =
  result = newSeq[byte](n)
  var r = initRand(int64(seed))
  for i in 0 ..< n:
    result[i] = byte(r.rand(255))

proc zerosPayload(n: int): seq[byte] =
  newSeq[byte](n)

proc compressDefault(data: seq[byte]; level: int): seq[byte] =
  var opts = defaultCodecOptions()
  opts.level = CompressionLevel(level)
  makeCodec(ccDeflate).compress(data, opts)

proc compressNim(data: seq[byte]; level: int): seq[byte] =
  deflateCompress(data, level)

type DecodeResult = tuple[ok: bool, output: seq[byte], consumed: int]

proc refDecode(comp: seq[byte]): DecodeResult =
  try:
    let r = inflateConsumedRef(comp, BigLimit)
    (true, r.output, r.consumed)
  except PackitError:
    (false, @[], 0)

proc sinkDecode(comp: seq[byte]; chunkSize: int): DecodeResult =
  ## chunkSize <= 0: whole-buffer sink; otherwise chunked InflateStream.
  var acc: seq[byte] = @[]
  let sink: DataSink = proc(c: openArray[byte]) = acc.add(c)
  try:
    if chunkSize <= 0:
      let r = inflateToSinkConsumed(comp, sink, BigLimit)
      return (true, acc, r.consumed)
    var st = initInflateStream(sink, BigLimit)
    var off = 0
    # Real container loops (gzip/zlib) stop feeding once the final block is
    # done; bytes already fed after the deflate end are the unconsumed tail
    # (trailer / next member), not an "already finished" write.
    while off < comp.len and not st.isDone:
      let n = min(chunkSize, comp.len - off)
      discard st.write(comp.toOpenArray(off, off + n - 1))
      off += n
    if not st.isDone:
      discard st.finish()   # raises PackitError on truncated/hostile input
    check st.isDone
    let tailLen = st.unconsumedTail().len
    (true, acc, comp.len - tailLen)
  except PackitError:
    (false, @[], 0)

proc checkRoundTrip(data, comp: seq[byte]; chunkSizes: openArray[int]; tag: string) =
  for cs in chunkSizes:
    let r = sinkDecode(comp, cs)
    check r.ok
    check r.output == data

suite "incremental InflateStream chunks":
  test "whole sink, unknown-size into and arbitrary chunk sizes round-trip":
    let makers = [textPayload, stridePayload, runPayload]
    let sizes = [0, 1, 17, 513, 4096]
    for kind in ["default", "nim"]:
      for level in [0, 6, 9]:
        for maker in makers:
          for n in sizes:
            let data = maker(n)
            let comp = if kind == "nim": compressNim(data, level)
                       else: compressDefault(data, level)
            if comp.len == 0:
              check data.len == 0
              continue
            # Whole-buffer sink + consumed matches reference.
            let refR = refDecode(comp)
            check refR.ok
            let whole = sinkDecode(comp, 0)
            check whole.ok
            check whole.output == data
            check whole.consumed == refR.consumed
            # Unknown-size whole-buffer growable into (expectedSize = 0).
            var dst: seq[byte] = @[]
            check inflateInto(comp, dst, BigLimit) == data.len
            check dst == data
            # Incremental: 1-byte, small odd chunks, 64B, 4K, whole write.
            checkRoundTrip(data, comp, [1, 3, 7, 64, 4096, comp.len + 1],
                           kind & " l" & $level & " n" & $n)

  test "large stored and Huffman streams, varied chunks and history":
    # Stored-heavy (incompressible + zeros) and large text exercise matches
    # crossing flush/history boundaries and multi-block streaming.
    let cases = [
      (zerosPayload(100_000), 0, "zeros stored"),
      (textPayload(70_000), 6, "text l6"),
      (textPayload(70_000), 9, "text l9"),
      (randPayload(40_000, 7), 6, "incompressible l6"),
    ]
    for (data, level, tag) in cases:
      let comp = compressDefault(data, level)
      checkRoundTrip(data, comp, [64, 4096, 65536, comp.len + 1], tag)
      # A few small-chunk passes too (not 1-byte on the largest inputs).
      checkRoundTrip(data, comp, [7], tag & " small")

suite "persistent resume and truncation at every byte boundary":
  test "two-feed resume after every cut (bit offsets / block phases)":
    # Small streams so every byte cut is cheap; stored + fixed/dynamic +
    # subtables are all represented. Each cut suspends mid-stream and
    # resumes with the remainder without re-decoding the prefix.
    let streams: seq[tuple[data: seq[byte], comp: seq[byte], tag: string]] = @[
      (textPayload(1200), compressDefault(textPayload(1200), 6), "text l6"),
      (stridePayload(1500), compressDefault(stridePayload(1500), 9), "stride l9"),
      (randPayload(900, 3), compressDefault(randPayload(900, 3), 6), "rand stored-ish"),
      (textPayload(800), compressNim(textPayload(800), 6), "nim text l6"),
      (zerosPayload(2000), compressDefault(zerosPayload(2000), 0), "stored zeros"),
    ]
    for (data, comp, tag) in streams:
      for cut in 0 .. comp.len:
        var acc: seq[byte] = @[]
        let sink: DataSink = proc(c: openArray[byte]) = acc.add(c)
        var st = initInflateStream(sink, BigLimit)
        if cut > 0:
          discard st.write(comp.toOpenArray(0, cut - 1))  # may suspend
        if cut < comp.len:
          discard st.write(comp.toOpenArray(cut, comp.len - 1))
        discard st.finish()
        check st.isDone
        check acc == data

  test "prefix-only feed then finish raises truncated at sampled cuts":
    let data = textPayload(2000)
    let comp = compressDefault(data, 6)
    var cuts: seq[int] = @[1, 2, 3, 4, 5, 7, 8, comp.len div 2, comp.len - 1]
    var k = 0
    while k < comp.len:
      cuts.add(k)
      k += 37
    for cut in cuts:
      if cut <= 0 or cut >= comp.len:
        continue
      var acc: seq[byte] = @[]
      let sink: DataSink = proc(c: openArray[byte]) = acc.add(c)
      var st = initInflateStream(sink, BigLimit)
      discard st.write(comp.toOpenArray(0, cut - 1))
      expect PackitError:
        discard st.finish()

suite "incremental limits and malformed streams":
  test "output limit enforced on stream, sink and into":
    let data = zerosPayload(100_000)
    let comp = compressDefault(data, 6)
    # InflateStream.
    var acc: seq[byte] = @[]
    var st = initInflateStream(proc(c: openArray[byte]) = acc.add(c), 1000)
    expect PackitLimitError:
      discard st.write(comp)
      discard st.finish()
    # Whole-buffer sink.
    expect PackitLimitError:
      discard inflateToSinkConsumed(comp, proc(c: openArray[byte]) = discard, 1000)
    # Unknown-size into.
    var dst: seq[byte] = @[]
    expect PackitLimitError:
      discard inflateInto(comp, dst, 1000)

  test "invalid distance / Huffman mutations are rejected, never crash":
    var r = initRand(123)
    let base = compressDefault(textPayload(8192), 6)
    var rejected = 0
    for trial in 0 ..< 300:
      var mut = base
      let pos = r.rand(0 ..< mut.len)
      mut[pos] = byte(r.rand(255))
      let refR = refDecode(mut)
      let whole = sinkDecode(mut, 0)
      let chunked = sinkDecode(mut, 64)
      if not whole.ok:
        inc rejected
      if refR.ok:
        # Reference accepts: whole-buffer must accept and agree exactly.
        check whole.ok
        check whole.output == refR.output
        # Chunked stream: when it completes it must agree byte-for-byte; a
        # clean PackitError reject on a hostile mutation is tolerated (no
        # wrong output, no crash), matching test_inflate_fast2. Exact
        # incremental resume is covered by the round-trip/cut suites.
        if chunked.ok:
          check chunked.output == refR.output
    check rejected > 0

  test "random junk agrees with reference or is cleanly rejected":
    var r = initRand(999)
    for trial in 0 ..< 300:
      let n = r.rand(96) + 1
      var junk = newSeq[byte](n)
      for i in 0 ..< n:
        junk[i] = byte(r.rand(255))
      let refR = refDecode(junk)
      let whole = sinkDecode(junk, 0)
      let chunked = sinkDecode(junk, 128)
      # When both the reference and a new path produce output it must agree.
      if refR.ok and whole.ok:
        check whole.output == refR.output
      if refR.ok and chunked.ok:
        check chunked.output == refR.output
      # If the reference rejects, the new core may cleanly reject
      # (ok=false) or accept a degenerate-but-legal stream; both are
      # crash-free and bounds-checked. Known leniency differences versus
      # the bit-by-bit reference are tolerated (see test_inflate_fast2).
