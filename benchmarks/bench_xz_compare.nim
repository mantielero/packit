## Real-corpus XZ comparison benchmark against liblzma (X0).
##
## Measures packit and the liblzma reference (Python ``lzma`` module) on the
## same 5 real-corpus files at levels 1, 6 and 9, with release/ORC medians,
## output sizes, and peak memory. Each operation runs in a fresh child
## process so peak memory is read from inside that process via
## ``/proc/self/status`` VmHWM; a data-only baseline process is subtracted.
##
## Build the corpus first:
##   nim c -r benchmarks/make_corpus.nim
## Run:
##   nim c -r -d:release --mm:orc --path:src benchmarks/bench_xz_compare.nim
##   ... --gate               (exit 1 if a final threshold fails)
##   ... --csv:out.csv        (per-file comparison CSV)
##   ... --packit-csv:p.csv --lib-csv:l.csv
##   ... --files:binary.bin,data.csv --levels:1,6 --runs-comp:3 --runs-decomp:5
##   ... --python:python3
##
## The reference script is ``benchmarks/bench_xz_liblzma.py``. It emits the
## same CSV schema, and its measurements are also isolated per process.

import std/[algorithm, math, os, osproc, streams, strformat, strutils,
            tables]
import bench_timing
import packit

const
  CorpusDir = "benchmarks/corpus"
  DefaultFiles = ["binary.bin", "data.csv", "data.json", "sources.tar",
                  "text.nim.md"]
  CsvHeader = "impl,op,level,file,ms,size,vmhwm_kb,baseline_kb," &
              "mem_delta_kb,checked"

type
  Row = object
    impl, op, file: string
    level: int
    ms: float
    size: int64
    vmhwmKb, baselineKb, memDeltaKb: int64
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

proc readVmHwmKb(): int64 =
  ## Peak resident set size of this process (Linux /proc/self/status).
  when defined(linux):
    try:
      for line in lines("/proc/self/status"):
        if line.startsWith("VmHWM:"):
          var i = 6
          while i < line.len and line[i] in {' ', '\t'}:
            inc i
          var value = 0'i64
          while i < line.len and line[i] in {'0'..'9'}:
            value = value * 10 + int64(ord(line[i]) - ord('0'))
            inc i
          return value
    except CatchableError:
      discard
  0'i64

proc formatRow(r: Row): string =
  let checked = if r.checked: 1 else: 0
  fmt"{r.impl},{r.op},{r.level},{r.file},{r.ms:.4f},{r.size}," &
    fmt"{r.vmhwmKb},{r.baselineKb},{r.memDeltaKb},{checked}"

proc parseRow(line: string): Row =
  let parts = line.strip().split(',')
  if parts.len < 10:
    raise newException(ValueError, "Malformed CSV row: " & line)
  result.impl = parts[0]
  result.op = parts[1]
  result.level = parseInt(parts[2])
  result.file = parts[3]
  result.ms = parseFloat(parts[4])
  result.size = parseBiggestInt(parts[5])
  result.vmhwmKb = parseBiggestInt(parts[6])
  result.baselineKb = parseBiggestInt(parts[7])
  result.memDeltaKb = parseBiggestInt(parts[8])
  result.checked = parts[9].strip() == "1"

