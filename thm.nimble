# Package

import std/os

version       = "0.1.0"
author        = "sbk-developers"
description   = "Thm programming language interpreter and language server"
license       = "MIT"
srcDir        = "src"
installExt    = @["nim"]
bin           = @["thm", "thmlsp"]


task test, "Run all test suites":
  exec "nim c -r --nimcache:nimcache/test_analyzer --out:tests/test_analyzer tests/test_analyzer.nim"
  exec "nim c -r --nimcache:nimcache/test_ast --out:tests/test_ast tests/test_ast.nim"
  exec "nim c -r --nimcache:nimcache/test_lexer --out:tests/test_lexer tests/test_lexer.nim"
  exec "nim c -r --nimcache:nimcache/test_parser --out:tests/test_parser tests/test_parser.nim"
  exec "nim c -r --nimcache:nimcache/test_switch --out:tests/test_switch tests/test_switch.nim"
  exec "nim c -r --nimcache:nimcache/test_environment --out:tests/test_environment tests/test_environment.nim"
  exec "nim c -r --nimcache:nimcache/test_functions --out:tests/test_functions tests/test_functions.nim"
  exec "nim c -r --nimcache:nimcache/test_interpreter --out:tests/test_interpreter tests/test_interpreter.nim"
  exec "nim c -r --nimcache:nimcache/test_semantic --out:tests/test_semantic tests/test_semantic.nim"
  exec "nim c -r --nimcache:nimcache/test_classes --out:tests/test_classes tests/test_classes.nim"
  exec "nim c -r --nimcache:nimcache/test_imports --out:tests/test_imports tests/test_imports.nim"
  exec "nim c -r -d:nimCallDepthLimit=10000 --nimcache:nimcache/test_fixes --out:tests/test_fixes tests/test_fixes.nim"
  exec "nim c -r --nimcache:nimcache/test_native_abi --out:tests/test_native_abi tests/test_native_abi.nim"
  exec "nim c -r --nimcache:nimcache/test_native_fs --out:tests/test_native_fs tests/test_native_fs.nim"
  exec "nim c --nimcache:nimcache/thm_cli --out:src/thm src/thm.nim"
  exec "nim c --nimcache:nimcache/thm_lsp --out:src/thmlsp src/thmlsp.nim"
  when defined(windows):
    let thmExecutable = "./src/thm.exe"
    let lspExecutable = "./src/thmlsp.exe"
    let pythonCommand = "python"
  else:
    let thmExecutable = "./src/thm"
    let lspExecutable = "./src/thmlsp"
    let pythonCommand = "python3"
  let bashCommand =
    when defined(windows):
      let gitExecutable = findExe("git")
      if gitExecutable.len == 0:
        raise newException(OSError, "Git for Windows is required to run CLI smoke tests")
      let gitBash = parentDir(parentDir(gitExecutable)) / "bin" / "bash.exe"
      if not fileExists(gitBash):
        raise newException(OSError, "Git Bash was not found at " & gitBash)
      quoteShell(gitBash)
    else:
      "bash"
  exec bashCommand & " tests/cli_smoke.sh " & thmExecutable
  exec pythonCommand & " tests/lsp_protocol.py " & lspExecutable
  exec pythonCommand & " tests/lsp_features.py " & lspExecutable
  exec "node tests/extension_lifecycle.test.js"
  exec "node scripts/check-version.js"

task release, "Build release THM executables":
  if not dirExists("build"):
    exec "mkdir build"
  exec "nim c -d:release --nimcache:nimcache/release_thm --out:build/thm src/thm.nim"
  exec "nim c -d:release --nimcache:nimcache/release_thmlsp --out:build/thmlsp src/thmlsp.nim"

task native, "Build bundled native modules into nout":
  if not dirExists("nout"):
    exec "mkdir nout"
  let suffix =
    when defined(windows): ".dll"
    elif defined(macosx): ".dylib"
    else: ".so"
  for staleSuffix in [".so", ".dll", ".dylib"]:
    if staleSuffix != suffix:
      for stale in ["_fs", "_os", "_socket", "_tls"]:
        let stalePath = "nout" / stale & staleSuffix
        if fileExists(stalePath):
          when defined(windows):
            exec "del /q \"" & stalePath & "\""
          else:
            exec "rm -f " & stalePath
  exec "nim c --app:lib --noMain:on --nimMainPrefix:thmFs --passC:-Isrc/ABI --nimcache:nimcache/native_fs --out:nout/_fs" & suffix & " src/native/fs.nim"
  exec "nim c --app:lib --noMain:on --nimMainPrefix:thmOs --passC:-Isrc/ABI --nimcache:nimcache/native_os --out:nout/_os" & suffix & " src/native/os_api.nim"
  exec "nim c --app:lib --noMain:on --nimMainPrefix:thmSocket --passC:-Isrc/ABI --nimcache:nimcache/native_socket --out:nout/_socket" & suffix & " src/native/socket.nim"
  exec "nim c --app:lib --noMain:on --nimMainPrefix:thmTls --passC:-Isrc/ABI --nimcache:nimcache/native_tls --out:nout/_tls" & suffix & " src/native/tls.nim"


# Dependencies

requires "nim >= 2.0.16"
