## Entry-name normalization and safe extraction path helpers.
##
## Shared by container implementations (ZIP, tar, ...) so path-safety rules
## stay consistent across formats.

import std/os
import std/strutils
import ./types
import ./errors

proc normalizeEntryName*(name: string): string =
  ## Normalize an entry name for use inside an archive.
  ##
  ## - converts backslashes to slashes
  ## - rejects absolute paths / drive prefixes / NUL
  ## - rejects empty names and path traversal
  if name.len == 0:
    raise packitFormat("archive entry name cannot be empty")
  if name.contains('\0'):
    raise packitFormat("archive entry name contains NUL")
  var n = name.replace('\\', '/')
  # Reject absolute paths (unsafe in archives).
  if n.startsWith('/'):
    raise packitFormat("archive entry name is absolute: " & name)
  if n.len >= 2 and n[1] == ':':
    raise packitFormat("archive entry name has drive prefix: " & name)

  let parts = n.split('/')
  var clean: seq[string] = @[]
  for p in parts:
    if p.len == 0:
      continue
    if p == ".":
      continue
    if p == "..":
      raise packitFormat("archive entry name contains path traversal: " & name)
    clean.add(p)
  if clean.len == 0:
    raise packitFormat("archive entry name resolves to empty: " & name)
  result = clean.join("/")

proc normalizeZipName*(name: string): string =
  ## Backwards-compatible alias for ZIP users.
  normalizeEntryName(name)

proc isDirName*(name: string): bool =
  name.len > 0 and name[name.len - 1] == '/'

proc validateExtractName*(name: string; opts: ExtractOptions) =
  ## Validate an entry name before writing it to disk.
  if name.len == 0:
    raise packitFormat("Refusing to extract empty entry name")
  if name.contains('\0'):
    raise packitFormat("Refusing to extract entry with NUL byte: " & name)
  # Reject absolute paths / drive prefixes / UNC.
  if name.startsWith("/") or name.startsWith("\\"):
    raise packitFormat("Refusing to extract absolute path: " & name)
  if name.len >= 2 and name[1] == ':':
    raise packitFormat("Refusing to extract drive-prefixed path: " & name)
  let parts = name.replace('\\', '/').split('/')
  var depth = 0
  for p in parts:
    if p.len == 0 or p == ".": continue
    if p == "..":
      raise packitFormat("Refusing to extract path traversal: " & name)
    inc depth
  if opts.maxPathDepth > 0 and depth > opts.maxPathDepth:
    raise packitLimit("Extraction path depth exceeds limit: " & name)

proc safeOutputPath*(destDir, name: string; opts: ExtractOptions): string =
  ## Validate `name` and return a path inside `destDir`.
  ##
  ## Raises if the name is unsafe or would resolve outside `destDir`.
  validateExtractName(name, opts)
  let normalizedDest = absolutePath(normalizedPath(destDir))
  let outPath = destDir / name.replace('\\', '/').replace('/', DirSep)
  let normalizedOut = absolutePath(normalizedPath(outPath))
  if normalizedOut != normalizedDest and not normalizedOut.startsWith(normalizedDest & DirSep):
    raise packitFormat("Refusing to extract outside destination: " & name)
  outPath