proc runProcess(exe: string; args: seq[string]): string =
  var p = startProcess(exe, args = args,
                       options = {poUsePath, poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(IOError,
      "command failed (" & $code & "): " & exe & "\n" & output)
  output.strip()

proc runChild() =
  let mode = argValue("mode", "")
  let filePath = argValue("file", "")
  let level = parseInt(argValue("level", "0"))
  let runs = max(1, parseInt(argValue("runs", "3")))
  let xzPath = argValue("xz", "")
  let baseline = parseBiggestInt(argValue("baseline", "0"))
  let name = extractFilename(filePath)
  var row = Row(impl: "packit", op: mode, file: name, level: level,
                baselineKb: baseline)

  case mode
  of "base_comp":
    let data = readFileBytes(filePath)
    doAssert data.len >= 0
    row.vmhwmKb = readVmHwmKb()
    row.baselineKb = row.vmhwmKb
    row.size = int64(data.len)
    row.checked = true
  of "base_decomp":
    let data = readFileBytes(filePath)
    let compressed = readFileBytes(xzPath)
    var output = newSeq[byte](data.len)
    # Touch the preallocated output so the baseline covers the data buffers
    # (original, compressed and decoded) but no codec state.
    if output.len > 0:
      output[0] = 0'u8
      output[^1] = 0'u8
    row.vmhwmKb = readVmHwmKb()
    row.baselineKb = row.vmhwmKb
    row.size = int64(compressed.len)
    row.checked = true
  of "comp":
    let data = readFileBytes(filePath)
    var opts = defaultXzOptions()
    opts.level = level
    var outBuf: seq[byte] = @[]
    outBuf = xzCompress(data, opts) # warm-up
    var samples = newSeq[float](runs)
    for i in 0 ..< runs:
      outBuf = @[]
      let t0 = wallSeconds()
      outBuf = xzCompress(data, opts)
      samples[i] = (wallSeconds() - t0) * 1000.0
    row.vmhwmKb = readVmHwmKb()
    row.memDeltaKb = max(0'i64, row.vmhwmKb - baseline)
    row.ms = median(samples)
    row.size = int64(outBuf.len)
    # Verify after recording VmHWM so decompression memory does not
    # contaminate the compression figure.
    let decoded = xzDecompress(outBuf)
    row.checked = decoded == data
    doAssert row.checked, "packit comp roundtrip mismatch: " & name &
      " L" & $level
    if xzPath.len > 0:
      let dir = parentDir(xzPath)
      if dir.len > 0:
        createDir(dir)
      writeFile(xzPath, cast[string](outBuf))
  of "decomp":
    let data = readFileBytes(filePath)
    let compressed = readFileBytes(xzPath)
    var outBuf: seq[byte] = @[]
    outBuf = xzDecompress(compressed) # warm-up
    var samples = newSeq[float](runs)
    for i in 0 ..< runs:
      outBuf = @[]
      let t0 = wallSeconds()
      outBuf = xzDecompress(compressed)
      samples[i] = (wallSeconds() - t0) * 1000.0
    row.vmhwmKb = readVmHwmKb()
    row.memDeltaKb = max(0'i64, row.vmhwmKb - baseline)
    row.ms = median(samples)
    row.size = int64(compressed.len)
    row.checked = outBuf == data
    doAssert row.checked, "packit decomp mismatch: " & name &
      " L" & $level
  else:
    raise newException(ValueError, "Unknown child mode: " & mode)

  echo formatRow(row)

proc parseCsv(path: string): seq[Row] =
  for line in lines(path):
    let s = line.strip()
    if s.len == 0 or s == CsvHeader:
      continue
    result.add parseRow(s)

proc indexRows(rows: seq[Row]; impl: string):
    Table[string, Row] =
  for r in rows:
    if r.impl == impl:
      result[r.op & ":" & r.file & ":" & $r.level] = r

proc requireRow(t: Table[string, Row]; op, file: string; level: int): Row =
  let key = op & ":" & file & ":" & $level
  if not t.hasKey(key):
    raise newException(KeyError, "Missing benchmark row: " & key)
  t[key]

proc memRatio(packitKb, libKb: int64): float =
  if libKb > 0:
    float(max(0'i64, packitKb)) / float(libKb)
  elif packitKb > 0:
    999.0
  else:
    1.0

proc runMain() =
  let corpus = absolutePath(argValue("corpus", CorpusDir))
  if not dirExists(corpus):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  let fileList = argValue("files", DefaultFiles.join(",")).split(',')
  let levels = block:
    var res: seq[int] = @[]
    for part in argValue("levels", "1,6,9").split(','):
      if part.len > 0:
        res.add parseInt(part)
    res
  var levelsCsv = ""
  for lvl in levels:
    if levelsCsv.len > 0:
      levelsCsv.add ","
    levelsCsv.add $lvl
  let runsComp = max(1, parseInt(argValue("runs-comp", "3")))
  let runsDecomp = max(1, parseInt(argValue("runs-decomp", "5")))
  for name in fileList:
    if not fileExists(corpus / name):
      quit("corpus file missing: " & name)

  let self = getAppFilename()
  let tmpRoot = getTempDir() / ("packit_xz_compare_" & $getCurrentProcessId())
  createDir(tmpRoot)
  defer:
    if dirExists(tmpRoot):
      removeDir(tmpRoot)

  var packitRows: seq[Row] = @[]
  for name in fileList:
    let path = corpus / name
    let baseComp = parseBiggestInt(runProcess(self, @[
      "--mode:base_comp", "--file:" & path]).split(',')[6])
    for level in levels:
      let xzPath = tmpRoot / ("packit_" & name & ".L" & $level & ".xz")
      let compLine = runProcess(self, @[
        "--mode:comp", "--file:" & path, "--level:" & $level,
        "--runs:" & $runsComp, "--xz:" & xzPath,
        "--baseline:" & $baseComp])
      packitRows.add parseRow(compLine)

      let baseDec = parseBiggestInt(runProcess(self, @[
        "--mode:base_decomp", "--file:" & path, "--level:" & $level,
        "--xz:" & xzPath]).split(',')[6])
      let decLine = runProcess(self, @[
        "--mode:decomp", "--file:" & path, "--level:" & $level,
        "--runs:" & $runsDecomp, "--xz:" & xzPath,
        "--baseline:" & $baseDec])
      packitRows.add parseRow(decLine)

  let packitCsvPath = argValue("packit-csv", "")
  if packitCsvPath.len > 0:
    var lines = @[CsvHeader]
    for r in packitRows:
      lines.add formatRow(r)
    writeFile(packitCsvPath, lines.join("\n") & "\n")

  var libRows: seq[Row] = @[]
  let libCsvArg = argValue("lib-csv", "")
  if libCsvArg.len > 0:
    libRows = parseCsv(libCsvArg)
  else:
    let py = argValue("python", getEnv("PYTHON", "python3"))
    let refScript = currentSourcePath().parentDir() /
                    "bench_xz_liblzma.py"
    let refCsvPath = tmpRoot / "liblzma.csv"
    discard runProcess(py, @[
      refScript, "--corpus:" & corpus,
      "--files:" & fileList.join(","),
      "--levels:" & levelsCsv,
      "--runs-comp:" & $runsComp,
      "--runs-decomp:" & $runsDecomp,
      "--out:" & refCsvPath])
    libRows = parseCsv(refCsvPath)

  let pRows = indexRows(packitRows, "packit")
  let lRows = indexRows(libRows, "liblzma")

  var csvLines = @[
    "file,level,packit_comp_ms,lib_comp_ms,comp_time_ratio," &
    "packit_comp_bytes,lib_comp_bytes,size_ratio," &
    "packit_dec_ms,lib_dec_ms,dec_time_ratio," &
    "packit_comp_mem_kb,lib_comp_mem_kb,comp_mem_ratio," &
    "packit_dec_mem_kb,lib_dec_mem_kb,dec_mem_ratio"
  ]
  var failures = 0

  echo "file,level,comp_time,comp_size,dec_time,comp_mem,dec_mem"
  for level in levels:
    var compTimes, compSizes, decTimes: seq[float] = @[]
    var compMems, decMems: seq[float] = @[]
    for name in fileList:
      let pc = requireRow(pRows, "comp", name, level)
      let lc = requireRow(lRows, "comp", name, level)
      let pd = requireRow(pRows, "decomp", name, level)
      let ld = requireRow(lRows, "decomp", name, level)
      if not (pc.checked and lc.checked and pd.checked and ld.checked):
        raise newException(ValueError,
          "unchecked roundtrip for " & name & " L" & $level)

      let ct = if lc.ms > 0.0: pc.ms / lc.ms else: 0.0
      let cs = if lc.size > 0: float(pc.size) / float(lc.size) else: 0.0
      let dt = if ld.ms > 0.0: pd.ms / ld.ms else: 0.0
      let cm = memRatio(pc.memDeltaKb, lc.memDeltaKb)
      let dm = memRatio(pd.memDeltaKb, ld.memDeltaKb)
      compTimes.add ct
      compSizes.add cs
      decTimes.add dt
      compMems.add cm
      decMems.add dm

      echo fmt"{name:<16} L{level} comp_time={ct:5.2f}x " &
        fmt"comp_size={cs:5.3f}x dec_time={dt:5.2f}x " &
        fmt"comp_mem={cm:5.2f}x dec_mem={dm:5.2f}x"
      csvLines.add fmt"{name},{level},{pc.ms:.4f},{lc.ms:.4f},{ct:.4f}," &
        fmt"{pc.size},{lc.size},{cs:.4f},{pd.ms:.4f},{ld.ms:.4f},{dt:.4f}," &
        fmt"{pc.memDeltaKb},{lc.memDeltaKb},{cm:.4f}," &
        fmt"{pd.memDeltaKb},{ld.memDeltaKb},{dm:.4f}"

    let gct = geoMean(compTimes)
    let gcs = geoMean(compSizes)
    let gdt = geoMean(decTimes)
    let gcm = geoMean(compMems)
    let gdm = geoMean(decMems)
    echo fmt"--- L{level} geo mean: comp_time={gct:5.2f}x " &
      fmt"comp_size={gcs:5.3f}x dec_time={gdt:5.2f}x " &
      fmt"comp_mem={gcm:5.2f}x dec_mem={gdm:5.2f}x"
    let sizeLimit = if level == 1: 1.05 else: 1.02
    let compTimeOk = gct <= 1.5
    let compSizeOk = gcs <= sizeLimit
    let decTimeOk = gdt <= 1.5
    var reasons: seq[string] = @[]
    if not compTimeOk:
      reasons.add fmt"comp_time {gct:.2f}x > 1.50x"
    if not compSizeOk:
      reasons.add fmt"comp_size {gcs:.3f}x > {sizeLimit:.3f}x"
    if not decTimeOk:
      reasons.add fmt"dec_time {gdt:.2f}x > 1.50x"
    if reasons.len == 0:
      echo fmt"gate L{level}: OK"
    else:
      inc failures
      echo fmt"gate L{level}: FAIL (" & reasons.join("; ") & ")"
    var geoFields = newSeq[string](17)
    geoFields[0] = "ALL"
    geoFields[1] = $level
    geoFields[4] = fmt"{gct:.4f}"
    geoFields[7] = fmt"{gcs:.4f}"
    geoFields[10] = fmt"{gdt:.4f}"
    geoFields[13] = fmt"{gcm:.4f}"
    geoFields[16] = fmt"{gdm:.4f}"
    csvLines.add geoFields.join(",")

  let csvPath = argValue("csv", "")
  if csvPath.len > 0:
    writeFile(csvPath, csvLines.join("\n") & "\n")
    echo "csv_written=", csvPath
  if hasFlag("gate") and failures > 0:
    quit("GATE FAILED: " & $failures & " level(s) over threshold")

when isMainModule:
  if argValue("mode", "").len > 0:
    runChild()
    quit(0)
  runMain()
