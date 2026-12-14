#
# Command line entry point.
#
#   thm [options] <file>
#     -h, --help      show usage
#     -I <path>       add a module search path (repeatable)
#     --             stop option parsing
#
# Parse/semantic errors and runtime exceptions are printed as Thm tracebacks
# with the real file, line and column. No Nim implementation frames leak.
#

import std/os
import std/strutils

import parser/lexer
import parser/parser
import parser/ast
import interpreter/interp
import errors/error as errorModule
import semantic/validate


const VERSION = "0.1.0"

proc usage() =
    echo "Usage: thm [options] <file>"
    echo "Options:"
    echo "  -h, --help       Show this help"
    echo "  -I <path>        Add a module search path (repeatable)"
    echo "  --version        Show version"

when isMainModule:
    var path = ""
    var modulePaths: seq[string] = @[]
    var index = 1
    var optionsDone = false
    while index <= paramCount():
        let argument = paramStr(index)
        if not optionsDone and (argument == "-h" or argument == "--help"):
            usage()
            quit(0)
        elif not optionsDone and argument == "-I":
            if index >= paramCount():
                stderr.writeLine("thm: -I requires a path")
                quit(2)
            inc index
            modulePaths.add(paramStr(index))
        elif not optionsDone and argument == "--version":
            echo "Thm version " & VERSION
            quit(0)
        elif not optionsDone and argument == "--":
            optionsDone = true
        elif not optionsDone and argument.startsWith("-") and argument.len > 1:
            stderr.writeLine("thm: unknown option '" & argument & "'")
            usage()
            quit(2)
        elif path.len == 0:
            path = argument
        else:
            stderr.writeLine("thm: unexpected argument '" & argument & "'")
            usage()
            quit(2)
        inc index
    if path.len == 0:
        usage()
        quit(1)

    installInterruptHandler()

    var source: string
    try:
        source = readFile(path)
    except IOError as error:
        stderr.writeLine("thm: cannot read \"" & path & "\": " & error.msg)
        quit(1)

    try:
        var lexer = newLexer(source, path)
        var parser = newParser(lexer.tokenize(), path)
        let programs = parser.parse()
        validate(programs, path, source)
        var interpreter = newInterpreter(path, modulePaths)
        discard interpreter.interpretSource(source, path)
    except NoStackError as error:
        stderr.write(errorModule.formatNoneStackError(error))
        quit(1)
    except ThmError as error:
        stderr.write(formatError(error))
        quit(1)
    except Defect as defect:
        # never leak a Nim implementation traceback to Thm users
        stderr.writeLine("internal error: " & defect.msg)
        quit(70)
    except CatchableError as error :
        stderr.writeLine("internal error: " & error.msg)
        quit(70)
