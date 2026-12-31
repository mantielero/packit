## CRC64/SHA-256 throughput benchmark on the real corpus (X4).
##
## Measures packit's own checksum implementations and a Python reference
## (`liblzma`'s `lzma_crc64` and `hashlib`'s SHA-256), median of repeated
## calls, with identical iteration counts on both sides. Every measured value
## is cross-checked between the two implementations before the ratio is
## reported. The CRC64 gate is packit/reference <= 1.30x geometric mean.
##
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_checks.nim
##   ... --gate --csv:checks.csv --files:text.nim.md --runs:9

import std/[algorithm, math, os, osproc, streams, strformat, strutils,
            tables]
import bench_timing
import packit/codecs/crc64
import packit/codecs/sha256

const
  CorpusDir = "benchmarks/corpus"
  DefaultFiles = ["binary.bin", "data.csv", "data.json", "sources.tar",
                  "text.nim.md"]
  CsvHeader = "impl,op,file,bytes,iters,ms,mbps,value,checked"
  # Target bytes processed per timed sample so short files stay measurable.
  Crc64TargetBytes = 64 * 1024 * 1024
  Sha256TargetBytes = 16 * 1024 * 1024

type
  Row = object
    impl, op, file, value: string
    bytes, iters: int64
    ms, mbps: float
    checked: bool

proc argValue(name, defaultVal: string): string =
  for i in 1 .. paramCount():
    let p = paramStr(i)
    if p.startsWith("--" & name & ":"):
      return p.split(":", 1)[1]
  defaultVal

proc hasFlag(name: string): bool =
  for i in 1 .. paramCount():
    if paramStr(i) == "--" & name:
      return true
  false

proc median(values: var seq[float]): float =
  sort(values)
  let n = values.len
  if n == 0: 0.0
  elif n mod 2 == 1: values[n div 2]
  else: (values[n div 2 - 1] + values[n div 2]) / 2.0

proc geoMean(values: openArray[float]): float =
  if values.len == 0:
    return 0.0
  var s = 0.0
  for v in values:
    if v <= 0.0:
      return 0.0
    s += ln(v)
  exp(s / float(values.len))

proc hexBytes(data: openArray[byte]): string =
  const digits = "0123456789abcdef"
  result = newString(data.len * 2)
  for i, b in data:
    result[i * 2] = digits[int(b shr 4)]
    result[i * 2 + 1] = digits[int(b and 0x0f)]

