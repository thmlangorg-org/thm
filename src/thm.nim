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

import interpreter/interp
import errors/error as errorModule
import loader/loader


const VERSION = "0.1.0"

proc usage() =
    echo "Usage: thm [options] <file> [script-args...]"
    echo "Options:"
    echo "  -h, --help       Show this help"
    echo "  -I <path>        Add a module search path (repeatable)"
    echo "  --allow-native   Allow native code execution from imported modules"
    echo "  --allow-legacy-abi  Allow explicitly opted-in legacy ABI 1 modules"
    echo "  --version        Show version"

when isMainModule:
    var path = ""
    var modulePaths: seq[string] = @[]
    var scriptArgs: seq[string] = @[]

    var allowNative = false

    var index = 1
    var optionsDone = false
    while index <= paramCount():
        let argument = paramStr(index)
        if not optionsDone and path.len == 0 and (argument == "-h" or argument == "--help"):
            usage()
            quit(0)
        elif not optionsDone and path.len == 0 and argument == "-I":
            if index >= paramCount():
                stderr.writeLine("thm: -I requires a path")
                quit(2)
            inc index
            modulePaths.add(paramStr(index))
        elif not optionsDone and path.len == 0 and argument == "--allow-native":
            allowNative = true
        elif not optionsDone and path.len == 0 and argument == "--allow-legacy-abi":
            setLegacyAbiEnabled(true)
        elif not optionsDone and path.len == 0 and argument == "--version":
            echo "Thm version " & VERSION
            quit(0)
        elif not optionsDone and argument == "--":
            optionsDone = true
        elif not optionsDone and path.len == 0 and argument.startsWith("-") and argument.len > 1:
            stderr.writeLine("thm: unknown option '" & argument & "'")
            usage()
            quit(2)
        elif path.len == 0:
            path = argument
        else:
            scriptArgs.add(argument)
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
        var interpreter = newInterpreter(path, modulePaths, scriptArgs,
                                         allowNative = allowNative)
        discard interpreter.interpretSource(source, path)
        shutdownRuntime()
    except NoStackError as error:
        shutdownRuntime()
        stderr.write(errorModule.formatNoneStackError(error))
        quit(1)
    except ThmError as error:
        shutdownRuntime()
        stderr.write(formatError(error))
        quit(1)
    except Defect as defect:
        # never leak a Nim implementation traceback to Thm users
        shutdownRuntime()
        stderr.writeLine("internal error: " & defect.msg)
        quit(70)
    except CatchableError as error :
        shutdownRuntime()
        stderr.writeLine("internal error: " & error.msg)
        quit(70)
