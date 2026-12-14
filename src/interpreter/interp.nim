#
# Public interface of the Thm interpreter.
#
# The implementation lives in `core.nim`; this module is the stable entry
# point used by the CLI and the tests, and it re-exports the runtime types so
# callers only need a single import.
#

import std/os
import std/tables

import ./core
import ../parser/lexer
import ../parser/parser
import ../parser/ast
import ../runtime/values
import ../runtime/errors
import ../errors/error as errorModule

export core
export ast
export values
export errors

proc runFile*(path: string, modulePaths: openArray[string] = []): seq[Value] =
    ## Runs a `.thm` file and returns the value of each top-level statement.
    let source = readFile(path)
    var interpreter = newInterpreter(path, modulePaths)
    var lexer = newLexer(source, path)
    var parser = newParser(lexer.tokenize(), path)
    let programs = parser.parse()
    semantic.validate(programs, path)
    interpreter.interpretSource(source, path)

proc runSource*(source: string, filePath = "<string>"): seq[Value] =
    ## Runs source text with a fresh interpreter (used by tests/examples).
    var interpreter = newInterpreter(filePath)
    interpreter.interpretSource(source, filePath)

proc formatThmError*(error: ThmError): string =
    formatError(error)

proc formatSyntaxError*(error: errorModule.NoStackError): string =
    errorModule.formatNoneStackError(error)
