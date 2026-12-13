## Traditional PKWARE encryption (ZipCrypto, APPNOTE 6.0 §6).
##
## Pure-Nim implementation: three 32-bit keys seeded from the password,
## updated per byte with CRC32 (reflected, without final XOR) and a
## small LCG-style multiplier. The encrypted stream prepends a 12-byte
## header whose last byte is the high byte of the plaintext CRC32
## (or of the DOS time high byte when bit 3/data-descriptor is set,
## which packit does not use for encrypted entries).
##
## ZipCrypto is weak by modern standards (known-plaintext attacks);
## it exists for interoperability. Prefer WinZip AES for new archives
## when the backend is available.

import ../errors
import ../io

const
  ZipCryptoHeaderSize* = 12
  Magic32 = 0xdebb20e3'u32

type
  ZipCryptoKeys* = object
    ## Mutable ZipCrypto key state. Feed every plaintext byte (in
    ## order, including header bytes) through `updateWithPlain`.
    key0*: uint32
    key1*: uint32
    key2*: uint32

proc crc32Byte(state: uint32; b: byte): uint32 {.inline.} =
  ## One reflected CRC32 step without pre/post inversion (APNOTE: the
  ## key schedule uses raw CRC32 updates).
  Crc32Tables[0][int((state xor uint32(b)) and 0xff'u32)] xor (state shr 8)

proc updateWithPlain*(k: var ZipCryptoKeys; b: byte) =
  ## Advance the key schedule with one plaintext byte.
  ## key1 mixes the low byte of the *updated* key0 (APNOTE 6.1),
  ## not the plaintext byte itself.
  k.key0 = crc32Byte(k.key0, b)
  k.key1 = (k.key1 + (k.key0 and 0xff'u32)) * 134775813'u32 + 1'u32
  k.key2 = crc32Byte(k.key2, byte((k.key1 shr 24) and 0xff'u32))

proc initZipCryptoKeys*(password: openArray[byte]): ZipCryptoKeys =
  ## Seed the three keys from the password (which may be empty).
  result.key0 = 0x12345678'u32
  result.key1 = 0x23456789'u32
  result.key2 = 0x34567890'u32
  for b in password:
    result.updateWithPlain(b)

proc decryptByte*(k: ZipCryptoKeys): byte {.inline.} =
  ## Keystream byte for the next position (does not advance state).
  ## APPNOTE: ((key2 | 2) * ((key2 | 2) ^ 1)) >> 8, low byte of the
  ## 16-bit product's high half — using full 32-bit arithmetic here
  ## and masking to a byte is equivalent.
  let t = k.key2 or 2'u32
  byte(((t * (t xor 1'u32)) shr 8) and 0xff'u32)

proc encrypt*(k: var ZipCryptoKeys; data: openArray[byte]): seq[byte] =
  ## Encrypt `data`, advancing the key schedule with each plaintext byte.
  result = newSeq[byte](data.len)
  for i in 0 ..< data.len:
    let plain = data[i]
    result[i] = plain xor k.decryptByte()
    k.updateWithPlain(plain)

proc decrypt*(k: var ZipCryptoKeys; data: openArray[byte]): seq[byte] =
  ## Decrypt `data`, advancing the key schedule with each recovered
  ## plaintext byte.
  result = newSeq[byte](data.len)
  for i in 0 ..< data.len:
    let plain = data[i] xor k.decryptByte()
    result[i] = plain
    k.updateWithPlain(plain)

proc encryptZipCrypto*(password: openArray[byte]; headerPlain: openArray[byte];
                       data: openArray[byte]): seq[byte] =
  ## Encrypt `data` with a 12-byte header taken from `headerPlain`
  ## (must be exactly `ZipCryptoHeaderSize` bytes; the caller fills
  ## the last byte with the CRC/time check byte). Returns
  ## header ++ ciphertext.
  if headerPlain.len != ZipCryptoHeaderSize:
    raise packitFormat("ZipCrypto header must be 12 bytes")
  var keys = initZipCryptoKeys(password)
  result = newSeq[byte](ZipCryptoHeaderSize + data.len)
  for i in 0 ..< ZipCryptoHeaderSize:
    let plain = headerPlain[i]
    result[i] = plain xor keys.decryptByte()
    keys.updateWithPlain(plain)
  for i in 0 ..< data.len:
    let plain = data[i]
    result[ZipCryptoHeaderSize + i] = plain xor keys.decryptByte()
    keys.updateWithPlain(plain)

proc decryptZipCrypto*(password: openArray[byte]; data: openArray[byte];
                       expectedCheckByte: byte): seq[byte] =
  ## Decrypt a ZipCrypto payload (12-byte header + ciphertext).
  ##
  ## Raises `PackitChecksumError` when the header check byte does not
  ## match `expectedCheckByte` (wrong password). Returns only the
  ## decrypted payload bytes (header stripped).
  if data.len < ZipCryptoHeaderSize:
    raise packitFormat("Encrypted ZIP entry too small")
  var keys = initZipCryptoKeys(password)
  var header: seq[byte] = @[]
  header.setLen(ZipCryptoHeaderSize)
  for i in 0 ..< ZipCryptoHeaderSize:
    let plain = data[i] xor keys.decryptByte()
    header[i] = plain
    keys.updateWithPlain(plain)
  if header[ZipCryptoHeaderSize - 1] != expectedCheckByte:
    raise packitChecksum("Incorrect password for encrypted ZIP entry")
  result = newSeq[byte](data.len - ZipCryptoHeaderSize)
  for i in ZipCryptoHeaderSize ..< data.len:
    let plain = data[i] xor keys.decryptByte()
    result[i - ZipCryptoHeaderSize] = plain
    keys.updateWithPlain(plain)
