## Standalone LZMA_Alone (`.lzma`) stream writer and decoder.
##
## The 13-byte header carries LZMA properties, dictionary size and
## uncompressed size. Size-known streams stop after the declared byte count;
## unknown-size streams (all-ones size field) terminate with the LZMA
## end-of-stream marker. The encoder buffers fixed 64 KiB chunks so memory is
## bounded and output does not depend on the caller's write chunking.

import std/streams
import ../errors
import ../io
import ./codec_base
import ./lzma_common
import ./lzma_range
import ./lzma_dict
import ./lzma_dec
import ./lzma_enc
import ./xz_input

const
  LzmaStreamChunkSize* = 64 * 1024
  LzmaDecoderModelOverhead = 32'u64 * 1024'u64

type
  LzmaStreamWriter* = object
    output: Stream
    opts: LzmaOptions
    enc: LzmaEncoder
    rc: RangeEncoder
    pending: seq[byte]
    totalInput: uint64
    declaredSize: uint64
    sizeKnown: bool
    finished: bool

proc initLzmaStreamWriter*(output: Stream;
                           opts: LzmaOptions = defaultLzmaOptions()):
                           LzmaStreamWriter =
  ## Initialize a writer and emit the 13-byte `.lzma` header.
  if output.isNil:
    raise packitIO("Output stream is nil")
  if opts.level < 0 or opts.level > 9:
    raise packitFormat("LZMA compression level must be in 0..9")
  if opts.lc < 0 or opts.lc > 8 or opts.lp < 0 or opts.lp > 4 or
      opts.pb < 0 or opts.pb > 4 or opts.lc + opts.lp > LzmaLclpMax:
    raise packitFormat("Invalid LZMA lc/lp/pb properties")
  let dictSize =
    if opts.dictionarySize == 0'u32:
      lzmaDefaultDictionarySize(opts.level)
    else:
      opts.dictionarySize
  if dictSize < LzmaMinDictionarySize or dictSize > LzmaMaxDictionarySize:
    raise packitFormat("LZMA dictionary size out of range (" &
      $LzmaMinDictionarySize & ".." & $LzmaMaxDictionarySize & ")")
  let memLimit =
    if opts.maxMemoryUsage == 0'u64: LzmaDefaultMaxMemoryUsage
    else: opts.maxMemoryUsage
  result.opts = opts
  result.output = output
  result.enc = initLzmaEncoder(dictSize, opts.level, memLimit,
                               opts.lc, opts.lp, opts.pb)
  result.declaredSize = opts.uncompressedSize
  result.sizeKnown = opts.uncompressedSize != LzmaAloneUnknownSize
  result.pending = newSeqOfCap[byte](LzmaStreamChunkSize)
  result.rc = initRangeEncoder()
  result.totalInput = 0'u64
  result.finished = false

  let props = LzmaProperties(lc: uint8(opts.lc), lp: uint8(opts.lp),
                             pb: uint8(opts.pb), dictionarySize: dictSize)
  let header = encodeLzmaAloneHeader(
    props,
    if result.sizeKnown: opts.uncompressedSize else: LzmaAloneUnknownSize)
  output.writeAllBytes(header)

proc encodePending(w: var LzmaStreamWriter) =
  if w.pending.len == 0:
    return
  w.enc.encodeStreamChunk(w.rc, w.pending)
  w.pending.setLen(0)
  let outBytes = w.rc.drainOutput()
  if outBytes.len > 0:
    w.output.writeAllBytes(outBytes)

proc write*(w: var LzmaStreamWriter; data: openArray[byte]) =
  ## Feed uncompressed bytes into the `.lzma` stream.
  if w.finished:
    raise packitCodec("LZMA writer used after finish")
  if data.len == 0:
    return
  if w.sizeKnown:
    if w.totalInput > w.declaredSize or
        uint64(data.len) > w.declaredSize - w.totalInput:
      raise packitFormat("LZMA input exceeds declared uncompressed size")
  var off = 0
  while off < data.len:
    let room = LzmaStreamChunkSize - w.pending.len
    let take = min(room, data.len - off)
    w.pending.appendBytes(data.toOpenArray(off, off + take - 1))
    inc off, take
    w.totalInput += uint64(take)
    if w.pending.len == LzmaStreamChunkSize:
      w.encodePending()

proc finish*(w: var LzmaStreamWriter) =
  ## Flush buffered input, emit the end marker for unknown-size streams and
  ## finalize the range coder.
  if w.finished:
    return
  if w.sizeKnown and w.totalInput != w.declaredSize:
    raise packitFormat("LZMA input size does not match declared uncompressed size")
  w.encodePending()
  if not w.sizeKnown:
    w.enc.encodeEndMarker(w.rc)
  let tail = finishRangeEncoder(w.rc)
  if tail.len > 0:
    w.output.writeAllBytes(tail)
  w.finished = true

proc lzmaDecodeSource*(src: XzByteSource; opts: LzmaDecodeOptions;
                       sink: DataSink): uint64 =
  ## Decode one standalone `.lzma` stream from ``src`` into ``sink``.
  if src.isNil:
    raise packitFormat("LZMA source is nil")
  if sink.isNil:
    raise packitIO("LZMA output sink is nil")
  let headerBytes = src.readExact(LzmaAloneHeaderSize)
  let hdr = parseLzmaAloneHeader(headerBytes)
  let memLimit =
    if opts.maxMemoryUsage == 0'u64: LzmaDefaultMaxMemoryUsage
    else: opts.maxMemoryUsage
  if uint64(hdr.props.dictionarySize) + LzmaDecoderModelOverhead > memLimit:
    raise packitLimit("LZMA dictionary of " & $hdr.props.dictionarySize &
      " bytes exceeds maxMemoryUsage (" & $memLimit & " bytes)")
  if uint64(hdr.props.dictionarySize) > uint64(high(int)):
    raise packitLimit("LZMA dictionary is too large for this platform")
  if hdr.sizeKnown and opts.maxDecompressedSize > 0'u64 and
      hdr.uncompressedSize > opts.maxDecompressedSize:
    raise packitLimit("LZMA decompressed size exceeds limit")

  var dec = LzmaDecoder()
  dec.setLzmaProps(int(hdr.props.lc), int(hdr.props.lp), int(hdr.props.pb))
  var dict = initLzmaDictionary(hdr.props.dictionarySize)
  let res = lzmaDecodeStream(src, dec, dict, hdr.uncompressedSize,
                             hdr.sizeKnown, opts.maxDecompressedSize, sink)

  if opts.maxCompressionRatio > 0.0:
    let compressed = src.consumed
    if compressed == 0'u64:
      if res.bytesWritten > 0'u64:
        raise packitLimit("LZMA compression ratio exceeds limit")
    elif float64(res.bytesWritten) >
        float64(compressed) * opts.maxCompressionRatio:
      raise packitLimit("LZMA compression ratio exceeds limit")
  res.bytesWritten
