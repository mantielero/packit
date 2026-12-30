## Shared helpers for parallel XZ block encoding and decoding.

import std/concurrency/cpuinfo
import ../errors

proc resolvedXzWorkers*(requested, itemCount: int): int =
  ## Effective worker count for ``itemCount`` independent XZ blocks.
  ## 0/negative/1 requested means sequential. Without ``--threads:on``
  ## always 1. Otherwise clamped to items and online CPUs, minimum 1.
  if itemCount <= 1 or requested <= 1:
    return 1
  when compileOption("threads"):
    result = min(requested, itemCount)
    let cpus = countProcessors()
    if cpus > 0:
      result = min(result, cpus)
    if result < 1:
      result = 1
  else:
    result = 1

const
  XzErrFormat* = cint(1)
  XzErrChecksum* = cint(2)
  XzErrLimit* = cint(3)
  XzErrUnsupported* = cint(4)
  XzErrIO* = cint(5)
  XzErrCodec* = cint(6)
  XzErrOther* = cint(7)
  WorkerErrMsgLen* = 256

proc raiseXzWorkerError*(code: cint; msg: string) {.noinline.} =
  case code
  of XzErrChecksum: raise packitChecksum(msg)
  of XzErrLimit: raise packitLimit(msg)
  of XzErrUnsupported: raise packitUnsupported(msg)
  of XzErrIO: raise packitIO(msg)
  of XzErrCodec: raise packitCodec(msg)
  of XzErrOther: raise newException(ValueError, msg)
  else: raise packitFormat(msg)

proc errorCodeOf*(e: ref CatchableError): cint =
  if e of PackitChecksumError: XzErrChecksum
  elif e of PackitLimitError: XzErrLimit
  elif e of PackitUnsupportedError: XzErrUnsupported
  elif e of PackitIOError: XzErrIO
  elif e of PackitCodecError: XzErrCodec
  elif e of PackitFormatError: XzErrFormat
  else: XzErrOther

proc storeError*(msg: string; buf: var array[WorkerErrMsgLen, byte];
                 len: var cint; code: var cint; e: ref CatchableError) =
  code = errorCodeOf(e)
  let m = e.msg
  let n = min(m.len, WorkerErrMsgLen)
  for i in 0 ..< n:
    buf[i] = byte(m[i])
  len = cint(n)

proc loadError*(buf: array[WorkerErrMsgLen, byte]; len: cint): string =
  result = newString(int(len))
  for i in 0 ..< int(len):
    result[i] = char(buf[i])

