## Deterministic real-data corpus builder (Task 0, plan v2).
##
## Generates >= 8 MB under benchmarks/corpus/ from repository data:
##   text.nim.md  - concatenated Nim sources + Markdown docs
##   binary.bin   - a compiled executable (this benchmark itself)
##   data.json    - JSON derived from the text (structured records)
##   data.csv     - CSV derived from the same records
##   sources.tar  - a tar of the repo's source tree
##   already.gz   - gzip of the text (already-compressed case)
##
## The heavy files are NOT committed (.gitignore covers corpus/);
## only this script is versioned. Run:
##   nim c -r benchmarks/make_corpus.nim
import std/[os, strutils, json, tables, algorithm, times]
import packit

const
  CorpusDir = "benchmarks/corpus"
  MinTotal = 8 * 1024 * 1024

proc collectSources(root: string): seq[string] =
  ## Sorted list of text sources under root (Nim, Markdown and the
  ## vendored C/headers), excluding generated corpus/session dirs.
  for f in walkDirRec(root):
    if f.splitFile.ext in [".nim", ".md", ".c", ".h"] and
       "corpus" notin f and ".commandcode" notin f and
       "nimcache" notin f:
      result.add(f)
  result.sort()

proc readText(files: seq[string]): seq[byte] =
  for f in files:
    for c in readFile(f):
      result.add(byte(c))
    # Keep a separator so concatenated files stay parseable-ish.
    result.add(byte('\n'))
  # Pad deterministically to at least 4 MB by repeating the material
  # (real corpora are larger than this repo's text).
  if result.len > 0:
    let base = result
    while result.len < 6 * 1024 * 1024:
      result.add(base)

proc makeRecords(text: seq[byte]): seq[(string, string, int)] =
  ## Deterministic records derived from the text: line id, first
  ## words, length. Used for both JSON and CSV.
  var lines: seq[string] = @[]
  var cur = ""
  for b in text:
    if b == byte('\n'):
      lines.add(cur)
      cur = ""
    else:
      cur.add(char(b))
    if lines.len >= 4096:
      break
  for i, l in lines:
    let words = l.splitWhitespace
    let summary = if words.len > 6: words[0 .. 5].join(" ") else: l
    result.add(("line_" & $i, summary, l.len))

proc buildTar(srcRoot: string; files: seq[string]): seq[byte] =
  let tarPath = CorpusDir / "sources.tar"
  var w = newTarFileWriter(tarPath)
  for f in files:
    if f.endsWith(".nim"):
      w.addFile(f, relativePath(f, srcRoot).replace('\\', '/'))
  w.close()
  readFileBytes(tarPath)

when isMainModule:
  createDir(CorpusDir)
  let root = getCurrentDir()
  let files = collectSources(root)
  if files.len == 0:
    quit("no source files found under " & root)
  let text = readText(files)
  writeFile(CorpusDir / "text.nim.md", cast[string](text))

  # Binary case: the compiled executable of this benchmark if it
  # exists, otherwise the Nim compiler binary (always present).
  let selfExe = getAppFilename()
  if fileExists(selfExe):
    copyFile(selfExe, CorpusDir / "binary.bin")
  else:
    copyFile(getCurrentCompilerExe(), CorpusDir / "binary.bin")

  let records = makeRecords(text)
  var j = newJArray()
  for (id, summary, len) in records:
    j.add(%*{"id": id, "summary": summary, "len": len})
  writeFile(CorpusDir / "data.json", $j)

  var csv = "id,summary,len\n"
  for (id, summary, len) in records:
    csv.add(id & ",\"" & summary.replace("\"", "'") & "\"," & $len & "\n")
  writeFile(CorpusDir / "data.csv", csv)

  discard buildTar(root, files)

  writeFile(CorpusDir / "already.gz", cast[string](gzipCompress(text)))

  var total = 0'i64
  for f in walkDirRec(CorpusDir):
    total += getFileSize(f)
  echo "corpus files: ", files.len, " sources -> ", CorpusDir
  echo "total bytes: ", total
  if total < MinTotal:
    quit("corpus below 8 MB (" & $total & "); add more sources")
