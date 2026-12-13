## Store (no-compression) codec.

import ../types
import ./codec_base

type
  StoreCodec* = ref object of Codec

proc newStoreCodec*(): StoreCodec =
  ## Create a store codec.
  StoreCodec(kind: ccStore)

method name*(c: StoreCodec): string {.gcsafe.} = "store"

method compress*(c: StoreCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  ## Store codec: return bytes as-is.
  result = newSeq[byte](input.len)
  if input.len > 0:
    copyMem(addr result[0], unsafeAddr input[0], input.len)

method decompress*(c: StoreCodec; input: openArray[byte]; opts: CodecOptions = defaultCodecOptions()): seq[byte] {.gcsafe.} =
  ## Store codec: return bytes as-is (with limit check).
  ensureWithinLimit(input.len, opts)
  result = newSeq[byte](input.len)
  if input.len > 0:
    copyMem(addr result[0], unsafeAddr input[0], input.len)
