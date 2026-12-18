
import std/strutils
import ../parser/token

type
    ## A single frame of a Thm traceback.
    StackFrame* = object
        file*: string
        line*: int
        column*: int
        ## function / class / module name shown as "in <name>"
        inBlock*: string
        ## text of the source line, used as the caret context
        source*: string

    Location* = object
        file*: string
        line*: int
        column*: int
        source*: string

    ## Raised by the lexer, parser and semantic validator. These errors carry
    ## a precise location and a short source context. The caret is placed under
    ## `column` when `source` is the raw source line, or under the offending
    ## token `value` when `source` holds the token text.
    NoStackError* = ref object of CatchableError
        file*: string
        line*: int
        column*: int
        ## one of "SyntaxError", "IndentationError", ...
        typeis*: string
        source*: string
        message*: string

const maxContextWidth* = 100

proc excerpt*(lineText: string, column: int): string =
    ## Trims a long source line around `column` so the caret stays close to
    ## the beginning of the printed line.
    var text = lineText
    if text.len <= maxContextWidth:
        return text
    let focusStart = max(0, column - 1)
    let windowStart = max(0, focusStart - maxContextWidth div 3)
    let windowEnd = min(text.len, windowStart + maxContextWidth)
    text = text[windowStart ..< windowEnd]
    if windowStart > 0: text = "..." & text
    if windowEnd < lineText.len: text &= "..."

proc sourceLineAt*(source: string, line: int): string =
    ## Returns line `line` (1-based) of `source` without its terminator.
    if line <= 0: return ""
    var current = 1
    var start = 0
    var index = 0
    while index < source.len:
        if source[index] == '\n':
            if current == line:
                return source[start ..< index]
            inc current
            start = index + 1
        inc index
    if current == line and start <= source.len:
        return source[start ..< source.len]
    ""

proc newSyntaxError*(file, message: string, line, column: int,
                     source = ""): NoStackError =
    NoStackError(file: file, message: message, line: line, column: column,
                 source: source, typeis: "SyntaxError")

proc formatNoneStackError*(err: NoStackError): string =
    let sourceText = excerpt(err.source, err.column)
    let caretColumn = max(0, min(err.column - 1, sourceText.len))
    result = "  File \"" & err.file & "\", line " & $err.line &
             ", column " & $err.column & ", in <module>\n"
    if sourceText.len > 0:
        result &= "    " & sourceText & "\n"
        result &= "    " & repeat(' ', caretColumn) & "^\n"
    result &= err.typeis & ": " & err.message & "\n"

proc formatStackFrame*(frame: StackFrame): string =
    result = "  File \"" & frame.file & "\", line " & $frame.line
    if frame.column > 0:
        result &= ", column " & $frame.column
    if frame.inBlock.len > 0:
        if frame.inBlock.startsWith("<") and frame.inBlock.endsWith(">"):
            result &= ", in " & frame.inBlock
        else:
            result &= ", in <" & frame.inBlock & ">"
    result &= "\n"
    if frame.source.len > 0:
        result &= "    " & frame.source & "\n    " & " ".repeat(frame.column - 1) & "^\n"

proc formatTraceback*(frames: openArray[StackFrame], exceptionName,
                      message: string): string =
    result = "Traceback (most recent call last):\n"
    for frame in frames:
        result &= formatStackFrame(frame)
    result &= exceptionName
    if message.len > 0 and message != exceptionName:
        result &= ": " & message
    result &= "\n"

proc tokenLocationError*(file, message: string, token: Token,
                         sourceLine = ""): NoStackError =
    ## Builds a syntax error pointing at `token`.
    let context =
        if sourceLine.len > 0: sourceLine
        else: token.value
    newSyntaxError(file, message, token.line, token.column, context)



