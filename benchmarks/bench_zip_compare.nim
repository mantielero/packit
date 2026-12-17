## Real-corpus ZIP container benchmark (packit) - comparable to zip2 bench.
##
## Build the corpus first:  nim c -r benchmarks/make_corpus.nim
## Run:
##   nim c -r -d:release --path:src --mm:orc benchmarks/bench_zip_compare.nim
##
## The archive contains every non-empty file in `benchmarks/corpus` as one
## deflate-6 entry (and the same with store). `benchmarks/zip2bench_main.rs`
## builds and reads the same archive layout with zip2-rs.
import std/[times, strformat, os, algorithm, strutils]
import packit

const CorpusDir = "benchmarks/corpus"

proc vmHwmKb(): int =
  when defined(linux):
    if fileExists("/proc/self/status"):
      for line in lines("/proc/self/status"):
        if line.startsWith("VmHWM:"):
          let parts = line.splitWhitespace()
          if parts.len >= 2:
            return parseInt(parts[1])
  -1

proc loadCorpus(): seq[tuple[name: string, data: seq[byte]]] =
  var files: seq[string] = @[]
  for f in walkDirRec(CorpusDir):
    files.add(f)
  files.sort()
  for path in files:
    let data = cast[seq[byte]](readFile(path))
    if data.len > 0:
      result.add((extractFilename(path), data))

proc benchZip(label: string; files: seq[tuple[name: string, data: seq[byte]]];
              compression: CodecKind) =
  let tmp = getTempDir() / "packit_bench_cmp.zip"
  defer:
    if fileExists(tmp): removeFile(tmp)

  let totalExpected = block:
    var total = 0
    for (_, data) in files: total += data.len
    total

  let t0 = cpuTime()
  var w = newZipFileWriter(tmp, ZipWriteOptions(compression: compression,
                                                level: CompressionLevel(6)))
  for (name, data) in files:
    w.addEntry(name, data, compression = compression)
  w.close()
  let t1 = cpuTime()

  let archiveSize = getFileSize(tmp)
  let t2 = cpuTime()
  let z = openZipFile(tmp)
  var total = 0
  for e in z.getEntries():
    if e.kind == ekFile:
      total += z.readEntryData(e.name).len
  let t3 = cpuTime()
  doAssert total == totalExpected
  echo fmt"packit-zip {label:20} write={(t1-t0)*1000:8.2f} ms  read={(t3-t2)*1000:8.2f} ms  archive={archiveSize:10} bytes  entries={files.len}"

when isMainModule:
  if not dirExists(CorpusDir):
    quit("corpus missing: run `nim c -r benchmarks/make_corpus.nim` first")
  let files = loadCorpus()
  benchZip("real corpus deflate-6", files, ccDeflate)
  benchZip("real corpus store", files, ccStore)
  let hwm = vmHwmKb()
  if hwm >= 0:
    echo "vmhwm_kb=", hwm
