## Опции сборки и пути по умолчанию.

import std/[os, strutils]

const CvnVersion* = "0.29.0"

type
  Verbosity* = enum
    vQuiet, vNormal, vVerbose

  BuildOptions* = object
    entry*: string
    outFile*: string
    emitCDir*: string
    emitCSingle*: string
    cc*: string
    cflags*: string
    ldflags*: string
    release*: bool
    runtimePath*: string
    profile*: string
    searchPaths*: seq[string]
    dumpAst*: bool
    dumpHir*: bool
    keepTemp*: bool
    cacheDir*: string
    noCache*: bool
    cacheMaxAgeDays*: int
    cacheMaxSizeMb*: int
    workers*: int
    stackKb*: int
    verbosity*: Verbosity

proc defaultSearchPaths*(): seq[string] =
  let app = getAppDir()
  for cand in [app / "stdlib", app / ".." / "stdlib"]:
    if dirExists(cand):
      result.add cand
  if result.len == 0:
    result.add "stdlib"

proc defaultRuntimePath*(): string =
  let app = getAppDir()
  for cand in [app / "runtime", app / ".." / "runtime"]:
    if fileExists(cand / "cvnrt.h"):
      return cand
  "runtime"

proc defaultCacheDir*(): string =
  let envDir = getEnv("CVN_CACHE_DIR")
  if envDir.len > 0:
    return envDir
  when defined(windows):
    let local = getEnv("LOCALAPPDATA")
    if local.len > 0:
      return local / "cvn" / "cache"
    return getTempDir() / "cvn-cache"
  else:
    let xdg = getEnv("XDG_CACHE_HOME")
    if xdg.len > 0:
      return xdg / "cvn"
    return getHomeDir() / ".cache" / "cvn"

proc splitPaths*(s: string): seq[string] =
  for p in s.split(PathSep):
    if p.len > 0:
      result.add p
