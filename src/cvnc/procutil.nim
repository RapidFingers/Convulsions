## Ожидание чужого процесса по PID (для cvn run --json и _wait-run).
## Кроссплатформенно: Windows — OpenProcess/WaitForSingleObject/GetExitCodeProcess,
## POSIX — kill(pid, 0) с проверкой зомби по /proc на Linux.
import std/[os, strutils]

when defined(windows):
  import std/winlean

  proc openQuery(pid: int): Handle =
    openProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION or SYNCHRONIZE),
                WINBOOL(0), DWORD(pid))

  proc pidAlive*(pid: int): bool =
    if pid <= 0: return false
    let h = openQuery(pid)
    if h == 0: return false
    var code: int32 = 0
    let ok = getExitCodeProcess(h, code)
    discard closeHandle(h)
    result = ok != 0 and code == STILL_ACTIVE

  proc waitPidExit*(pid: int): int =
    ## Ждёт завершения процесса и возвращает его код выхода (-1, если процесс
    ## недоступен или не запускался).
    if pid <= 0: return -1
    let h = openQuery(pid)
    if h == 0: return -1
    discard waitForSingleObject(h, INFINITE)
    var code: int32 = -1
    let ok = getExitCodeProcess(h, code)
    discard closeHandle(h)
    if ok == 0: return -1
    result = int(code)
else:
  import std/posix

  proc pidAlive*(pid: int): bool =
    if pid <= 0: return false
    if kill(Pid(pid), 0) != 0: return false
    when defined(linux):
      # Зомби уже завершён, хотя kill(pid, 0) ещё успешен.
      let p = "/proc/" & $pid & "/stat"
      if fileExists(p):
        try:
          let s = readFile(p)
          let rp = s.rfind(')')
          if rp >= 0 and rp + 2 < s.len and s[rp + 2] == 'Z':
            return false
        except CatchableError:
          discard
    result = true

  proc waitPidExit*(pid: int): int =
    ## На POSIX код выхода чужого (не дочернего) процесса недоступен.
    while pidAlive(pid):
      sleep(100)
    result = -1
