## ZIP extraction helpers.
##
## Kept separate from the reader core so parsing/reading stays focused.

import std/os
import std/streams
import ../types
import ../errors
import ../io
import ../names
import ../fsutil
import ./zip_reader
export zip_reader

proc extractEntryTo*(z: ZipArchive; name, outPath: string;
                     overwrite: bool = false;
                     preserveTimestamp: bool = true;
                     preservePermissions: bool = false): uint64 =
  ## Extract a single entry to `outPath` without buffering stored entries.
  ##
  ## The destination directory is created as needed. When `verifyCrc` is on,
  ## the file may be written before a checksum error is reported.
  ## Symlink entries are not followed: use `extractAll` with `spCreate`.
  let idx = z.findEntryIndex(name)
  if idx < 0:
    raise packitFormat("ZIP entry not found: " & name)
  if unixModeIsSymlink(z.entries[idx].info.unixMode):
    raise packitUnsupported("Refusing to extract symlink entry as a file: " & name)
  if not overwrite and fileExists(outPath):
    raise packitIO("Refusing to overwrite existing file: " & outPath)
  let parent = parentDir(outPath)
  if parent.len > 0:
    createDir(parent)
  let s = newFileStream(outPath, fmWrite)
  if s.isNil:
    raise packitIO("Cannot open output file for writing: " & outPath)
  try:
    result = z.readEntryTo(name, s)
  except CatchableError:
    let err = getCurrentException()
    s.close()
    # Remove the partial output so a failed extraction does not leave garbage.
    try:
      if fileExists(outPath): removeFile(outPath)
    except CatchableError:
      discard
    raise err
  s.close()
  if preserveTimestamp:
    if z.entries[idx].info.modified.hasValue:
      try:
        setLastModificationTime(outPath, z.entries[idx].info.modified.value)
      except CatchableError:
        discard
  if preservePermissions:
    applyUnixPermissions(outPath, z.entries[idx].info.unixMode)

proc zipLinkTarget(z: ZipArchive; index: int): string =
  ## Read a symlink entry's target (stored as the entry payload).
  toString(z.readEntryData(index))

proc extractAll*(z: ZipArchive; destDir: string; opts: ExtractOptions = defaultExtractOptions()) =
  ## Extract all entries into `destDir`.
  ##
  ## Creates directories as needed. Rejects path traversal and unsafe paths.
  createDir(destDir)
  var total: uint64 = 0
  for i, rec in z.entries:
    let name = rec.info.name
    let outPath = safeOutputPath(destDir, name, opts)

    if rec.info.kind == ekDirectory:
      createDir(outPath)
      if opts.preservePermissions:
        applyUnixPermissions(outPath, rec.info.unixMode)
      continue

    if unixModeIsSymlink(rec.info.unixMode):
      case opts.symlinkPolicy
      of spReject:
        raise packitUnsupported("Refusing to extract symlink entry: " & name)
      of spSkip:
        continue
      of spCreate:
        let target = zipLinkTarget(z, i)
        safeSymlinkTarget(destDir, outPath, target)
        let parent = parentDir(outPath)
        if parent.len > 0:
          createDir(parent)
        if not opts.overwrite and (fileExists(outPath) or symlinkExists(outPath)):
          raise packitIO("Refusing to overwrite existing path: " & outPath)
        try:
          createSymlink(target, outPath)
        except CatchableError:
          raise packitUnsupported("Cannot create symlink: " & outPath)
        continue

    let parent = parentDir(outPath)
    if parent.len > 0:
      createDir(parent)

    if not opts.overwrite and fileExists(outPath):
      raise packitIO("Refusing to overwrite existing file: " & outPath)

    let s = newFileStream(outPath, fmWrite)
    if s.isNil:
      raise packitIO("Cannot open output file for writing: " & outPath)
    var written: uint64 = 0
    try:
      written = z.readEntryTo(i, s)
    except CatchableError:
      let err = getCurrentException()
      s.close()
      try:
        if fileExists(outPath): removeFile(outPath)
      except CatchableError:
        discard
      raise err
    s.close()

    if opts.preserveTimestamps and rec.info.modified.hasValue:
      try:
        setLastModificationTime(outPath, rec.info.modified.value)
      except CatchableError:
        discard

    if opts.preservePermissions:
      applyUnixPermissions(outPath, rec.info.unixMode)

    total += written
    if z.opts.maxTotalDecompressed > 0'u64 and total > z.opts.maxTotalDecompressed:
      try:
        if fileExists(outPath): removeFile(outPath)
      except CatchableError:
        discard
      raise packitLimit("Total decompressed size exceeds limit")
