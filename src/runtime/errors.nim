#
# Runtime support for the interpreter.
#
# `ThmError` is the user-visible exception type. It carries the exception
# class name, the message, the location where it was raised and a formatted
# Thm traceback. Control-flow is modelled with the other signals below so that
# `finally` can observe every way of leaving a `try` block (including `return`,
# `break`, `continue` and re-raised exceptions).
#

import ../parser/ast
import ../parser/token
import ../errors/error

type
    ThmError* = ref object of CatchableError
        exceptionName*: string
        detail*: string
        location*: SourceLocation
        traceback*: seq[StackFrame]
        ## exception raised while handling this one (`raise ... from`)
        cause*: ThmError

    ReturnSignal* = ref object of CatchableError
        value*: Value

    BreakSignal* = ref object of CatchableError

    ContinueSignal* = ref object of CatchableError

    ThrowSignal* = ref object of CatchableError
        ## A raised value that is not (yet) matched to an except clause.
        value*: Value
        location*: SourceLocation
        traceback*: seq[StackFrame]

proc newThmError*(exceptionName, message: string,
                  location: SourceLocation = SourceLocation()): ThmError =
    ThmError(exceptionName: exceptionName, detail: message, location: location)

proc raiseThm*(exceptionName, message: string,
               location: SourceLocation = SourceLocation()) {.noreturn.} =
    raise newThmError(exceptionName, message, location)

proc formatError*(error: ThmError): string =
    if error.traceback.len > 0:
        result = formatTraceback(error.traceback, error.exceptionName, error.detail)
    else:
        result = formatTraceback([StackFrame(file: error.location.file,
                                             line: error.location.line,
                                             column: error.location.column,
                                             inBlock: "<module>")],
                                 error.exceptionName, error.detail)
    if error.cause != nil:
        result &= "\nThe above exception was the direct cause of the following exception:\n\n"
        result &= formatError(error.cause)
