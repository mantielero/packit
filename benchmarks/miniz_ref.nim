## Runner for the optional Rust `miniz_oxide` raw-DEFLATE reference helper.
##
## Build the helper once:
##   cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml
## The benchmarks also accept `--miniz-bin:<path>` to point at another build.

import std/[os, osproc, streams, strutils]

const
  DefaultMinizRefPath* = "benchmarks/miniz_oxide_ref/target/release/miniz_oxide_ref"

type
  MinizRefResult* = object
    ms*: float
    inputBytes*: int
    outputBytes*: int

proc resolveMinizRef*(overridePath: string): string =
  ## Find the miniz_oxide helper binary, failing with build instructions.
  let candidates =
    if overridePath.len > 0:
      @[overridePath, overridePath & ".exe"]
    else:
      @[DefaultMinizRefPath, DefaultMinizRefPath & ".exe"]
  for cand in candidates:
    if fileExists(cand):
      return cand
  if overridePath.len == 0:
    let onPath = findExe("miniz_oxide_ref")
    if onPath.len > 0:
      return onPath
  quit("miniz_oxide reference helper not found; build it with:\n" &
       "  cargo build --release --offline --manifest-path benchmarks/miniz_oxide_ref/Cargo.toml\n" &
       "or pass --miniz-bin:<path>")

proc runMinizRef(exe, mode: string; args: seq[string]): MinizRefResult =
  let p = startProcess(exe, args = @[mode] & args,
                       options = {poUsePath, poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(IOError,
      "miniz_oxide helper failed (" & $code & "): " & exe & "\n" & output)
  let msKey = if mode == "compress": "comp_ms" else: "dec_ms"
  var haveMs, haveIn, haveOut = false
  for tok in output.splitWhitespace():
    let parts = tok.split('=', 1)
    if parts.len != 2:
      continue
    case parts[0]
    of "comp_ms", "dec_ms":
      if parts[0] == msKey:
        result.ms = parseFloat(parts[1])
        haveMs = true
    of "input_bytes":
      result.inputBytes = parseInt(parts[1])
      haveIn = true
    of "output_bytes":
      result.outputBytes = parseInt(parts[1])
      haveOut = true
    else:
      discard
  if not (haveMs and haveIn and haveOut):
    raise newException(IOError,
      "unexpected miniz_oxide helper output: " & output.strip())

proc minizCompress*(exe, path: string; level, runs: int): MinizRefResult =
  runMinizRef(exe, "compress", @[path, $level, $runs])

proc minizDecompress*(exe, compressedPath, expectedPath: string;
                      runs: int): MinizRefResult =
  runMinizRef(exe, "decompress", @[compressedPath, expectedPath, $runs])

var tempCounter = 0

proc minizDecompressBytes*(exe: string; compressed: seq[byte];
                           expectedPath: string; runs: int): MinizRefResult =
  ## Decompress an in-memory raw-DEFLATE stream via a temporary file.
  inc tempCounter
  let tmpPath = getTempDir() /
    ("packit_miniz_" & $getCurrentProcessId() & "_" & $tempCounter & ".deflate")
  block:
    let f = open(tmpPath, fmWrite)
    if compressed.len > 0:
      discard f.writeBuffer(unsafeAddr compressed[0], compressed.len)
    f.close()
  try:
    result = runMinizRef(exe, "decompress", @[tmpPath, expectedPath, $runs])
  finally:
    if fileExists(tmpPath):
      removeFile(tmpPath)
