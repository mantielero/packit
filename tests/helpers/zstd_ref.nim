## libzstd as a TEST/BENCHMARK oracle only.
##
## The library is loaded at run time with `std/dynlib`: nothing is linked or
## vendored, and packit itself never imports this module. Set
## `PACKIT_LIBZSTD` to the shared library path, or let the loader find
## `libzstd.dll` / `libzstd.so.1` / `libzstd.dylib` on the default path.
## Tests that need it must check `refAvailable()` and skip otherwise.

import std/[dynlib, os]

type
  CompressCtxFn = proc(ctx: pointer; dst: pointer; dstCap: csize_t; src: pointer;
                       srcSize: csize_t; level: cint): csize_t {.cdecl.}
  DecompressCtxFn = proc(ctx: pointer; dst: pointer; dstCap: csize_t; src: pointer;
                         srcSize: csize_t): csize_t {.cdecl.}
  NewCtxFn = proc(): pointer {.cdecl.}
  FreeCtxFn = proc(ctx: pointer): csize_t {.cdecl.}
  BoundFn = proc(srcSize: csize_t): csize_t {.cdecl.}
  IsErrorFn = proc(code: csize_t): cuint {.cdecl.}
  FrameSizeFn = proc(src: pointer; srcSize: csize_t): culonglong {.cdecl.}
  VersionFn = proc(): cuint {.cdecl.}

  ZstdRef = object
    lib: LibHandle
    cctx, dctx: pointer
    compressCtx: CompressCtxFn
    decompressCtx: DecompressCtxFn
    bound: BoundFn
    isError: IsErrorFn
    frameSize: FrameSizeFn
    version: VersionFn

var gRef: ZstdRef
var gTried = false

proc load() =
  if gTried:
    return
  gTried = true
  var names: seq[string]
  let env = getEnv("PACKIT_LIBZSTD")
  if env.len > 0:
    names.add env
  names.add ["libzstd.dll", "zstd.dll", "libzstd.so.1", "libzstd.so", "libzstd.dylib"]
  for n in names:
    let h = loadLib(n)
    if h != nil:
      gRef.lib = h
      break
  if gRef.lib == nil:
    return
  template sym(field, ty, name: untyped) =
    gRef.field = cast[ty](symAddr(gRef.lib, name))
    if gRef.field == nil:
      gRef.lib = nil
      return
  sym(compressCtx, CompressCtxFn, "ZSTD_compressCCtx")
  sym(decompressCtx, DecompressCtxFn, "ZSTD_decompressDCtx")
  sym(bound, BoundFn, "ZSTD_compressBound")
  sym(isError, IsErrorFn, "ZSTD_isError")
  sym(frameSize, FrameSizeFn, "ZSTD_getFrameContentSize")
  sym(version, VersionFn, "ZSTD_versionNumber")
  let newC = cast[NewCtxFn](symAddr(gRef.lib, "ZSTD_createCCtx"))
  let newD = cast[NewCtxFn](symAddr(gRef.lib, "ZSTD_createDCtx"))
  if newC == nil or newD == nil:
    gRef.lib = nil
    return
  gRef.cctx = newC()
  gRef.dctx = newD()

proc refAvailable*(): bool =
  load()
  gRef.lib != nil

proc refVersion*(): int =
  ## e.g. 10507 for libzstd 1.5.7.
  if refAvailable(): int(gRef.version()) else: 0

proc refCompressBound*(n: int): int =
  int(gRef.bound(csize_t(n)))

proc refCompressInto*(dst: var seq[byte]; src: openArray[byte]; level: int): int =
  ## Compress with a reused context; `dst` must be >= `refCompressBound`.
  doAssert refAvailable()
  let sp = if src.len == 0: nil else: unsafeAddr src[0]
  let r = gRef.compressCtx(gRef.cctx, addr dst[0], csize_t(dst.len), sp,
                           csize_t(src.len), cint(level))
  doAssert gRef.isError(r) == 0'u32, "libzstd compress failed"
  int(r)

proc refCompress*(src: openArray[byte]; level: int): seq[byte] =
  var buf = newSeq[byte](refCompressBound(src.len))
  let n = refCompressInto(buf, src, level)
  buf.setLen(n)
  buf

proc refDecompressInto*(dst: var seq[byte]; src: openArray[byte]): int =
  ## Returns bytes written, or -1 on error.
  doAssert refAvailable()
  let r = gRef.decompressCtx(gRef.dctx,
    (if dst.len == 0: nil else: addr dst[0]), csize_t(dst.len),
    (if src.len == 0: nil else: unsafeAddr src[0]), csize_t(src.len))
  if gRef.isError(r) != 0'u32: -1 else: int(r)

proc refFrameContentSize*(src: openArray[byte]): int64 =
  ## -1 unknown, -2 error.
  doAssert refAvailable()
  let r = gRef.frameSize(unsafeAddr src[0], csize_t(src.len))
  if r == culonglong.high: -1'i64
  elif r == culonglong.high - 1: -2'i64
  else: int64(r)

proc refDecompress*(src: openArray[byte]; maxSize = 1 shl 28): seq[byte] =
  ## Raises `ValueError` if libzstd rejects the frame.
  let sz = refFrameContentSize(src)
  let cap = if sz >= 0: int(sz) else: maxSize
  var buf = newSeq[byte](cap)
  let n = refDecompressInto(buf, src)
  if n < 0:
    raise newException(ValueError, "libzstd rejected the frame")
  buf.setLen(n)
  buf
