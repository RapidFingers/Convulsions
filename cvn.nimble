import std/os
import std/strutils

version       = "0.31.0"
author        = "Convulsions contributors"
description   = "Convulsions compiler (system profile, MVP: hello world via C11)"
license       = "MIT"
srcDir        = "src"
bin           = @["cvn"]
binDir        = "bin"

requires "nim >= 2.0.0"

task test, "build compiler and run unit + e2e tests":
  exec "nim c -d:release --path:src -o:bin/cvn src/cvn.nim"
  exec "nim c -r --path:src tests/tester.nim"

task testClean, "remove test caches (tests/tmp) and rebuild from cold":
  echo "removing tests/tmp (compiler cache, runtime objects, build cache)"
  when defined(windows):
    exec "cmd /c if exist tests\\tmp rmdir /s /q tests\\tmp"
  else:
    exec "rm -rf tests/tmp"

task smoke, "compile and run examples/hello.conv":
  exec "bin/cvn build examples/hello.conv -o build/hello"
  exec "build/hello"

task examples, "build every top-level example into build/":
  ## Ручной прогон примеров: `nimble examples`. Все бинарники — в build/,
  ## корень дерева исходников не трогаем. threads_dll собирается отдельно
  ## (у него свой build.ps1/build.sh и режим --lib).
  let exe = when defined(windows): ".exe" else: ""
  let cvn = "bin/cvn" & exe
  mkDir("build")
  for path in listFiles("examples"):
    if not path.endsWith(".conv"):
      continue
    let name = path.splitFile.name
    exec cvn & " build " & quoteShell(path) &
         " -o " & quoteShell("build/" & name & exe) & " --quiet"
  echo "готово: ", "build/"

task testPosix, "build C runtime units on POSIX and run them (needs gcc/cc)":
  exec "sh tests/rt/run_posix.sh"