proc hexU64(v: uint64): string =
  const digits = "0123456789abcdef"
  result = newString(16)
  for i in 0 ..< 16:
    result[15 - i] = digits[int((v shr (4 * i)) and 0xf'u64)]

proc readFileBytes(path: string): seq[byte] =
  let s = readFile(path)
  result = newSeq[byte](s.len)
  if s.len > 0:
    copyMem(addr result[0], unsafeAddr s[0], s.len)

proc iterationsFor(op: string; n: int): int =
  let target = if op == "crc64": Crc64TargetBytes else: Sha256TargetBytes
  max(1, (target + max(1, n) - 1) div max(1, n))

proc formatRow(r: Row): string =
  let checked = if r.checked: 1 else: 0
  fmt"{r.impl},{r.op},{r.file},{r.bytes},{r.iters},{r.ms:.4f}," &
    fmt"{r.mbps:.2f},{r.value},{checked}"

proc parseRow(line: string): Row =
  let parts = line.strip().split(',')
  if parts.len < 9:
    raise newException(ValueError, "Malformed CSV row: " & line)
  result.impl = parts[0]
  result.op = parts[1]
  result.file = parts[2]
  result.bytes = parseBiggestInt(parts[3])
  result.iters = parseBiggestInt(parts[4])
  result.ms = parseFloat(parts[5])
  result.mbps = parseFloat(parts[6])
  result.value = parts[7]
  result.checked = parts[8].strip() == "1"

proc runProcess(exe: string; args: seq[string]): string =
  var p = startProcess(exe, args = args,
                       options = {poUsePath, poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(IOError,
      "command failed (" & $code & "): " & exe & "\n" & output)
  output

proc benchPackit(corpus, fileListArg: string; runs: int): seq[Row] =
  let files = fileListArg.split(',')
  for name in files:
    let data = readFileBytes(corpus / name)
    let n = data.len
    let crcIters = iterationsFor("crc64", n)
    let shaIters = iterationsFor("sha256", n)

    var crcVal = 0'u64
    for _ in 0 ..< 2:
      crcVal = crc64(data)
    var crcTimes = newSeq[float](runs)
    for i in 0 ..< runs:
      let t0 = wallSeconds()
      for _ in 0 ..< crcIters:
        crcVal = crc64(data)
      crcTimes[i] = (wallSeconds() - t0) * 1000.0
    let crcMs = median(crcTimes)
    result.add Row(impl: "packit", op: "crc64", file: name,
      bytes: int64(n), iters: int64(crcIters), ms: crcMs,
      mbps: float(n) * float(crcIters) / (crcMs / 1000.0) / 1.0e6,
      value: hexU64(crcVal), checked: true)

    var shaVal: array[32, byte]
    for _ in 0 ..< 2:
      shaVal = sha256(data)
    var shaTimes = newSeq[float](runs)
    for i in 0 ..< runs:
      let t0 = wallSeconds()
      for _ in 0 ..< shaIters:
        shaVal = sha256(data)
      shaTimes[i] = (wallSeconds() - t0) * 1000.0
    let shaMs = median(shaTimes)
    result.add Row(impl: "packit", op: "sha256", file: name,
      bytes: int64(n), iters: int64(shaIters), ms: shaMs,
      mbps: float(n) * float(shaIters) / (shaMs / 1000.0) / 1.0e6,
      value: hexBytes(shaVal), checked: true)

proc parseCsv(path: string): seq[Row] =
  for line in lines(path):
    let s = line.strip()
    if s.len == 0 or s == CsvHeader:
      continue
    result.add parseRow(s)

proc main() =
  let corpus = absolutePath(argValue("corpus", CorpusDir))
  if not dirExists(corpus):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  let fileList = argValue("files", DefaultFiles.join(","))
  let runs = max(1, parseInt(argValue("runs", "9")))
  for name in fileList.split(','):
    if not fileExists(corpus / name):
      quit("corpus file missing: " & name)

  let packitRows = benchPackit(corpus, fileList, runs)
  let packitCsv = argValue("packit-csv", "")
  if packitCsv.len > 0:
    var lines = @[CsvHeader]
    for r in packitRows:
      lines.add formatRow(r)
    writeFile(packitCsv, lines.join("\n") & "\n")

  let libCsv = argValue("lib-csv", "")
  var refRows: seq[Row]
  if libCsv.len > 0:
    refRows = parseCsv(libCsv)
  else:
    let tmpOut = getTempDir() /
      ("packit_xz_checks_ref_" & $getCurrentProcessId() & ".csv")
    let py = argValue("python", getEnv("PYTHON", "python3"))
    let refScript = currentSourcePath().parentDir() /
                    "bench_xz_checks_ref.py"
    discard runProcess(py, @[
      refScript, "--corpus:" & corpus, "--files:" & fileList,
      "--runs:" & $runs, "--out:" & tmpOut])
    refRows = parseCsv(tmpOut)
    removeFile(tmpOut)

  var refTable = initTable[string, Row]()
  for r in refRows:
    refTable[r.op & ":" & r.file] = r
  var packitTable = initTable[string, Row]()
  for r in packitRows:
    packitTable[r.op & ":" & r.file] = r

  var csvLines = @[
    "file,op,packit_ms,ref_ms,time_ratio,packit_mbps,ref_mbps," &
    "mbps_ratio,checked"
  ]
  echo "file,op,packit_ms,ref_ms,time_ratio,match"
  var failures = 0
  for op in ["crc64", "sha256"]:
    var opRatios: seq[float] = @[]
    for name in fileList.split(','):
      if not refTable.hasKey(op & ":" & name):
        raise newException(KeyError, "Missing reference row: " & op & ":" & name)
      let p = packitTable[op & ":" & name]
      let r = refTable[op & ":" & name]
      if p.iters != r.iters or p.bytes != r.bytes:
        raise newException(ValueError,
          "Benchmark iteration/byte mismatch for " & op & ":" & name)
      let same = p.checked and r.checked and p.value == r.value
      if not same:
        inc failures
      let ratio = if r.ms > 0.0: p.ms / r.ms else: 0.0
      opRatios.add ratio
      echo fmt"{name:<16} {op:<6} {p.ms:8.3f} {r.ms:8.3f} " &
           fmt"{ratio:8.3f}x {same}"
      let sameInt = if same: 1 else: 0
      csvLines.add fmt"{name},{op},{p.ms:.4f},{r.ms:.4f},{ratio:.4f}," &
        fmt"{p.mbps:.2f},{r.mbps:.2f},{p.mbps / r.mbps:.4f},{sameInt}"
    let gm = geoMean(opRatios)
    echo fmt"--- {op} geo mean: {gm:.3f}x"
    if op == "crc64":
      if gm > 1.30:
        echo fmt"gate crc64: FAIL ({gm:.3f}x > 1.30x)"
        if hasFlag("gate"):
          inc failures
      else:
        echo fmt"gate crc64: OK ({gm:.3f}x <= 1.30x)"
    var fields = newSeq[string](9)
    fields[0] = "ALL"
    fields[1] = op
    fields[4] = fmt"{gm:.4f}"
    csvLines.add fields.join(",")

  let csvPath = argValue("csv", "")
  if csvPath.len > 0:
    writeFile(csvPath, csvLines.join("\n") & "\n")
    echo "csv_written=", csvPath
  if failures > 0:
    quit("checksum benchmark failed: " & $failures & " check/gate failure(s)")

when isMainModule:
  main()
