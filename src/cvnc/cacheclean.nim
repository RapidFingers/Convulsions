## Очистка объектного кэша: возраст, размер, active-build markers.

import std/[os, times, strutils, algorithm, sequtils]
import diag, options, style

const
  CacheLockName = ".clean.lock"
  ActivePrefix = ".active."
  MaxMarkerAgeHours = 2

type
  CleanOptions* = object
    cacheDir*: string
    all*: bool
    olderThanDays*: int
    maxSizeMb*: int
    dryRun*: bool
    force*: bool
    quiet*: bool
    verbose*: bool

  CacheEntry = object
    path: string
    size: int64
    used: Time
    kind: string

proc cacheRoot*(explicit: string): string =
  absolutePath(if explicit.len > 0: explicit else: defaultCacheDir())

proc touchPath*(path: string) =
  try:
    if fileExists(path):
      setLastModificationTime(path, getTime())
    else:
      createDir(parentDir(path))
      writeFile(path, "")
  except OSError:
    discard

proc pathUsed(path: string): Time =
  let marker = path / ".last-used"
  if fileExists(marker):
    try:
      return getLastModificationTime(marker)
    except OSError:
      discard
  try:
    getLastModificationTime(path)
  except OSError:
    getTime()

proc dirSize(path: string): int64 =
  if fileExists(path):
    try:
      return getFileSize(path)
    except OSError:
      return 0
  if not dirExists(path):
    return 0
  for p in walkDirRec(path):
    try:
      result += getFileSize(p)
    except OSError:
      discard

proc activeBuilds(root: string): seq[string] =
  if not dirExists(root):
    return
  let cutoff = getTime() - initDuration(hours = MaxMarkerAgeHours)
  for f in walkFiles(root / (ActivePrefix & "*")):
    try:
      if getLastModificationTime(f) >= cutoff:
        result.add f
    except OSError:
      discard

proc cleanLockPath(root: string): string = root / CacheLockName

proc lockFresh(path: string): bool =
  if not fileExists(path):
    return false
  try:
    getLastModificationTime(path) >=
      getTime() - initDuration(hours = MaxMarkerAgeHours)
  except OSError:
    false

proc collectEntries(root: string): seq[CacheEntry] =
  if not dirExists(root):
    return
  for kind, path in walkDir(root):
    if kind == pcDir and not path.extractFilename().startsWith(".") and
       path.extractFilename() notin ["src", "pre"]:
      result.add CacheEntry(path: path, size: dirSize(path),
                            used: pathUsed(path), kind: "namespace")
  let src = root / "src"
  if dirExists(src):
    for kind, path in walkDir(src):
      if kind == pcDir:
        result.add CacheEntry(path: path, size: dirSize(path),
                              used: pathUsed(path), kind: "src")
  let pre = root / "pre"
  if dirExists(pre):
    for kind, path in walkDir(pre):
      if kind == pcFile:
        result.add CacheEntry(path: path, size: dirSize(path),
                              used: path.pathUsed(), kind: "pre")

proc removeEntry(entry: CacheEntry) =
  try:
    if dirExists(entry.path):
      removeDir(entry.path)
    elif fileExists(entry.path):
      removeFile(entry.path)
  except OSError:
    discard

proc fmtMb(n: int64): string =
  formatFloat(float(n) / (1024.0 * 1024.0), ffDecimal, 2)

proc doClean(root: string; opts: CleanOptions): int

proc cleanCache*(opts: CleanOptions): int =
  let root = cacheRoot(opts.cacheDir)
  if not dirExists(root):
    if not opts.quiet:
      emit(stdout, kInfo, "cache: " & root & " (пусто)")
    return 0
  if not opts.dryRun:
    let lock = cleanLockPath(root)
    if lockFresh(lock) and not opts.force:
      fail("E-CACHE-BUSY", root, 0, 0,
           "очистка кэша уже идёт", "повторите позже или --force")
    let active = activeBuilds(root)
    if active.len > 0 and not opts.force:
      fail("E-CACHE-BUSY", root, 0, 0,
           "кэш используется активной сборкой: " & active.join(", "),
           "дождитесь завершения или --force")
    createDir(root)
    writeFile(lock, $getCurrentProcessId())
    try:
      result = doClean(root, opts)
    finally:
      if fileExists(lock):
        removeFile(lock)
  else:
    result = doClean(root, opts)
  if not opts.quiet:
    emit(stdout, kInfo, "cache: " & root)
    if opts.dryRun:
      emit(stdout, kInfo, "dry-run: удалено бы " & $result & " байт")
    else:
      emit(stdout, kSuccess, "удалено: " & $result & " байт (" &
           fmtMb(result) & " MiB)")

proc doClean(root: string; opts: CleanOptions): int =
  var entries = collectEntries(root)
  let totalBefore = entries.foldl(a + b.size, 0'i64)
  var removed = 0'i64
  let all = opts.all or
            (opts.olderThanDays <= 0 and opts.maxSizeMb <= 0)
  if all:
    if opts.verbose and not opts.quiet:
      for e in entries:
        emit(stdout, kVerbose,
             (if opts.dryRun: "would remove " else: "remove ") & e.path)
    if not opts.dryRun:
      for e in entries:
        removeEntry(e)
      removed = totalBefore
    else:
      removed = totalBefore
    return removed

  if opts.olderThanDays > 0:
    let cutoff = getTime() - initDuration(days = opts.olderThanDays)
    for e in entries:
      if e.used < cutoff:
        if opts.verbose and not opts.quiet:
          emit(stdout, kVerbose,
               (if opts.dryRun: "would remove " else: "remove ") & e.path)
        removed += e.size
        if not opts.dryRun:
          removeEntry(e)
    entries = entries.filterIt(it.used >= cutoff)

  if opts.maxSizeMb > 0:
    let limit = int64(opts.maxSizeMb) * 1024 * 1024
    var total = entries.foldl(a + b.size, 0'i64)
    entries.sort(proc (a, b: CacheEntry): int =
      cmp(a.used, b.used))
    for e in entries:
      if total <= limit:
        break
      if opts.verbose and not opts.quiet:
        emit(stdout, kVerbose,
             (if opts.dryRun: "would remove " else: "remove ") & e.path)
      removed += e.size
      total -= e.size
      if not opts.dryRun:
        removeEntry(e)
  result = removed

proc pruneCache*(root: string; olderThanDays, maxSizeMb: int): int =
  if olderThanDays <= 0 and maxSizeMb <= 0:
    return 0
  let opts = CleanOptions(cacheDir: root, olderThanDays: olderThanDays,
                          maxSizeMb: maxSizeMb, quiet: true, force: true)
  result = cleanCache(opts)
