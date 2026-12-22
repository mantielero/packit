## XZ variable-length integer encoding (Section 1.2 of the .xz format).
##
## Little-endian base-128: the high bit means "more bytes follow".
## Values are limited to 63 bits and at most 9 bytes. Overlong
## (non-canonical) encodings are rejected on decode.

import ../errors

const
  XzVarintMaxBytes* = 9
  XzVarintMaxValue* = 0x7FFF_FFFF_FFFF_FFFF'u64

proc decodeXzVarint*(input: openArray[byte]; pos: var int): uint64 =
  ## Decode one XZ varint starting at ``pos`` and advance ``pos``.
  ## Raises ``PackitFormatError`` for truncation, values over 63 bits
  ## (more than nine bytes), or non-canonical encodings.
  var value = 0'u64
  var shift = 0
  for i in 0 ..< XzVarintMaxBytes:
    if pos >= input.len:
      raise packitFormat("Truncated XZ variable-length integer")
    let b = input[pos]
    inc pos
    let payload = uint64(b and 0x7F'u8)
    if i > 0 and payload == 0'u64 and (b and 0x80'u8) == 0'u8:
      # The reference decoder rejects continuation bytes equal to 0x00,
      # which catches overlong encodings.
      raise packitFormat("Non-canonical XZ variable-length integer")
    value = value or (payload shl shift)
    if (b and 0x80'u8) == 0'u8:
      return value
    shift += 7
  raise packitFormat("XZ variable-length integer is too long")

proc tryDecodeXzVarint*(input: openArray[byte]; pos: var int;
                        value: var uint64): bool =
  ## Non-raising variant returning false on malformed input.
  let saved = pos
  try:
    value = decodeXzVarint(input, pos)
    result = true
  except PackitFormatError:
    pos = saved
    result = false

proc writeXzVarint*(value: uint64; output: var seq[byte]) =
  ## Append the XZ varint encoding of ``value`` to ``output``.
  if value > XzVarintMaxValue:
    raise packitFormat("XZ variable-length integer exceeds 63 bits")
  var v = value
  while v >= 0x80'u64:
    output.add(byte(v and 0x7F'u64) or 0x80'u8)
    v = v shr 7
  output.add(byte(v))

proc encodeXzVarint*(value: uint64): seq[byte] =
  ## Return the XZ varint encoding of ``value``.
  writeXzVarint(value, result)

proc xzVarintSize*(value: uint64): int =
  ## Number of bytes needed to encode ``value``.
  if value > XzVarintMaxValue:
    raise packitFormat("XZ variable-length integer exceeds 63 bits")
  result = 1
  var v = value
  while v >= 0x80'u64:
    v = v shr 7
    inc result
