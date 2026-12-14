## WinZip AES encryption (method 99, extra field 0x9901).
##
## Optional backend: compiled only with `-d:packitAes` and linked
## against system libcrypto (`-lcrypto`). The default build stays
## pure Nim; AES entries then raise `PackitUnsupportedError`.
##
## Format per entry (WinZip specification):
##   salt (8/12/16 bytes for AES-128/192/256)
##   || password verification value (2 bytes)
##   || AES-CTR ciphertext (nonce = 1, little-endian counter from 1)
##   || HMAC-SHA1 authentication code (10 bytes, truncated)
## Keys are derived with PBKDF2-HMAC-SHA1 (1000 iterations):
##   derived = PBKDF2(password, salt, 1000, 2*keyLen + 2)
##   encKey = derived[0 ..< keyLen], macKey = next keyLen,
##   verify = last 2 bytes. The stored method is 99; the real codec
##   method lives in the 0x9901 extra field.
##
## This module intentionally does not know about ZIP headers beyond
## the extra field bytes it produces/consumes.

import std/sysrand
import ../errors
import ../io
import ../types
import ./zip_format

when defined(windows):
  {.passL: "libcrypto.lib".}
else:
  {.passL: "-lcrypto".}

type
  EvpCipherCtx {.importc: "EVP_CIPHER_CTX", incompleteStruct, header: "<openssl/evp.h>".} = object
  EvpCipher {.importc: "EVP_CIPHER", incompleteStruct, header: "<openssl/evp.h>".} = object
  EvpMd {.importc: "EVP_MD", incompleteStruct, header: "<openssl/evp.h>".} = object

proc cEVP_CIPHER_CTX_new(): ptr EvpCipherCtx
  {.cdecl, importc: "EVP_CIPHER_CTX_new", header: "<openssl/evp.h>".}
proc cEVP_CIPHER_CTX_free(ctx: ptr EvpCipherCtx)
  {.cdecl, importc: "EVP_CIPHER_CTX_free", header: "<openssl/evp.h>".}
proc cEVP_EncryptInit_ex(ctx: ptr EvpCipherCtx; cipher: ptr EvpCipher;
                        engine: pointer; key: ptr byte; iv: ptr byte): cint
  {.cdecl, importc: "EVP_EncryptInit_ex", header: "<openssl/evp.h>".}
proc cEVP_DecryptInit_ex(ctx: ptr EvpCipherCtx; cipher: ptr EvpCipher;
                         engine: pointer; key: ptr byte; iv: ptr byte): cint
  {.cdecl, importc: "EVP_DecryptInit_ex", header: "<openssl/evp.h>".}
proc cEVP_CipherUpdate(ctx: ptr EvpCipherCtx; outl: ptr byte; outSize: ptr cint;
                       inl: ptr byte; inSize: cint): cint
  {.cdecl, importc: "EVP_CipherUpdate", header: "<openssl/evp.h>".}
proc cEVP_CIPHER_CTX_set_padding(ctx: ptr EvpCipherCtx; x: cint): cint
  {.cdecl, importc: "EVP_CIPHER_CTX_set_padding", header: "<openssl/evp.h>".}
proc cEVP_aes_128_ctr(): ptr EvpCipher
  {.cdecl, importc: "EVP_aes_128_ctr", header: "<openssl/evp.h>".}
proc cEVP_aes_192_ctr(): ptr EvpCipher
  {.cdecl, importc: "EVP_aes_192_ctr", header: "<openssl/evp.h>".}
proc cEVP_aes_256_ctr(): ptr EvpCipher
  {.cdecl, importc: "EVP_aes_256_ctr", header: "<openssl/evp.h>".}
proc cEVP_sha1(): ptr EvpMd
  {.cdecl, importc: "EVP_sha1", header: "<openssl/evp.h>".}
proc cPKCS5_PBKDF2_HMAC(pass: cstring; passlen: cint; salt: ptr byte;
                        saltlen: cint; iter: cint; digest: ptr EvpMd;
                        keylen: cint; key: ptr byte): cint
  {.cdecl, importc: "PKCS5_PBKDF2_HMAC", header: "<openssl/evp.h>".}
