#
# Public interface of the Thm interpreter.
#
# The implementation lives in `core.nim`; this module is the stable entry
# point used by the CLI and the tests, and it re-exports the runtime types so
# callers only need a single import.
#


import ./core
import ../parser/lexer
import ../parser/parser
import ../parser/ast
import ../semantic/validate as semantic
import ../runtime/values
import ../runtime/errors
import ../errors/error as errorModule
import ../loader/loader as moduleLoader

export core
export ast
export values
export errors

proc shutdownRuntime*() =
    ## Process-level shutdown: runs native module finalizers, releases
    ## module-owned value handles and closes native libraries. Safe to call
    ## more than once. runFile/runSource leave this to their process owner.
    moduleLoader.unloadAllNativeModules()

proc runFile*(path: string, modulePaths: openArray[string] = [],
              scriptArgs: openArray[string] = [],
              allowNative = false): seq[Value] =
    ## Runs a `.thm` file and returns the value of each top-level statement.
    ## Parse -> semantic validation (with source text) -> execute.
    let source = readFile(path)
    var interpreter = newInterpreter(path, modulePaths, scriptArgs,
                                     allowNative = allowNative)
    var lexer = newLexer(source, path)
    var parser = newParser(lexer.tokenize(), path)
    let programs = parser.parse()
    semantic.validate(programs, path, source)
    result = interpreter.interpret(programs)

proc runSource*(source: string, filePath = "<string>",
               modulePaths: openArray[string] = [],
               scriptArgs: openArray[string] = [],
               allowNative = false): seq[Value] =
    ## Runs source text with a fresh interpreter (used by tests/examples).
    ## Uses the same parse -> semantic validation -> execute pipeline as
    ## `runFile` so both public entry points reject the same invalid programs.
    var interpreter = newInterpreter(filePath, modulePaths, scriptArgs,
                                     allowNative = allowNative)
    var lexer = newLexer(source, filePath)
    var parser = newParser(lexer.tokenize(), filePath)
    let programs = parser.parse()
    semantic.validate(programs, filePath, source)
    result = interpreter.interpret(programs)

proc formatThmError*(error: ThmError): string =
    formatError(error)

proc formatSyntaxError*(error: errorModule.NoStackError): string =
    errorModule.formatNoneStackError(error)
