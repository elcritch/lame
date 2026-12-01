## String-based adapters for the temporary-file operations in the fixtures.

import std/[dirs, files, os, syncio, tempfiles]
import lame/private/errors

proc createTempDir(prefix, suffix: string): string {.raises: LameError.} =
  try:
    # Darwin's default TMPDIR can make the Unix socket path too long.
    result = $tempfiles.createTempDir(prefix, suffix, path("/tmp"))
  except ErrorCode as error:
    raise LameError(msg: "create temp directory: " & $error)

proc createTempFile(
    prefix, suffix: string
): tuple[cfile: File, path: string] {.raises: LameError.} =
  try:
    let (file, name) = tempfiles.createTempFile(prefix, suffix)
    result = (file, $name)
  except ErrorCode as error:
    raise LameError(msg: "create temp file: " & $error)

proc removeDir(name: string) =
  try:
    dirs.removeDir(path(name))
  except ErrorCode as error:
    quit "remove temp directory: " & $error, 1

proc removeFile(name: string) =
  try:
    files.removeFile(path(name))
  except ErrorCode as error:
    quit "remove temp file: " & $error, 1
