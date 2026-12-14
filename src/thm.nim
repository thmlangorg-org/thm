import os
import std/strutils
import parser/lexer
import parser/parser
import interpreter/interp
import errors/error
import loader/loader
import parser/ast

when isMainModule:
    if paramCount() == 0 or paramStr(1) in ["-h", "--help"]:
        echo "Usage: thm [options] <file>"
        echo "Options:"
        echo "  -h, --help  Show this help"
        echo "  -I <path>   Add a module search path"
    elif paramCount() > 0:
        var path = ""
        var modulePaths: seq[string] = @[]
        var argumentIndex = 1
        while argumentIndex <= paramCount():
            let argument = paramStr(argumentIndex)
            if argument == "-I" and argumentIndex < paramCount():
                inc argumentIndex
                modulePaths.add(paramStr(argumentIndex))
            elif path.len == 0 and not argument.startsWith("-"):
                path = argument
            inc argumentIndex
        if path.len == 0:
            echo "Usage: thm [options] <file>"
            quit(1)
        var loader = newModuleLoader(modulePaths)
        loader.addSearchPath(getCurrentDir())
        try:
            let source = readFile(path)
            var lexer = newLexer(source, path)
            var parser = newParser(lexer.tokenize(), path)
            let programs = parser.parse()
            let interpreter = newInterpreter(path, modulePaths)
            discard interpreter.interpret(programs)
        except IOError as error:
            stderr.writeLine("Unable to read \"" & path & "\": " & error.msg)
            quit(1)
        except NoStackError as error:
            stderr.write(formatNoneStackError(error))
            quit(1)
        except ThmRaise as error:
            var detail = ""
            if error.argument.kind != vkNone:
                detail = ": " & valueToString(error.argument)
            stderr.writeLine("Traceback (most recent call last):")
            let lineNumber =
                if error.line > 0: error.line
                else: 1
            stderr.writeLine("  File \"" & path & "\", line " & $lineNumber & ", in <module>")
            stderr.writeLine(error.exceptionName & detail)
            quit(1)
        except ThmRuntimeError as error:
            stderr.write(formatRuntimeError(error))
            stderr.writeLine("")
            quit(1)
        except ValueError as error:
            stderr.writeLine("Traceback (most recent call last):")
            stderr.writeLine("  File \"" & path & "\", line 1, in <module>")
            stderr.writeLine("ValueError: " & error.msg)
            quit(1)
        except IndexDefect as error:
            stderr.writeLine("Traceback (most recent call last):")
            stderr.writeLine("  File \"" & path & "\", line 1, in <module>")
            stderr.writeLine("IndexError: " & error.msg)
            quit(1)
        except KeyError as error:
            stderr.writeLine("Traceback (most recent call last):")
            stderr.writeLine("  File \"" & path & "\", line 1, in <module>")
            stderr.writeLine("KeyError: " & error.msg)
            quit(1)
        except CatchableError as error:
            stderr.writeLine("Traceback (most recent call last):")
            stderr.writeLine("  File \"" & path & "\", line 1, in <module>")
            stderr.writeLine("RuntimeError: " & error.msg)
            quit(1)
