## True in-place ZIP append (splice).
##
## Opens an existing archive read/write, seeks to the central-directory
## offset, and appends new local entries there. Existing local entries
## are left byte-for-byte untouched: no recompression, no rewrite.
## `close` rewrites only the central directory + EOCD (preserving the
## archive comment) and truncates any stale tail beyond the new CD.
##
## Safety: append refuses archives whose layout is not a clean splice
## point — a non-zero `cdOffset` is required, the CD must start exactly
## where the last local entry (including its data descriptor, if any)
## ends, and no entry may carry unsupported features that would make
## the preserved prefix ambiguous (multi-disk is checked by the reader;
## encrypted entries are rejected because `verifyCrc` reading is not
## meaningful for them here). A file with a prepended stub (self-extracting
## prefix) is rejected: `cdOffset` would not match the local-data end.
##
## Failure semantics: appending overwrites the old CD in place. If an
## error occurs after new entries were written but before `close`
## completes, the file is left inconsistent (discard it). Callers that
## need crash safety should prefer the rewrite helpers
## (`appendZipFile`), which replace the file atomically via a temp file.

import std/os
import std/streams
import ../types
import ../errors
import ../io
import ../fsutil
import ./zip_format
import ./zip_ranges
import ./zip_writer

proc localEntryEnd*(z: ZipArchive; rec: ZipEntryRecord): int64 =
  ## End offset (one past the last byte) of an entry's local record:
  ## local header + name + extra + compressed payload + data descriptor.
  let (payloadOff, compSize) = z.readLocalPayloadRange(rec)
  var endOff = payloadOff + int64(compSize)
  if (rec.flags and FlagDataDescriptor) != 0'u16:
    # Data descriptor: optional signature + CRC + sizes. Size depends on
    # whether the entry used ZIP64 (64-bit sizes: 24 or 28 bytes total).
    # Probe the signature; without it the descriptor is 16 (or 24) bytes.
    let hasSig = endOff + 4 <= z.archiveSize() and
      z.readArchiveU32LE(endOff) == SigDataDescriptor
    let base = if hasSig: endOff + 4 else: endOff
    let ddSize = if z.readArchiveRange(base, 4).len == 4 and
                    (rec.versionNeeded >= ZipVersionZip64 or
                     rec.info.size >= uint64(Zip64Sentinel32) or
                     rec.info.compressedSize >= uint64(Zip64Sentinel32)):
                   20 # crc(4) + comp(8) + uncomp(8)
                 else:
                   12 # crc(4) + comp(4) + uncomp(4)
    endOff = base + int64(ddSize)
  endOff

proc validateAppendable*(z: ZipArchive; path: string) =
  ## Raise if `z` cannot be safely spliced at its central directory.
  if z.sourceKind != zskFile:
    raise packitUnsupported("In-place append requires a file-backed archive: " & path)
  if z.cdOffset == 0'u64 and z.entries.len > 0:
    raise packitFormat("Refusing in-place append: central directory offset is zero")
  # The splice point must be exactly where local data ends. For archives
  # with entries, the last entry's local record end must equal cdOffset;
  # for empty archives cdOffset must be 0 (EOCD-only file).
  if z.entries.len == 0:
    if z.cdOffset != 0'u64:
      raise packitFormat("Refusing in-place append: empty archive has non-zero central directory offset")
    return
  let lastEnd = z.localEntryEnd(z.entries[^1])
  if uint64(lastEnd) != z.cdOffset:
    raise packitFormat("Refusing in-place append: central directory does not follow local data " &
      "(last entry ends at " & $lastEnd & ", cdOffset is " & $z.cdOffset & ")")
  for rec in z.entries:
    if (rec.flags and FlagEncrypted) != 0'u16:
      raise packitUnsupported("In-place append over encrypted entries is not supported: " & rec.info.name)

proc openZipAppendWriter*(archive: ZipArchive; path: string;
                          writeOpts: ZipWriteOptions): ZipWriter =
  ## Create a writer positioned at `archive`'s central directory.
  ##
  ## The archive must have been opened from `path`. New entries are
  ## appended starting at `archive.cdOffset`; existing entries keep
  ## their offsets, flags, extras, comments and external attributes.
  ## The archive comment is preserved unless `writeOpts.comment` is set.
  archive.validateAppendable(path)
  let s = newFileStream(path, fmReadWriteExisting)
  if s.isNil:
    raise packitIO("Cannot open ZIP file for append: " & path)
  s.setPosition(int(archive.cdOffset))
  var opts = writeOpts
  if opts.comment.len == 0:
    opts.comment = archive.comment
  result = ZipWriter(
    stream: s,
    ownsStream: true,
    path: path,
    opts: opts,
    entries: archive.entries,
    closed: false,
    appendMode: true
  )

proc openZipAppendWriter*(path: string;
                          readOpts: ZipReadOptions = defaultZipReadOptions();
                          writeOpts: ZipWriteOptions = defaultZipWriteOptions()): ZipWriter =
  ## Open `path` for true in-place append (splice).
  ##
  ## Existing local entries are preserved byte-for-byte; only new
  ## entries and a rewritten central directory are written. See the
  ## module doc for the failure semantics.
  var arc = openZipFile(path, readOpts)
  try:
    result = arc.openZipAppendWriter(path, writeOpts)
  finally:
    close(arc)

proc appendInPlace*(path: string;
                    add: proc(w: ZipWriter);
                    readOpts: ZipReadOptions = defaultZipReadOptions();
                    writeOpts: ZipWriteOptions = defaultZipWriteOptions()) =
  ## Append entries to `path` in place via `add`, then rewrite only the
  ## central directory. Existing entries are never rewritten.
  var w = openZipAppendWriter(path, readOpts, writeOpts)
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