proc cHMAC(evpMd: ptr EvpMd; key: ptr byte; keyLen: cint;
           data: ptr byte; dataLen: csize_t; md: ptr byte;
           mdLen: ptr cuint): ptr byte
  {.cdecl, importc: "HMAC", header: "<openssl/hmac.h>".}
type
  HmacCtx {.importc: "HMAC_CTX", incompleteStruct, header: "<openssl/hmac.h>".} = object
proc cHMAC_CTX_new(): ptr HmacCtx
  {.cdecl, importc: "HMAC_CTX_new", header: "<openssl/hmac.h>".}
proc cHMAC_CTX_free(ctx: ptr HmacCtx)
  {.cdecl, importc: "HMAC_CTX_free", header: "<openssl/hmac.h>".}
proc cHMAC_Init_ex(ctx: ptr HmacCtx; key: ptr byte; keyLen: cint;
                   md: ptr EvpMd; impl: pointer): cint
  {.cdecl, importc: "HMAC_Init_ex", header: "<openssl/hmac.h>".}
proc cHMAC_Update(ctx: ptr HmacCtx; data: ptr byte; len: csize_t): cint
  {.cdecl, importc: "HMAC_Update", header: "<openssl/hmac.h>".}
proc cHMAC_Final(ctx: ptr HmacCtx; md: ptr byte; mdLen: ptr cuint): cint
  {.cdecl, importc: "HMAC_Final", header: "<openssl/hmac.h>".}

const
  AesExtraId* = 0x9901'u16
  AesSaltLen128 = 8
  AesSaltLen192 = 12
  AesSaltLen256 = 16
  AesVerifyLen = 2
  AesAuthLen = 10
  AesPbkdf2Iter = 1000

type
  AesStrength* = enum
    aes128, aes192, aes256

  AesEncrypted* = object
    ## Result of WinZip AES encryption of one entry payload.
    payload*: seq[byte] ## salt || verify || ciphertext || authCode
    extra*: seq[byte] ## complete 0x9901 extra field (header included)
    strength*: AesStrength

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

proc aesCipher(s: AesStrength): ptr EvpCipher =
  case s
  of aes128: cEVP_aes_128_ctr()
  of aes192: cEVP_aes_192_ctr()
  of aes256: cEVP_aes_256_ctr()

proc deriveKeys(password: string; salt: openArray[byte]; s: AesStrength):
    (seq[byte], seq[byte], array[2, byte]) =
  ## PBKDF2-HMAC-SHA1(password, salt, 1000) -> (encKey, macKey, verify).
  let derivedLen = 2 * s.keyLen + AesVerifyLen
  var derived = newSeq[byte](derivedLen)
  let saltPtr = if salt.len == 0: nil else: unsafeAddr salt[0]
  let ok = cPKCS5_PBKDF2_HMAC(password.cstring, cint(password.len),
                             saltPtr, cint(salt.len), cint(AesPbkdf2Iter),
                             cEVP_sha1(), cint(derivedLen), addr derived[0])
  if ok != 1:
    raise packitCodec("WinZip AES key derivation failed (libcrypto PBKDF2)")
  let klen = s.keyLen
  let encKey = derived[0 ..< klen]
  let macKey = derived[klen ..< 2 * klen]
  var verify: array[2, byte]
  verify[0] = derived[derivedLen - 2]
  verify[1] = derived[derivedLen - 1]
  (encKey, macKey, verify)

