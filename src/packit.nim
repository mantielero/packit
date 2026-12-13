## packit - archive containers and compression codecs for Nim.
##
## ZIP container (Store/Deflate), plus gzip/zlib single-stream wrappers.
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
