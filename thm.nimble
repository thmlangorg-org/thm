# Package

version       = "0.1.0"
author        = "sbk-developers"
description   = "Thm programming language interpreter and language server"
license       = "MIT"
srcDir        = "src"
installExt    = @["nim"]
bin           = @["thm", "thmlsp"]


task test, "Run all test suites":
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

task build, "Build the THM executable":
  exec "nim c -d:release src/thm.nim"
  exec "nim c -d:release src/thmlsp.nim"


# Dependencies

requires "nim >= 2.0.16"
