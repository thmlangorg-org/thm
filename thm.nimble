# Package

version       = "0.1.0"
author        = "sbk-developers"
description   = "A new awesome nimble package"
license       = "MIT"
srcDir        = "src"
installExt    = @["nim"]
bin           = @["thm"]


task test, "Run all test suites":
  exec "nim c -r tests/test_ast.nim"
  exec "nim c -r tests/test_lexer.nim"
  exec "nim c -r tests/test_parser.nim"

task build, "Build the THM executable":
  exec "nim c -d:release src/thm.nim"


# Dependencies

requires "nim >= 2.0.16"
