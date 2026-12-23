## packit - archive containers and compression codecs for Nim.
##
## ZIP/TAR containers, gzip/zlib/XZ single-stream formats and codecs.
##
## Basic usage:
##   import packit
##
##   var w = newZipFileWriter("out.zip")
##   w.addEntry("hello.txt", cast[seq[byte]]("Hello"))
##   w.close()
##
##   let z = openZipFile("out.zip")
##   let data = z.readEntryData("hello.txt")

import std/os
import std/strutils
import std/streams
import ./packit/errors
import ./packit/types
import ./packit/io
import ./packit/names
import ./packit/fsutil
import ./packit/cp437
import ./packit/codecs/codec_base
import ./packit/codecs/store
import ./packit/codecs/deflate
import ./packit/codecs/registry
import ./packit/containers/container_base
import ./packit/containers/gzip
import ./packit/containers/zlib
import ./packit/containers/xz
import ./packit/containers/lzma
import ./packit/containers/tar
import ./packit/containers/zip

export errors
export types
export io
export names
export fsutil
export cp437
export codec_base
export store
export deflate
export registry
export container_base
export gzip
export zlib
export xz
export lzma
export tar
export zip

# Convenience helpers

proc createZipFromFiles*(outPath: string; files: openArray[string];
                         rootDir: string = "";
                         opts: ZipWriteOptions = defaultZipWriteOptions()) =
  ## Create a ZIP archive from files on disk.
  ##
  ## If `rootDir` is provided, archive names are made relative to it.
  var w = newZipFileWriter(outPath, opts)
  try:
    for f in files:
      let name =
        if rootDir.len > 0:
          let rel = relativePath(f, rootDir)
          rel.replace('\\', '/')
        else:
          extractFilename(f)
      w.addFile(f, archiveName = name)
    w.close()
  except CatchableError as e:
    # Best-effort close on error (may leave incomplete archive).
    if not w.isNil and not w.closed:
      try:
        close(w)
      except CatchableError:
        discard
    raise e

proc extractZipFile*(zipPath: string; destDir: string;
                     opts: ZipReadOptions = defaultZipReadOptions()) =
  ## Extract a ZIP file to `destDir`.
  let z = openZipFile(zipPath, opts)
  extractAll(z, destDir)

proc appendToZipFile*(srcPath, destPath: string;
                      add: proc(w: ZipWriter);
                      readOpts: ZipReadOptions = defaultZipReadOptions();
                      writeOpts: ZipWriteOptions = defaultZipWriteOptions()) =
  ## Append entries to a ZIP by rewriting it to `destPath`.
  ##
  ## Existing entries are raw-copied (no recompression). The callback `add`
  ## receives the open writer and may add new entries before it is closed.
  ## The source file is never modified in place.
  var w = openZipRewriteWriter(srcPath, destPath, readOpts, writeOpts)
  var ok = false
  try:
    add(w)
    w.close()
    ok = true
  finally:
    if not ok and not w.isNil and not w.closed:
      try:
        w.stream.flush()
        if w.ownsStream:
          w.stream.close()
        w.closed = true
      except CatchableError:
        discard

proc appendZipFile*(path: string;
                    add: proc(w: ZipWriter);
                    readOpts: ZipReadOptions = defaultZipReadOptions();
                    writeOpts: ZipWriteOptions = defaultZipWriteOptions()) =
  ## Append entries to an existing ZIP by rewriting it safely.
  ##
  ## The archive is rewritten to a temporary file next to `path` and then
  ## replaces it. Existing entries are raw-copied (no recompression).
  let tmp = path & ".packit.tmp"
  var ok = false
  try:
    appendToZipFile(path, tmp, add, readOpts, writeOpts)
    if fileExists(path):
      removeFile(path)
    moveFile(tmp, path)
    ok = true
  finally:
    if not ok and fileExists(tmp):
      try:
        removeFile(tmp)
      except CatchableError:
        discard
