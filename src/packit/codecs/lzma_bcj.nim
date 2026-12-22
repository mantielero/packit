## Branch/Call/Jump (BCJ) filters for XZ.
##
## Ports of the simple x86, PowerPC, IA64, ARM, ARM Thumb, SPARC, ARM64 and
## RISC-V filters. Each filter is reversible; chunk-boundary leftovers are
## buffered like liblzma's simple coder so streaming output is identical to
## one-shot filtering.

import ../errors
import ./xz_common

type
  BcjFilter* = object
    id*: XzFilterId
    isEncoder*: bool
    nowPos*: uint32
    pending*: seq[byte]
    prevMask*: uint32
    prevPos*: uint32

proc read32le(buf: openArray[byte]; pos: int): uint32 {.inline.} =
  uint32(buf[pos]) or (uint32(buf[pos + 1]) shl 8) or
    (uint32(buf[pos + 2]) shl 16) or (uint32(buf[pos + 3]) shl 24)

proc write32le(buf: var seq[byte]; pos: int; v: uint32) {.inline.} =
  buf[pos] = byte(v and 0xFF'u32)
  buf[pos + 1] = byte((v shr 8) and 0xFF'u32)
  buf[pos + 2] = byte((v shr 16) and 0xFF'u32)
  buf[pos + 3] = byte((v shr 24) and 0xFF'u32)

proc read32be(buf: openArray[byte]; pos: int): uint32 {.inline.} =
  (uint32(buf[pos]) shl 24) or (uint32(buf[pos + 1]) shl 16) or
    (uint32(buf[pos + 2]) shl 8) or uint32(buf[pos + 3])

proc write32be(buf: var seq[byte]; pos: int; v: uint32) {.inline.} =
  buf[pos] = byte((v shr 24) and 0xFF'u32)
  buf[pos + 1] = byte((v shr 16) and 0xFF'u32)
  buf[pos + 2] = byte((v shr 8) and 0xFF'u32)
  buf[pos + 3] = byte(v and 0xFF'u32)

proc test86MsByte(b: byte): bool {.inline.} =
  b == 0'u8 or b == 0xFF'u8

proc applyX86(buf: var seq[byte]; nowPos: uint32; isEncoder: bool;
              prevMask: var uint32; prevPos: var uint32): int =
  const maskToAllowed = [true, true, true, false, true, false, false, false]
  const maskToBitNumber = [0, 1, 2, 2, 3, 3, 3, 3]
  let size = buf.len
  if size < 5:
    return 0
  if nowPos - prevPos > 5'u32:
    prevPos = nowPos - 5'u32
  let limit = size - 5
  var bufferPos = 0
  while bufferPos <= limit:
    var b = buf[bufferPos]
    if b != 0xE8'u8 and b != 0xE9'u8:
      inc bufferPos
      continue
    let offset = nowPos + uint32(bufferPos) - prevPos
    prevPos = nowPos + uint32(bufferPos)
    if offset > 5'u32:
      prevMask = 0'u32
    else:
      for _ in 0'u32 ..< offset:
        prevMask = (prevMask and 0x77'u32) shl 1
    b = buf[bufferPos + 4]
    if test86MsByte(b) and
        maskToAllowed[int((prevMask shr 1) and 7'u32)] and
        (prevMask shr 1) < 0x10'u32:
      var src = (uint32(buf[bufferPos + 4]) shl 24) or
                (uint32(buf[bufferPos + 3]) shl 16) or
                (uint32(buf[bufferPos + 2]) shl 8) or
                uint32(buf[bufferPos + 1])
      var dest: uint32
      while true:
        let pc = nowPos + uint32(bufferPos) + 5'u32
        dest = if isEncoder: src + pc else: src - pc
        if prevMask == 0'u32:
          break
        let i = maskToBitNumber[int((prevMask shr 1) and 7'u32)]
        let bb = byte((dest shr (24 - i * 8)) and 0xFF'u32)
        if not test86MsByte(bb):
          break
        let shift = 32 - i * 8
        let mask = uint32((1'u64 shl shift) - 1'u64)
        src = dest xor mask
      buf[bufferPos + 4] =
        if ((dest shr 24) and 1'u32) != 0'u32: 0xFF'u8 else: 0x00'u8
      buf[bufferPos + 3] = byte((dest shr 16) and 0xFF'u32)
      buf[bufferPos + 2] = byte((dest shr 8) and 0xFF'u32)
      buf[bufferPos + 1] = byte(dest and 0xFF'u32)
      bufferPos += 5
      prevMask = 0'u32
    else:
      inc bufferPos
      prevMask = prevMask or 1'u32
      if test86MsByte(b):
        prevMask = prevMask or 0x10'u32
  bufferPos

proc applyPowerPC(buf: var seq[byte]; nowPos: uint32;
                  isEncoder: bool): int =
  let size = buf.len
  var i = 0
  while i + 4 <= size:
    if (buf[i] shr 2) == 0x12'u8 and (buf[i + 3] and 3'u8) == 1'u8:
      let src = (uint32(buf[i]) and 3'u32) shl 24 or
                (uint32(buf[i + 1]) shl 16) or
                (uint32(buf[i + 2]) shl 8) or
                (uint32(buf[i + 3]) and not 3'u32)
      let dest =
        if isEncoder: nowPos + uint32(i) + src
        else: src - (nowPos + uint32(i))
      buf[i] = 0x48'u8 or byte((dest shr 24) and 0x03'u32)
      buf[i + 1] = byte((dest shr 16) and 0xFF'u32)
      buf[i + 2] = byte((dest shr 8) and 0xFF'u32)
      buf[i + 3] = (buf[i + 3] and 0x03'u8) or byte(dest and 0xFF'u32)
    i += 4
  i

proc applyIA64(buf: var seq[byte]; nowPos: uint32; isEncoder: bool): int =
  const branchTable: array[32, uint32] = [
    0'u32, 0, 0, 0, 0, 0, 0, 0,
    0'u32, 0, 0, 0, 0, 0, 0, 0,
    4'u32, 4, 6, 6, 0, 0, 7, 7,
    4'u32, 4, 0, 0, 4, 4, 0, 0]
  let size = buf.len
  var i = 0
  while i + 16 <= size:
    let instrTemplate = uint32(buf[i] and 0x1F'u8)
    let mask = branchTable[int(instrTemplate)]
    var bitPos = 5'u32
    for slot in 0 .. 2:
      if ((mask shr slot) and 1'u32) != 0'u32:
        let bytePos = int(bitPos shr 3)
        let bitRes = int(bitPos and 7'u32)
        var instruction = 0'u64
        for j in 0 .. 5:
          instruction = instruction or
            (uint64(buf[i + j + bytePos]) shl (8 * j))
        var instNorm = instruction shr bitRes
        if ((instNorm shr 37) and 0xF'u64) == 0x5'u64 and
            ((instNorm shr 9) and 0x7'u64) == 0'u64:
          var src = uint32((instNorm shr 13) and 0xFFFFF'u64)
          src = src or (uint32((instNorm shr 36) and 1'u64) shl 20)
          src = src shl 4
          var dest =
            if isEncoder: nowPos + uint32(i) + src
            else: src - (nowPos + uint32(i))
          dest = dest shr 4
          instNorm = instNorm and not (0x8FFFFF'u64 shl 13)
          instNorm = instNorm or (uint64(dest and 0xFFFFF'u32) shl 13)
          instNorm = instNorm or (uint64(dest and 0x100000'u32) shl (36 - 20))
          instruction = instruction and ((1'u64 shl bitRes) - 1'u64)
          instruction = instruction or (instNorm shl bitRes)
          for j in 0 .. 5:
            buf[i + j + bytePos] = byte((instruction shr (8 * j)) and 0xFF'u64)
      bitPos += 41'u32
    i += 16
  i

proc applyARM(buf: var seq[byte]; nowPos: uint32; isEncoder: bool): int =
  let size = buf.len
  var i = 0
  while i + 4 <= size:
    if buf[i + 3] == 0xEB'u8:
      let src = (uint32(buf[i + 2]) shl 16) or
                (uint32(buf[i + 1]) shl 8) or uint32(buf[i])
      let src4 = src shl 2
      var dest =
        if isEncoder: nowPos + uint32(i) + 8'u32 + src4
        else: src4 - (nowPos + uint32(i) + 8'u32)
      dest = dest shr 2
      buf[i + 2] = byte((dest shr 16) and 0xFF'u32)
      buf[i + 1] = byte((dest shr 8) and 0xFF'u32)
      buf[i] = byte(dest and 0xFF'u32)
    i += 4
  i

proc applyARMThumb(buf: var seq[byte]; nowPos: uint32;
                   isEncoder: bool): int =
  let size = buf.len
  var i = 0
  while i + 4 <= size:
    if (buf[i + 1] and 0xF8'u8) == 0xF0'u8 and
        (buf[i + 3] and 0xF8'u8) == 0xF8'u8:
      var src = (uint32(buf[i + 1] and 7'u8) shl 19) or
                (uint32(buf[i]) shl 11) or
                (uint32(buf[i + 3] and 7'u8) shl 8) or
                uint32(buf[i + 2])
      src = src shl 1
      var dest =
        if isEncoder: nowPos + uint32(i) + 4'u32 + src
        else: src - (nowPos + uint32(i) + 4'u32)
      dest = dest shr 1
      buf[i + 1] = 0xF0'u8 or byte((dest shr 19) and 7'u32)
      buf[i] = byte((dest shr 11) and 0xFF'u32)
      buf[i + 3] = 0xF8'u8 or byte((dest shr 8) and 7'u32)
      buf[i + 2] = byte(dest and 0xFF'u32)
      i += 4
    else:
      i += 2
  i

proc applySPARC(buf: var seq[byte]; nowPos: uint32; isEncoder: bool): int =
  let size = buf.len
  var i = 0
  while i + 4 <= size:
    if (buf[i] == 0x40'u8 and (buf[i + 1] and 0xC0'u8) == 0x00'u8) or
        (buf[i] == 0x7F'u8 and (buf[i + 1] and 0xC0'u8) == 0xC0'u8):
      var src = (uint32(buf[i]) shl 24) or (uint32(buf[i + 1]) shl 16) or
                (uint32(buf[i + 2]) shl 8) or uint32(buf[i + 3])
      src = src shl 2
      var dest =
        if isEncoder: nowPos + uint32(i) + src
        else: src - (nowPos + uint32(i))
      dest = dest shr 2
      let sign = (0'u32 - ((dest shr 22) and 1'u32)) shl 22
      dest = (sign and 0x3FFF_FFFF'u32) or (dest and 0x003F_FFFF'u32) or
             0x4000_0000'u32
      write32be(buf, i, dest)
    i += 4
  i

proc applyARM64(buf: var seq[byte]; nowPos: uint32; isEncoder: bool): int =
  let size = buf.len
  var i = 0
  while i + 4 <= size:
    var pc = nowPos + uint32(i)
    var instr = read32le(buf, i)
    if (instr shr 26) == 0x25'u32:
      let src = instr
      instr = 0x9400_0000'u32
      pc = pc shr 2
      if not isEncoder:
        pc = 0'u32 - pc
      instr = instr or ((src + pc) and 0x03FF_FFFF'u32)
      write32le(buf, i, instr)
    elif (instr and 0x9F00_0000'u32) == 0x9000_0000'u32:
      let src = ((instr shr 29) and 3'u32) or
                ((instr shr 3) and 0x001F_FFFC'u32)
      if ((src + 0x0002_0000'u32) and 0x001C_0000'u32) != 0'u32:
        i += 4
        continue
      instr = instr and 0x9000_001F'u32
      pc = pc shr 12
      if not isEncoder:
        pc = 0'u32 - pc
      let dest = src + pc
      instr = instr or ((dest and 3'u32) shl 29)
      instr = instr or ((dest and 0x0003_FFFC'u32) shl 3)
      instr = instr or ((0'u32 - (dest and 0x0002_0000'u32)) and
                        0x00E0_0000'u32)
      write32le(buf, i, instr)
    i += 4
  i

proc riscvNotAuipcPair(auipc, inst2: uint32): bool {.inline.} =
  (((auipc shl 8) xor (inst2 - 3'u32)) and 0xF8003'u32) != 0'u32

proc riscvNotSpecialAuipc(auipc: uint32; inst2Rs1: uint32): bool {.inline.} =
  ((auipc - 0x3117'u32) shl 18) >= (inst2Rs1 and 0x1D'u32)

proc applyRISCVEncode(buf: var seq[byte]; nowPos: uint32): int =
  if buf.len < 8:
    return 0
  let limit = buf.len - 8
  var i = 0
  while i <= limit:
    var step = 2
    var inst = uint32(buf[i])
    if inst == 0xEF'u32:
      let b1 = uint32(buf[i + 1])
      if (b1 and 0x0D'u32) == 0'u32:
        let b2 = uint32(buf[i + 2])
        let b3 = uint32(buf[i + 3])
        let pc = nowPos + uint32(i)
        var targetAddr = ((b1 and 0xF0'u32) shl 8) or
                   ((b2 and 0x0F'u32) shl 16) or
                   ((b2 and 0x10'u32) shl 7) or
                   ((b2 and 0xE0'u32) shr 4) or
                   ((b3 and 0x7F'u32) shl 4) or
                   ((b3 and 0x80'u32) shl 13)
        targetAddr += pc
        buf[i + 1] = byte((b1 and 0x0F'u32) or ((targetAddr shr 13) and 0xF0'u32))
        buf[i + 2] = byte((targetAddr shr 9) and 0xFF'u32)
        buf[i + 3] = byte((targetAddr shr 1) and 0xFF'u32)
        step = 4
    elif (inst and 0x7F'u32) == 0x17'u32:
      inst = inst or (uint32(buf[i + 1]) shl 8) or
             (uint32(buf[i + 2]) shl 16) or (uint32(buf[i + 3]) shl 24)
      if (inst and 0xE80'u32) != 0'u32:
        var inst2 = read32le(buf, i + 4)
        if riscvNotAuipcPair(inst, inst2):
          step = 6
        else:
          var targetAddr = inst and 0xFFFF_F000'u32
          targetAddr += (inst2 shr 20) - ((inst2 shr 19) and 0x1000'u32)
          targetAddr += nowPos + uint32(i)
          inst = 0x17'u32 or (2'u32 shl 7) or (inst2 shl 12)
          write32le(buf, i, inst)
          write32be(buf, i + 4, targetAddr)
          step = 8
      else:
        let fakeRs1 = inst shr 27
        if riscvNotSpecialAuipc(inst, fakeRs1):
          step = 4
        else:
          let fakeAddr = read32le(buf, i + 4)
          let fakeInst2 = (inst shr 12) or (fakeAddr shl 20)
          inst = 0x17'u32 or (fakeRs1 shl 7) or
                 (fakeAddr and 0xFFFF_F000'u32)
          write32le(buf, i, inst)
          write32le(buf, i + 4, fakeInst2)
          step = 8
    i += step
  i

proc applyRISCVDecode(buf: var seq[byte]; nowPos: uint32): int =
  if buf.len < 8:
    return 0
  let limit = buf.len - 8
  var i = 0
  while i <= limit:
    var step = 2
    var inst = uint32(buf[i])
    if inst == 0xEF'u32:
      let b1 = uint32(buf[i + 1])
      if (b1 and 0x0D'u32) == 0'u32:
        let b2 = uint32(buf[i + 2])
        let b3 = uint32(buf[i + 3])
        let pc = nowPos + uint32(i)
        var targetAddr = ((b1 and 0xF0'u32) shl 13) or (b2 shl 9) or (b3 shl 1)
        targetAddr -= pc
        buf[i + 1] = byte((b1 and 0x0F'u32) or ((targetAddr shr 8) and 0xF0'u32))
        buf[i + 2] = byte(((targetAddr shr 16) and 0x0F'u32) or
                          ((targetAddr shr 7) and 0x10'u32) or
                          ((targetAddr shl 4) and 0xE0'u32))
        buf[i + 3] = byte(((targetAddr shr 4) and 0x7F'u32) or
                          ((targetAddr shr 13) and 0x80'u32))
        step = 4
    elif (inst and 0x7F'u32) == 0x17'u32:
      inst = inst or (uint32(buf[i + 1]) shl 8) or
             (uint32(buf[i + 2]) shl 16) or (uint32(buf[i + 3]) shl 24)
      var inst2: uint32
      if (inst and 0xE80'u32) != 0'u32:
        inst2 = read32le(buf, i + 4)
        if riscvNotAuipcPair(inst, inst2):
          step = 6
        else:
          var targetAddr = inst and 0xFFFF_F000'u32
          targetAddr += inst2 shr 20
          inst = 0x17'u32 or (2'u32 shl 7) or (inst2 shl 12)
          inst2 = targetAddr
          step = 8
      else:
        let inst2Rs1 = inst shr 27
        if riscvNotSpecialAuipc(inst, inst2Rs1):
          step = 4
        else:
          var targetAddr = read32be(buf, i + 4)
          targetAddr -= nowPos + uint32(i)
          inst2 = (inst shr 12) or (targetAddr shl 20)
          inst = 0x17'u32 or (inst2Rs1 shl 7) or
                 ((targetAddr + 0x800'u32) and 0xFFFF_F000'u32)
          step = 8
      if step == 8:
        write32le(buf, i, inst)
        write32le(buf, i + 4, inst2)
    i += step
  i

proc applyBcjRaw(id: XzFilterId; buf: var seq[byte]; nowPos: uint32;
                 isEncoder: bool; prevMask, prevPos: var uint32): int =
  case uint64(id)
  of 0x04'u64: applyX86(buf, nowPos, isEncoder, prevMask, prevPos)
  of 0x05'u64: applyPowerPC(buf, nowPos, isEncoder)
  of 0x06'u64: applyIA64(buf, nowPos, isEncoder)
  of 0x07'u64: applyARM(buf, nowPos, isEncoder)
  of 0x08'u64: applyARMThumb(buf, nowPos, isEncoder)
  of 0x09'u64: applySPARC(buf, nowPos, isEncoder)
  of 0x0A'u64: applyARM64(buf, nowPos, isEncoder)
  of 0x0B'u64:
    if isEncoder: applyRISCVEncode(buf, nowPos)
    else: applyRISCVDecode(buf, nowPos)
  else:
    raise packitUnsupported("Unsupported BCJ filter: " & xzFilterName(id))

proc initBcjFilter*(id: XzFilterId; properties: openArray[byte];
                    isEncoder: bool): BcjFilter =
  if not xzFilterIsBCJ(id):
    raise packitUnsupported("Not a BCJ filter: " & xzFilterName(id))
  result.id = id
  result.isEncoder = isEncoder
  result.nowPos = 0'u32
  if properties.len == 4:
    result.nowPos = uint32(properties[0]) or
                    (uint32(properties[1]) shl 8) or
                    (uint32(properties[2]) shl 16) or
                    (uint32(properties[3]) shl 24)
  result.prevMask = 0'u32
  result.prevPos = 0'u32 - 5'u32
  result.pending = @[]

proc process*(f: var BcjFilter; data: openArray[byte]): seq[byte] =
  ## Transform as many whole instructions/words as possible; keep the
  ## (bounded) tail buffered for the next call or ``finish``.
  if data.len == 0:
    return @[]
  var work: seq[byte]
  if f.pending.len == 0:
    work = newSeq[byte](data.len)
    copyMem(addr work[0], unsafeAddr data[0], data.len)
  else:
    work = newSeq[byte](f.pending.len + data.len)
    copyMem(addr work[0], addr f.pending[0], f.pending.len)
    if data.len > 0:
      copyMem(addr work[f.pending.len], unsafeAddr data[0], data.len)
    f.pending.setLen(0)
  let filtered = applyBcjRaw(f.id, work, f.nowPos, f.isEncoder,
                             f.prevMask, f.prevPos)
  f.nowPos += uint32(filtered)
  if filtered > 0:
    result = newSeq[byte](filtered)
    copyMem(addr result[0], addr work[0], filtered)
  if filtered < work.len:
    f.pending = newSeq[byte](work.len - filtered)
    copyMem(addr f.pending[0], addr work[filtered], work.len - filtered)
  else:
    f.pending.setLen(0)

proc finish*(f: var BcjFilter): seq[byte] =
  ## Emit any remaining unfiltered tail bytes unchanged.
  result = f.pending
  f.pending = @[]
