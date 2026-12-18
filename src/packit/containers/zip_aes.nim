## WinZip AES encryption (method 99, extra field 0x9901).
##
## Optional feature: compiled only with `-d:packitAes`. The primitives
## come from the pure-Nim `nimcrypto` package (declared in
## `packit.nimble`): constant-time bitsliced AES, SHA-1, HMAC and
## PBKDF2. No C library is linked. Without the flag the default build
## does not import this module and AES entries raise
## `PackitUnsupportedError`.
##
## Format per entry (WinZip specification):
##   salt (8/12/16 bytes for AES-128/192/256)
##   || password verification value (2 bytes)
##   || AES-CTR ciphertext (little-endian counter starting at 1)
##   || HMAC-SHA1 authentication code (10 bytes, truncated)
## Keys are derived with PBKDF2-HMAC-SHA1 (1000 iterations):
##   derived = PBKDF2(password, salt, 1000, 2*keyLen + 2)
##   encKey = derived[0 ..< keyLen], macKey = next keyLen,
##   verify = last 2 bytes. The stored method is 99; the real codec
##   method lives in the 0x9901 extra field.
##
## WinZip's CTR mode counts in little-endian, which differs from the
## big-endian CTR of standard libraries, so the keystream is produced
## here from single-block AES encryptions of the counter. Only the
## mode wrapper lives in packit; every primitive is nimcrypto's.
##
## This module intentionally does not know about ZIP headers beyond
## the extra field bytes it produces/consumes.

import std/sysrand
import nimcrypto/[rijndael, sha, hmac, pbkdf2, utils]
import ../errors
import ../io
import ../types
import ./zip_format

const
  AesExtraId* = 0x9901'u16
  AesSaltLen128 = 8
  AesSaltLen192 = 12
  AesSaltLen256 = 16
  AesVerifyLen = 2
  AesAuthLen = 10
  AesPbkdf2Iter = 1000
  AesBlock = 16

type
  AesStrength* = enum
    aes128, aes192, aes256

  AesEncrypted* = object
    ## Result of WinZip AES encryption of one entry payload.
    payload*: seq[byte] ## salt || verify || ciphertext || authCode
    extra*: seq[byte] ## complete 0x9901 extra field (header included)
    strength*: AesStrength

  BlockCipher = object
    case strength: AesStrength
    of aes128: c128: rijndael128
    of aes192: c192: rijndael192
    of aes256: c256: rijndael256

  CtrState = object
    ## WinZip CTR keystream: block i = AES(key, counter i+1, 128-bit LE).
    cipher: BlockCipher
    counter: uint64
    keyStream: array[AesBlock, byte]
    keyPos: int # next unused byte in keyStream; AesBlock = need a new block

proc saltLen(s: AesStrength): int =
  case s
  of aes128: AesSaltLen128
  of aes192: AesSaltLen192
  of aes256: AesSaltLen256

proc keyLen(s: AesStrength): int =
  case s
  of aes128: 16
  of aes192: 24
  of aes256: 32

proc strengthCode(s: AesStrength): byte =
  case s
  of aes128: 1'u8
  of aes192: 2'u8
  of aes256: 3'u8

proc wipe(data: var openArray[byte]) =
  if data.len > 0:
    burnMem(addr data[0], data.len)

proc initCipher(key: openArray[byte]; s: AesStrength): BlockCipher =
  result = BlockCipher(strength: s)
  case s
  of aes128: result.c128.init(key)
  of aes192: result.c192.init(key)
  of aes256: result.c256.init(key)

proc encryptBlock(c: BlockCipher; src: array[AesBlock, byte];
                  dst: var array[AesBlock, byte]) =
  case c.strength
  of aes128: c.c128.encrypt(src, dst)
  of aes192: c.c192.encrypt(src, dst)
  of aes256: c.c256.encrypt(src, dst)

proc clear(c: var BlockCipher) =
  case c.strength
  of aes128: c.c128.clear()
  of aes192: c.c192.clear()
  of aes256: c.c256.clear()

proc initCtr(key: openArray[byte]; s: AesStrength): CtrState =
  result.cipher = initCipher(key, s)
  result.counter = 1'u64
  result.keyPos = AesBlock

proc clear(st: var CtrState) =
  st.cipher.clear()
  burnMem(addr st.keyStream[0], AesBlock)
  st.keyPos = AesBlock

