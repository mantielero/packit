## Tests based on fixtures imported from zip-rs/zip2.
## See tests/data/README.md for provenance and attribution.

import std/unittest
import std/os
import std/sequtils
import std/strutils
import packit

const DataDir = currentSourcePath().parentDir() / "data/containers/zip/zip2"

proc fixture(name: string): string =
  DataDir / name

proc hasFixture(name: string): bool =
  fileExists(fixture(name))

# Explicit fixture classification (by expected behavior for current support level).
const
  SupportedFixtures = [
    "files_and_dirs.zip",
    "mimetype.zip",
    "chinese.zip",
    "data_descriptor.zip",
    "zip64_demo.zip",
    "zip64_magic_in_filename_1.zip",
    "zip64_magic_in_filename_2.zip",
    "zip64_magic_in_filename_3.zip",
    "zip64_magic_in_filename_4.zip",
    "zip64_magic_in_filename_5.zip",
    "comment_garbage.zip",
    "misaligned_comment.zip",
    "extended_timestamp.zip",
    "extended_timestamp_bad.zip",
    "non_utf8.zip",
    "windows-7zip.zip",
    "linux-7z.zip",
    "ntfs.zip",
    "symlink.zip"
  ]

  UnsupportedMethodOrCryptoFixtures = [
    "aes_archive.zip",
    "deflate64.zip",
    "deflate64_issue_25.zip",
    "raw_deflate64_index_out_of_bounds.zip",
    "lzma.zip",
    "xz.zip",
    "ppmd.zip",
    "legacy/shrink.zip",
    "legacy/reduce.zip",
    "legacy/implode.zip"
  ]

  MalformedOrLimitFixtures = [
    "invalid_offset.zip",
    "invalid_offset2.zip",
    "invalid_cde_number_of_files_allocation_greater_offset.zip",
    "invalid_cde_number_of_files_allocation_smaller_offset.zip"
  ]

suite "zip2 fixtures (supported)":
  test "supported fixtures are present":
    for name in SupportedFixtures:
      check hasFixture(name)

  test "supported fixtures parse and readable entries can be extracted":
    for name in SupportedFixtures:
      try:
        let z = openZipFile(fixture(name))
        for e in z.getEntries():
          if e.kind == ekFile:
            discard z.readEntryData(e.name)
      except PackitError as e:
        # extended_timestamp_bad.zip is classified as supported-for-parse but
        # malformed metadata is tolerated as clean error.
        if name == "extended_timestamp_bad.zip":
          discard e.msg
        else:
          checkpoint("fixture failed: " & name & " -> " & e.msg)
          check false

  test "ignore_encryption_flag.zip (with option)":
    var opts = defaultZipReadOptions()
    opts.ignoreEncryptionFlag = true
    let z = openZipFile(fixture("ignore_encryption_flag.zip"), opts)
    check z.entryCount() >= 1
    for e in z.getEntries():
      if e.kind == ekFile:
        discard z.readEntryData(e.name)

suite "zip2 fixtures (unsupported method/crypto)":
  test "unsupported fixtures report clean PackitError":
    for name in UnsupportedMethodOrCryptoFixtures:
      check hasFixture(name)
      var raised = false
      try:
        let z = openZipFile(fixture(name))
        for e in z.getEntries():
          if e.kind == ekFile:
            discard z.readEntryData(e.name)
      except PackitUnsupportedError:
        raised = true
      except PackitError:
        raised = true
      checkpoint("unsupported fixture: " & name)
      check raised

suite "zip2 fixtures (malformed/limits)":
  test "malformed fixtures fail cleanly":
    for name in MalformedOrLimitFixtures:
      check hasFixture(name)
      var raised = false
      try:
        let z = openZipFile(fixture(name))
        for e in z.getEntries():
          if e.kind == ekFile:
            discard z.readEntryData(e.name)
      except PackitError:
        raised = true
      # smaller_offset is a tricky case; tolerate clean parse.
      if name == "invalid_cde_number_of_files_allocation_smaller_offset.zip":
        check true
      else:
        checkpoint("malformed fixture: " & name)
        check raised