proc ctrBlock(counter: uint64): array[16, byte] =
  result = default(array[16, byte])
  for i in 0 ..< 8:
    result[i] = byte((counter shr (8 * i)) and 0xff'u64)

proc aesEcbEncryptBlock(key: openArray[byte]; s: AesStrength;
                        block16: array[16, byte]): array[16, byte] =
  ## Encrypt one 16-byte block with AES-ECB (single block, no padding).
  let ctx = cEVP_CIPHER_CTX_new()
  if ctx.isNil:
    raise packitCodec("WinZip AES failed: cannot create libcrypto context")
  defer:
    cEVP_CIPHER_CTX_free(ctx)
  proc ecb128(): ptr EvpCipher {.cdecl, importc: "EVP_aes_128_ecb", header: "<openssl/evp.h>".}
  proc ecb192(): ptr EvpCipher {.cdecl, importc: "EVP_aes_192_ecb", header: "<openssl/evp.h>".}
  proc ecb256(): ptr EvpCipher {.cdecl, importc: "EVP_aes_256_ecb", header: "<openssl/evp.h>".}
  let ecb =
    case s
    of aes128: ecb128()
    of aes192: ecb192()
    of aes256: ecb256()
  if cEVP_EncryptInit_ex(ctx, ecb, nil, unsafeAddr key[0], nil) != 1:
    raise packitCodec("WinZip AES failed: EVP_EncryptInit_ex (ECB)")
  discard cEVP_CIPHER_CTX_set_padding(ctx, 0)
  var outLen: cint = 0
  var blk = block16
  if cEVP_CipherUpdate(ctx, addr result[0], addr outLen, addr blk[0], 16) != 1:
    raise packitCodec("WinZip AES failed: EVP_CipherUpdate (ECB)")
  if outLen != 16:
    raise packitCodec("WinZip AES failed: short ECB block")

proc aesCtrCryptBlocks(key: openArray[byte]; s: AesStrength;
                       data: openArray[byte]): seq[byte] =
  ## WinZip AES-CTR: keystream block i = AES_encrypt(counter=i+1 LE).
  result = newSeq[byte](data.len)
  var counter = 1'u64
  var pos = 0
  while pos < data.len:
    let ks = aesEcbEncryptBlock(key, s, ctrBlock(counter))
    let n = min(16, data.len - pos)
    for i in 0 ..< n:
      result[pos + i] = data[pos + i] xor ks[i]
    inc pos, n
    inc counter

proc hmacSha1Trunc10(macKey: openArray[byte]; data: openArray[byte]): array[10, byte] =
  var md: array[20, byte]
  var mdLen: cuint = 0
  let dataPtr = if data.len == 0: nil else: unsafeAddr data[0]
  let r = cHMAC(cEVP_sha1(), unsafeAddr macKey[0], cint(macKey.len),
                dataPtr, csize_t(data.len), addr md[0], addr mdLen)
  if r.isNil or mdLen < 10:
    raise packitCodec("WinZip AES failed: HMAC-SHA1")
  for i in 0 ..< 10:
    result[i] = md[i]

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
  let (encKey, macKey, verify) = deriveKeys(password, salt, strength)
  let cipherText = aesCtrCryptBlocks(encKey, strength, plainCompressed)
  let mac = hmacSha1Trunc10(macKey, cipherText)
  result.strength = strength
  result.extra = buildAesExtra(strength, realMethod)
  result.payload = newSeq[byte](salt.len + AesVerifyLen + cipherText.len + AesAuthLen)
  var p = 0
  for b in salt: result.payload[p] = b; inc p
  result.payload[p] = verify[0]; result.payload[p + 1] = verify[1]; p += 2
  for b in cipherText: result.payload[p] = b; inc p
  for b in mac: result.payload[p] = b; inc p

type
  AesStreamWriter* = object
    ## Incremental WinZip AES encryption state (one entry).
    strength: AesStrength
    encKey: seq[byte]
    macKey: seq[byte]
    counter: uint64
    keyStream: array[16, byte]
    keyPos: int # next unused byte in keyStream; 16 = need new block
    hmacCtx: ptr HmacCtx
    headerBytes: seq[byte] # salt || verify, already emitted by caller
    extra*: seq[byte]

proc initAesStreamWriter*(password: string; realMethod: uint16;
                          strength: AesStrength = aes256): tuple[writer: AesStreamWriter, header: seq[byte]] =
  ## Start a streaming encryption: returns writer + salt||verify header.
  if password.len == 0:
    raise packitUnsupported("WinZip AES encryption requires a non-empty password")
  let salt = urandom(strength.saltLen)
  if salt.len != strength.saltLen:
    raise packitIO("Failed to generate WinZip AES salt")
  let (encKey, macKey, verify) = deriveKeys(password, salt, strength)
  result.writer.strength = strength
  result.writer.encKey = encKey
  result.writer.macKey = macKey
  result.writer.counter = 1'u64
  result.writer.keyPos = 16
  result.writer.extra = buildAesExtra(strength, realMethod)
  let hctx = cHMAC_CTX_new()
  if hctx.isNil:
    raise packitCodec("WinZip AES failed: cannot create HMAC context")
  if cHMAC_Init_ex(hctx, unsafeAddr macKey[0], cint(macKey.len), cEVP_sha1(), nil) != 1:
    cHMAC_CTX_free(hctx)
    raise packitCodec("WinZip AES failed: HMAC_Init_ex")
  result.writer.hmacCtx = hctx
  result.header = newSeq[byte](salt.len + AesVerifyLen)
  for i, b in salt:
    result.header[i] = b
  result.header[salt.len] = verify[0]
  result.header[salt.len + 1] = verify[1]
  result.writer.headerBytes = result.header

proc realMethod*(w: AesStreamWriter): uint16 =
  ## Real codec method stored in this writer's 0x9901 extra.
  let (_, m) = parseAesExtra(w.extra)
  m

proc writeAesStream*(w: var AesStreamWriter; plainCompressed: openArray[byte]): seq[byte] =
  ## Encrypt one chunk (CTR). HMAC covers the ciphertext produced.
  result = newSeq[byte](plainCompressed.len)
  var pos = 0
  while pos < plainCompressed.len:
    if w.keyPos >= 16:
      w.keyStream = aesEcbEncryptBlock(w.encKey, w.strength, ctrBlock(w.counter))
      inc w.counter
      w.keyPos = 0
    let n = min(16 - w.keyPos, plainCompressed.len - pos)
    for i in 0 ..< n:
      result[pos + i] = plainCompressed[pos + i] xor w.keyStream[w.keyPos + i]
    inc w.keyPos, n
    inc pos, n
  if result.len > 0:
    if cHMAC_Update(w.hmacCtx, unsafeAddr result[0], csize_t(result.len)) != 1:
      raise packitCodec("WinZip AES failed: HMAC_Update")

proc finishAesStream*(w: var AesStreamWriter): array[AesAuthLen, byte] =
  ## Finalize: return the 10-byte authentication code (caller appends it).
  var md: array[20, byte]
  var mdLen: cuint = 0
  if cHMAC_Final(w.hmacCtx, addr md[0], addr mdLen) != 1 or mdLen < 10:
    raise packitCodec("WinZip AES failed: HMAC_Final")
  cHMAC_CTX_free(w.hmacCtx)
  w.hmacCtx = nil
  for i in 0 ..< AesAuthLen:
    result[i] = md[i]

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
  let salt = payload[0 ..< saltLen]
  let (encKey, macKey, verify) = deriveKeys(password, salt, strength)
  if payload[saltLen] != verify[0] or payload[saltLen + 1] != verify[1]:
    raise packitAuth("Incorrect password for WinZip AES entry: " & rec.info.name)
  let cipherLen = payload.len - saltLen - AesVerifyLen - AesAuthLen
  let cipherText = payload[saltLen + AesVerifyLen ..< saltLen + AesVerifyLen + cipherLen]
  let expectedMac = hmacSha1Trunc10(macKey, cipherText)
  let storedMac = payload[payload.len - AesAuthLen ..< payload.len]
  var macOk = true
  for i in 0 ..< AesAuthLen:
    if storedMac[i] != expectedMac[i]:
      macOk = false
  if not macOk:
    raise packitAuth("WinZip AES authentication failed for entry: " & rec.info.name)
  result = aesCtrCryptBlocks(encKey, strength, cipherText)