proc nextKeyStream(st: var CtrState) =
  var ctr = default(array[AesBlock, byte])
  for i in 0 ..< 8:
    ctr[i] = byte((st.counter shr (8 * i)) and 0xff'u64)
  st.cipher.encryptBlock(ctr, st.keyStream)
  inc st.counter
  st.keyPos = 0

proc applyCtr(st: var CtrState; src: openArray[byte]; dst: var seq[byte]) =
  ## XOR `src` with the next keystream bytes into `dst` (same length).
  ## Encryption and decryption are the same operation.
  var pos = 0
  while pos < src.len:
    if st.keyPos >= AesBlock:
      st.nextKeyStream()
    let n = min(AesBlock - st.keyPos, src.len - pos)
    for i in 0 ..< n:
      dst[pos + i] = src[pos + i] xor st.keyStream[st.keyPos + i]
    inc st.keyPos, n
    inc pos, n

type
  DerivedKeys = object
    encKey: seq[byte]
    macKey: seq[byte]
    verify: array[2, byte]

proc deriveKeys(password: string; salt: openArray[byte]; s: AesStrength): DerivedKeys =
  ## PBKDF2-HMAC-SHA1(password, salt, 1000) -> (encKey, macKey, verify).
  let derivedLen = 2 * s.keyLen + AesVerifyLen
  var derived = pbkdf2(sha1, password.toOpenArrayByte(0, password.len - 1), salt,
                       AesPbkdf2Iter, derivedLen)
  if derived.len != derivedLen:
    raise packitCodec("WinZip AES key derivation failed (PBKDF2)")
  let klen = s.keyLen
  result.encKey = derived[0 ..< klen]
  result.macKey = derived[klen ..< 2 * klen]
  result.verify[0] = derived[derivedLen - 2]
  result.verify[1] = derived[derivedLen - 1]
  wipe(derived)

proc clear(k: var DerivedKeys) =
  wipe(k.encKey)
  wipe(k.macKey)

proc hmacSha1Trunc10(macKey: openArray[byte]; data: openArray[byte]): array[AesAuthLen, byte] =
  var ctx: HMAC[sha1]
  ctx.init(macKey)
  ctx.update(data)
  let digest = ctx.finish()
  ctx.clear()
  for i in 0 ..< AesAuthLen:
    result[i] = digest.data[i]

proc buildAesExtra*(strength: AesStrength; realMethod: uint16): seq[byte] =
  ## Build the complete 0x9901 extra field (id + size + body):
  ## version(2)=2 (AE-2), vendor "AE", strength(1), real method(2 LE).
  ## Body is 7 bytes: version(2) + vendor(2) + strength(1) + method(2).
  result = @[]
  result.add(byte(AesExtraId and 0xff'u16))
  result.add(byte((AesExtraId shr 8) and 0xff'u16))
  result.add(7'u8); result.add(0'u8) # data size (LE16)
  result.add(2'u8); result.add(0'u8) # version AE-2
  result.add(byte('A')); result.add(byte('E'))
  result.add(strengthCode(strength))
  result.add(byte(realMethod and 0xff'u16))
  result.add(byte((realMethod shr 8) and 0xff'u16))

proc parseAesExtra*(extra: openArray[byte]): tuple[strength: AesStrength, realMethod: uint16] =
  ## Parse the 0x9901 extra from a central/local extra blob.
  var i = 0
  while i + 4 <= extra.len:
    let hid = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
    let dsz = int(uint16(extra[i + 2]) or (uint16(extra[i + 3]) shl 8))
    i += 4
    if i + dsz > extra.len:
      break
    if hid == AesExtraId:
      if dsz < 7:
        raise packitFormat("Malformed WinZip AES extra field")
      let version = uint16(extra[i]) or (uint16(extra[i + 1]) shl 8)
      discard version
      let scode = extra[i + 4]
      let realMethod = uint16(extra[i + 5]) or (uint16(extra[i + 6]) shl 8)
      let strength =
        case scode
        of 1'u8: aes128
        of 2'u8: aes192
        of 3'u8: aes256
        else: raise packitFormat("Unsupported WinZip AES strength: " & $scode)
      return (strength, realMethod)
    i += dsz
  raise packitFormat("Missing WinZip AES extra field (0x9901)")

proc encryptAesWinZip*(password: string; realMethod: uint16;
                       plainCompressed: openArray[byte];
                       strength: AesStrength = aes256): AesEncrypted =
  ## Encrypt an already-compressed payload with WinZip AES-256
  ## (or the requested strength). Returns salt||verify||cipher||mac.
  if password.len == 0:
    raise packitUnsupported("WinZip AES encryption requires a non-empty password")
  let salt = urandom(strength.saltLen)
  if salt.len != strength.saltLen:
    raise packitIO("Failed to generate WinZip AES salt")
  var keys = deriveKeys(password, salt, strength)
  var ctr = initCtr(keys.encKey, strength)
  var cipherText = newSeq[byte](plainCompressed.len)
  ctr.applyCtr(plainCompressed, cipherText)
  ctr.clear()
  let mac = hmacSha1Trunc10(keys.macKey, cipherText)
  result.strength = strength
  result.extra = buildAesExtra(strength, realMethod)
  result.payload = newSeq[byte](salt.len + AesVerifyLen + cipherText.len + AesAuthLen)
  var p = 0
  for b in salt: result.payload[p] = b; inc p
  result.payload[p] = keys.verify[0]; result.payload[p + 1] = keys.verify[1]; p += 2
  for b in cipherText: result.payload[p] = b; inc p
  for b in mac: result.payload[p] = b; inc p
  keys.clear()

type
  AesStreamWriter* = object
    ## Incremental WinZip AES encryption state (one entry). Plain value
    ## type: dropping it without `finishAesStream` leaks nothing.
    ctr: CtrState
    mac: HMAC[sha1]
    extra*: seq[byte]

proc initAesStreamWriter*(password: string; realMethod: uint16;
                          strength: AesStrength = aes256): tuple[writer: AesStreamWriter, header: seq[byte]] =
  ## Start a streaming encryption: returns writer + salt||verify header.
  if password.len == 0:
    raise packitUnsupported("WinZip AES encryption requires a non-empty password")
  let salt = urandom(strength.saltLen)
  if salt.len != strength.saltLen:
    raise packitIO("Failed to generate WinZip AES salt")
  var keys = deriveKeys(password, salt, strength)
  result.writer.ctr = initCtr(keys.encKey, strength)
  result.writer.mac.init(keys.macKey)
  result.writer.extra = buildAesExtra(strength, realMethod)
  result.header = newSeq[byte](salt.len + AesVerifyLen)
  for i, b in salt:
    result.header[i] = b
  result.header[salt.len] = keys.verify[0]
  result.header[salt.len + 1] = keys.verify[1]
  keys.clear()

proc realMethod*(w: AesStreamWriter): uint16 =
  ## Real codec method stored in this writer's 0x9901 extra.
  let (_, m) = parseAesExtra(w.extra)
  m

proc writeAesStream*(w: var AesStreamWriter; plainCompressed: openArray[byte]): seq[byte] =
  ## Encrypt one chunk (CTR). HMAC covers the ciphertext produced.
  result = newSeq[byte](plainCompressed.len)
  w.ctr.applyCtr(plainCompressed, result)
  if result.len > 0:
    w.mac.update(result)

proc finishAesStream*(w: var AesStreamWriter): array[AesAuthLen, byte] =
  ## Finalize: return the 10-byte authentication code (caller appends it).
  let digest = w.mac.finish()
  for i in 0 ..< AesAuthLen:
    result[i] = digest.data[i]
  w.mac.clear()
  w.ctr.clear()

proc decryptAesWinZip*(password: string; rec: ZipEntryRecord;
                       payload: openArray[byte]): seq[byte] =
  ## Decrypt a WinZip AES payload. Returns the plaintext compressed
  ## bytes. Wrong password / tampered data raises `PackitAuthError`.
  let (strength, _) = parseAesExtra(rec.extra)
  let saltLen = strength.saltLen
  if payload.len < saltLen + AesVerifyLen + AesAuthLen:
    raise packitFormat("WinZip AES entry too small: " & rec.info.name)
  if password.len == 0:
    raise packitUnsupported("WinZip AES entries require a password: " & rec.info.name)
  var keys = deriveKeys(password, payload.toOpenArray(0, saltLen - 1), strength)
  defer:
    keys.clear()
  if payload[saltLen] != keys.verify[0] or payload[saltLen + 1] != keys.verify[1]:
    raise packitAuth("Incorrect password for WinZip AES entry: " & rec.info.name)
  let cipherStart = saltLen + AesVerifyLen
  let cipherLen = payload.len - cipherStart - AesAuthLen
  let expectedMac = hmacSha1Trunc10(keys.macKey,
    payload.toOpenArray(cipherStart, cipherStart + cipherLen - 1))
  # Constant-time comparison: no early exit on the first differing byte.
  var diff = 0'u8
  for i in 0 ..< AesAuthLen:
    diff = diff or (payload[payload.len - AesAuthLen + i] xor expectedMac[i])
  if diff != 0'u8:
    raise packitAuth("WinZip AES authentication failed for entry: " & rec.info.name)
  var ctr = initCtr(keys.encKey, strength)
  defer:
    ctr.clear()
  result = newSeq[byte](cipherLen)
  ctr.applyCtr(payload.toOpenArray(cipherStart, cipherStart + cipherLen - 1), result)
