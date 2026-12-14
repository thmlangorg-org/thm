
import std/strutils

type
    StackBack* = object
        file*:string
        line*:int
        column*:int
        inBlock*:string
        source*:string
    ErrorType* = enum
        syntaxError = "SyntaxError"
        nameError = "NameError"
        typeError = "TypeError"
        valueError = "ValueError"
        indexError = "IndexError"
        keyError = "KeyError"
        runtimeError = "RuntimeError"
        zeroDivisionError = "ZeroDivisionError"
        importError = "ImportError"
        

type
    TraceBackError* = ref object of CatchableError
        traceback*:seq[StackBack]
        message*:string
        typeis*:ErrorType
    
    NoStackError* = ref object of CatchableError
        file*:string
        line*:int
        column*:int
        typeis*:ErrorType
        source*:string
        message*:string

    ThmRuntimeError* = ref object of CatchableError
        exceptionName*: string
        message*: string
        file*: string
        line*: int
        column*: int
        source*: string
        traceback*: seq[StackBack]


proc formatTraceBackError*(err:TraceBackError):string=
    result = "Traceback (most recent call last):\n"
    for e in err.traceback:
        result &= "File \"" & e.file & "\", line" & $e.line &
        ", in <" & e.inBlock & ">\n\t" & e.source & "\n" & " ".repeat(e.column) &
        "^\n" 

    result  &= $err.typeis & ": " & err.message
        

proc formatNoneStackError*(err:NoStackError):string=
    result = "File \"" & err.file & "\", line" & $err.line & ", in <module>\n\t" &
    err.source & "\n" & " ".repeat(err.column) & "^\n" &
    $err.typeis & ": " & err.message

proc formatRuntimeError*(err: ThmRuntimeError, sourceLines: openArray[string] = []): string =
    if err.traceback.len > 0:
        result = "Traceback (most recent call last):\n"
        for frame in err.traceback:
            result &= "  File \"" & frame.file & "\", line " & $frame.line &
                      ", in " & frame.inBlock & "\n"
            if frame.source.len > 0:
                result &= "    " & frame.source & "\n"
    elif err.file.len > 0:
        result = "Traceback (most recent call last):\n"
        result &= "  File \"" & err.file & "\", line " & $err.line & ", in <module>\n"
        if err.source.len > 0:
            result &= "    " & err.source & "\n"
    result &= err.exceptionName & ": " & err.message








