## Filesystem metadata helpers shared by container extraction code.
##
## Permissions are restricted to the traditional rwx bits: setuid, setgid and
## sticky bits are never restored from an archive.

import std/os
import std/strutils
import ./errors

proc unixModePermissions*(mode: uint32): set[FilePermission] =
  ## Convert Unix mode permission bits to a Nim `FilePermission` set.
  ## File-type bits and setuid/setgid/sticky bits are ignored.
  if (mode and 0o400'u32) != 0: result.incl(fpUserRead)
  if (mode and 0o200'u32) != 0: result.incl(fpUserWrite)
  if (mode and 0o100'u32) != 0: result.incl(fpUserExec)
  if (mode and 0o040'u32) != 0: result.incl(fpGroupRead)
  if (mode and 0o020'u32) != 0: result.incl(fpGroupWrite)
  if (mode and 0o010'u32) != 0: result.incl(fpGroupExec)
  if (mode and 0o004'u32) != 0: result.incl(fpOthersRead)
  if (mode and 0o002'u32) != 0: result.incl(fpOthersWrite)
  if (mode and 0o001'u32) != 0: result.incl(fpOthersExec)

proc unixModeIsSymlink*(mode: uint32): bool =
  ## True when the Unix file-type bits describe a symlink.
  (mode and 0o170000'u32) == 0o120000'u32

proc unixModeIsDirectory*(mode: uint32): bool =
  ## True when the Unix file-type bits describe a directory.
  (mode and 0o170000'u32) == 0o040000'u32

proc applyUnixPermissions*(path: string; mode: uint32) =
  ## Apply permission bits to `path`. Ignores failures (best effort).
  if (mode and 0o777'u32) == 0'u32:
    return
  try:
    setFilePermissions(path, unixModePermissions(mode))
  except CatchableError:
    discard

proc safeSymlinkTarget*(destDir, linkPath, target: string) =
  ## Validate that a link `target` stays within `destDir`.
  ##
  ## Absolute targets and drive-prefixed targets are rejected. Relative
  ## targets are resolved against the link's directory and must stay inside
  ## `destDir`. Returns nothing; raises `PackitFormatError` on unsafe targets.
  if target.len == 0:
    raise packitFormat("Refusing to create symlink with empty target: " & linkPath)
  if target.contains('\0'):
    raise packitFormat("Symlink target contains NUL: " & linkPath)
  let t = target.replace('\\', '/')
  if t.startsWith("/") or (t.len >= 2 and t[1] == ':'):
    raise packitFormat("Refusing to create symlink with absolute target: " & target)
  let root = absolutePath(normalizedPath(destDir))
  let linkDir = parentDir(linkPath)
  let resolved = absolutePath(normalizedPath(linkDir / t))
  if resolved != root and not resolved.startsWith(root & DirSep):
    raise packitFormat("Refusing to create symlink escaping destination: " & target)
