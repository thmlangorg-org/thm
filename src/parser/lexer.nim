#
# Lexer for the Thm language.
#
# Design notes (see docs/syntax.md):
#   * Whitespace is spaces and tabs; '\r' is ignored so CRLF and LF behave
#     identically. A newline token is emitted for every '\n'.
#   * Lines and columns are 1-based. Columns count UTF-8 bytes after '\r' is
#     removed; each byte of a multi-byte identifier advances the column.
#   * Identifiers are ASCII letters/digits/underscore, or Bengali letters,
#     Bengali combining marks, Bengali/ASCII digits, and underscore. A single
#     identifier may not mix ASCII letters and Bengali characters.
#   * Strings with single or double quotes, and triple-quoted multiline
#     strings, support ${expression} interpolation. A backtick string is raw:
#     no escapes and no interpolation.
#   * Operators use longest-match.
#

import std/strutils
import std/tables
import std/unicode

from ../errors/error import NoStackError, newSyntaxError, sourceLineAt
from token import Token, TokenKind

const operatorNames = [
    # longest first: augmented assignment, then compound, then single
    "**=", "//=", "<<=", ">>=",
    "->", "**", "//", "<<", ">>", ">=", "<=", "==", "!=",
    "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=",
    "=", "+", "-", "*", "/", "%", "<", ">", "&", "|", "^", "~", "!"
]

proc operatorKind(op: string): TokenKind =
    case op
    of "!": Not
    of "+": Add
    of "-": Sub
    of "*": Mul
    of "/": Div
    of "%": Mod
    of "**": Power
    of "//": FloorDiv
    of "==": EqEq
    of "!=": Neq
    of "<": Lt
    of "<=": LtEq
    of ">": Gt
    of ">=": GtEq
    of "=": Assign
    of "+=": AddAssign
    of "-=": SubAssign
    of "*=": MulAssign
    of "/=": DivAssign
    of "%=": ModAssign
    of "**=": PowerAssign
    of "//=": FloorDivAssign
    of "<<=": ShiftLeftAssign
    of ">>=": ShiftRightAssign
    of "&=": AndAssign
    of "|=": OrAssign
    of "^=": XorAssign
    of "<<": ShiftLeft
    of ">>": ShiftRight
    of "&": BitwiseAnd
    of "|": BitwiseOr
    of "^": BitwiseXor
    of "~": BitwiseNot
    of "->": Arrow
    else: Identifier

let escapeChars = {'n': '\n', 't': '\t', 'r': '\r', '0': '\0', '\\': '\\',
                   '\'': '\'', '"': '"', '$': '$', '`': '`'}.toTable

let banglaKeywords = {
    "যদি": TokenKind.If,
    "নহলে": TokenKind.ElIf,
    "অন্যথায়": TokenKind.Else,
    "যখন": TokenKind.While,
    "যতক্ষণ": TokenKind.While,
    "জন্য": TokenKind.For,
    "ভাঙ": TokenKind.Break,
    "ভাঙা": TokenKind.Break,
    "চালিয়ে_যাও": TokenKind.Continue,
    "চালিয়ে": TokenKind.Continue,
    "চল": TokenKind.Continue,
    "ফাংশন": TokenKind.Function,
    "ফেরত": TokenKind.Return,
    "ফিরত": TokenKind.Return,
    "সত্য": TokenKind.True,
    "মিথ্যা": TokenKind.False,
    "শূন্য": TokenKind.None,
    "শুন্য": TokenKind.None,
    "সুপার": TokenKind.Super,
    "শ্রেণি": TokenKind.Class,
    "শ্রেনি": TokenKind.Class,
    "ক্লাস": TokenKind.Class,
    "প্রয়োগ": TokenKind.Import,
    "আনয়ন": TokenKind.Import,
    "থেকে": TokenKind.From,
    "যেমন": TokenKind.As,
    "প্রচলিত": TokenKind.Pass,
    "চলো": TokenKind.Pass,
    "চেষ্টা": TokenKind.Try,
    "ধরা": TokenKind.Except,
    "অবশেষ": TokenKind.Finally,
    "উত্থাপন": TokenKind.Raise,
    "করো": TokenKind.Do,
    "কর": TokenKind.Do,
    "এবং": TokenKind.And,
    "অথবা": TokenKind.Or,
    "না": TokenKind.Not,
    "মধ্যে": TokenKind.In,
    "মধ্যেনয়": TokenKind.NotIn,
    "হয়": TokenKind.Is,
    "হয়না": TokenKind.IsNot,
    "অপেক্ষা": TokenKind.Await,
    "অপেক্ষিত": TokenKind.Async,
    "সমকালীন": TokenKind.Async,
    "ধরন": TokenKind.Typedef,
    "টাইপ": TokenKind.Typedef,
    "স্থির": TokenKind.Static,
    "বৈশ্বিক": TokenKind.Global,
    "সুইচ": TokenKind.Switch,
    "নির্বাচন": TokenKind.Switch,
    "কেস": TokenKind.Case,
    "ক্ষেত্র": TokenKind.Case,
    "ডিফল্ট": TokenKind.Default,
    "পূর্বনির্ধারিত": TokenKind.Default
}.toTable

let englishKeywords = {
    "if": TokenKind.If,
    "elif": TokenKind.ElIf,
    "else": TokenKind.Else,
    "while": TokenKind.While,
    "for": TokenKind.For,
    "break": TokenKind.Break,
    "continue": TokenKind.Continue,
    "func": TokenKind.Function,
    "fn": TokenKind.Function,
    "async": TokenKind.Async,
    "await": TokenKind.Await,
    "super": TokenKind.Super,
    "typedef": TokenKind.Typedef,
    "static": TokenKind.Static,
    "staticfunc": TokenKind.Static,
    "return": TokenKind.Return,
    "true": TokenKind.True,
    "false": TokenKind.False,
    "none": TokenKind.None,
    "class": TokenKind.Class,
    "import": TokenKind.Import,
    "from": TokenKind.From,
    "as": TokenKind.As,
    "pass": TokenKind.Pass,
    "try": TokenKind.Try,
    "except": TokenKind.Except,
    "finally": TokenKind.Finally,
    "raise": TokenKind.Raise,
    "do": TokenKind.Do,
    "and": TokenKind.And,
    "or": TokenKind.Or,
    "not": TokenKind.Not,
    "in": TokenKind.In,
    "is": TokenKind.Is,
    "global": TokenKind.Global,
    "switch": TokenKind.Switch,
    "case": TokenKind.Case,
    "default": TokenKind.Default,
    "nonlocal": TokenKind.Nonlocal,
    "yield": TokenKind.Yield
}.toTable

type
    DigitScript = enum
        dsNone, dsEnglish, dsBangla

    Lexer* = object
        source*: string
        file*: string
        line: int
        column: int
        pos: int
        tokens: seq[Token]
        sourceLines: seq[string]
        digitScript: DigitScript
        groupingDepth: int

proc stripBom(text: string): string =
    ## Editors on Windows commonly save UTF-8 files with a leading BOM
    ## (EF BB BF); it is not part of the program text.
    if text.len >= 3 and ord(text[0]) == 0xEF and ord(text[1]) == 0xBB and
            ord(text[2]) == 0xBF:
        return text[3 .. ^1]
    text

proc newLexer*(source, file: string): Lexer =
    let text = stripBom(source.replace("\r", ""))
    var lines: seq[string] = @[]
    var current = ""
    for c in text:
        if c == '\n':
            lines.add(current)
            current = ""
        else:
            current.add(c)
    lines.add(current)
    Lexer(source: text, file: file, line: 1, column: 1,
          pos: 0, tokens: @[], sourceLines: lines)

proc sourceLine(self: Lexer, line: int): string =
    if line - 1 >= 0 and line - 1 < self.sourceLines.len:
        self.sourceLines[line - 1]
    else:
        ""

proc isNotEnd(self: Lexer): bool =
    self.pos < self.source.len

proc peek(self: Lexer, offset = 0): char =
    let index = self.pos + offset
    if index >= 0 and index < self.source.len:
        self.source[index]
    else:
        '\0'

proc advance(self: var Lexer) =
    ## Moves one character forward. A newline advances the line counter and
    ## resets the column (callers that consume '\n' rely on this).
    if self.isNotEnd:
        if self.source[self.pos] == '\n':
            inc self.line
            self.column = 1
        else:
            inc self.column
        inc self.pos

proc getByIndex(self: Lexer, start: int): string =
    if start < self.source.len:
        self.source[start ..< self.pos]
    elif start <= self.source.len:
        ""
    else:
        ""

proc raiseError(self: var Lexer, msg: string, startLine, startCol: int) =
    raise newSyntaxError(self.file, msg, startLine, startCol,
                         self.sourceLine(startLine))

proc push(self: var Lexer, kind: TokenKind, value: string,
          startLine, startCol: int) =
    self.tokens.add(Token(kind: kind, value: value, line: startLine,
                          column: startCol, endLine: self.line,
                          endCol: self.column))

proc skipSpace(self: var Lexer) =
    while self.isNotEnd and self.peek() in {' ', '\t'}:
        self.advance()

proc skipComment(self: var Lexer) =
    while self.isNotEnd and self.peek() != '\n':
        self.advance()

proc isIdentChar(c: char): bool =
    c.isAlphaAscii or c.isDigit or c == '_'

proc isBanglaLetter(codePoint: int): bool =
    codePoint in 0x0985 .. 0x098C or
    codePoint in 0x098F .. 0x0990 or
    codePoint in 0x0993 .. 0x09A8 or
    codePoint in 0x09AA .. 0x09B0 or
    codePoint == 0x09B2 or
    codePoint in 0x09B6 .. 0x09B9 or
    codePoint == 0x09CE or
    codePoint in 0x09DC .. 0x09DF

proc isBanglaDigitCodePoint(codePoint: int): bool =
    codePoint in 0x09E6 .. 0x09EF

proc isBanglaCombiningMark(codePoint: int): bool =
    codePoint in 0x0981 .. 0x0983 or
    codePoint == 0x09BC or
    codePoint in 0x09BE .. 0x09C4 or
    codePoint in 0x09C7 .. 0x09C8 or
    codePoint in 0x09CB .. 0x09CD or
    codePoint == 0x09D7 or
    codePoint in 0x09E2 .. 0x09E3

proc isBanglaDigitAt(self: Lexer, index: int): bool =
    index >= 0 and index + 2 < self.source.len and
        ord(self.source[index]) == 0xe0 and
        ord(self.source[index + 1]) == 0xa7 and
        ord(self.source[index + 2]) in 0xa6 .. 0xaf

proc banglaDigitValue(self: Lexer, index: int): int =
    ord(self.source[index + 2]) - 0xa6

proc consumeBanglaDigit(self: var Lexer): int =
    result = self.banglaDigitValue(self.pos)
    self.advance()
    self.advance()
    self.advance()

proc useDigitScript(self: var Lexer, script: DigitScript,
                    startLine, startCol: int) =
    if self.digitScript != dsNone and self.digitScript != script:
        self.raiseError("Cannot mix Bangla and English digits in one expression",
                        startLine, startCol)
    self.digitScript = script

proc readBanglaNumberToken(self: var Lexer) =
    let startLine = self.line
    let startCol = self.column
    self.useDigitScript(dsBangla, startLine, startCol)
    var value = ""
    var isFloat = false
    var previousUnderscore = false
    while self.isBanglaDigitAt(self.pos) or self.peek() == '_':
        if self.peek() == '_':
            if value.len == 0 or previousUnderscore:
                self.raiseError("Invalid underscore in numeric literal",
                                startLine, startCol)
            previousUnderscore = true
            self.advance()
        else:
            value.add(char(ord('0') + self.consumeBanglaDigit()))
            previousUnderscore = false
    if previousUnderscore:
        self.raiseError("Numeric literal cannot end with an underscore",
                        startLine, startCol)

    if self.peek() == '.' and self.isBanglaDigitAt(self.pos + 1):
        isFloat = true
        value.add('.')
        self.advance()
        while self.isBanglaDigitAt(self.pos):
            value.add(char(ord('0') + self.consumeBanglaDigit()))

    if self.peek() in {'e', 'E'}:
        isFloat = true
        value.add('e')
        self.advance()
        if self.peek() in {'+', '-'}:
            value.add(self.peek())
            self.advance()
        if not self.isBanglaDigitAt(self.pos):
            self.raiseError("Malformed exponent in Bangla numeric literal",
                            startLine, startCol)
        while self.isBanglaDigitAt(self.pos):
            value.add(char(ord('0') + self.consumeBanglaDigit()))

    if self.peek().isDigit:
        self.raiseError("Cannot mix Bangla and English digits in one number",
                        startLine, startCol)
    if self.peek().isAlphaAscii or self.peek() == '_':
        self.raiseError("Invalid character in numeric literal", startLine, startCol)
    self.push(if isFloat: TokenKind.Float else: TokenKind.Integer,
              value, startLine, startCol)

proc digitForBase(c: char, base: int): bool =
    case base
    of 2: c in {'0', '1'}
    of 8: c in {'0'..'7'}
    of 16: c.isDigit or c in {'a'..'f', 'A'..'F'}
    else: c.isDigit

proc appendUtf8(text: var string, codepoint: int) =
    ## Encode one Unicode scalar value without truncating it to a byte.
    if codepoint <= 0x7f:
        text.add(char(codepoint))
    elif codepoint <= 0x7ff:
        text.add(char(0xc0 or (codepoint shr 6)))
        text.add(char(0x80 or (codepoint and 0x3f)))
    elif codepoint <= 0xffff:
        text.add(char(0xe0 or (codepoint shr 12)))
        text.add(char(0x80 or ((codepoint shr 6) and 0x3f)))
        text.add(char(0x80 or (codepoint and 0x3f)))
    else:
        text.add(char(0xf0 or (codepoint shr 18)))
        text.add(char(0x80 or ((codepoint shr 12) and 0x3f)))
        text.add(char(0x80 or ((codepoint shr 6) and 0x3f)))
        text.add(char(0x80 or (codepoint and 0x3f)))

proc readHexEscape(self: var Lexer, count: int, escapeLine, escapeCol: int): int =
    var digits = ""
    for ignored in 0 ..< count:
        let c = self.peek()
        if c notin {'0'..'9', 'a'..'f', 'A'..'F'}:
            self.raiseError("Invalid unicode escape: expected " & $count &
                            " hex digits", escapeLine, escapeCol)
        digits.add(c)
        self.advance()
    result = parseHexInt(digits)
    if result > 0x10ffff or result in 0xd800 .. 0xdfff:
        self.raiseError("Invalid Unicode code point in string escape",
                        escapeLine, escapeCol)

proc readNumberToken(self: var Lexer, leadingDot = false) =
    let startLine = self.line
    let startCol = self.column
    self.useDigitScript(dsEnglish, startLine, startCol)
    var isFloat = leadingDot

    if not leadingDot and self.peek() == '0' and
       self.peek(1) in {'x', 'X', 'b', 'B', 'o', 'O'}:
        let prefix = self.peek(1)
        let base =
            if prefix in {'x', 'X'}: 16
            elif prefix in {'b', 'B'}: 2
            else: 8
        self.advance()
        self.advance()
        var digits = ""
        var lastWasUnderscore = false
        var sawUnderscore = false
        while self.isNotEnd:
            let c = self.peek()
            if digitForBase(c, base):
                digits.add(c)
                lastWasUnderscore = false
                self.advance()
            elif c == '_':
                if digits.len == 0 or lastWasUnderscore:
                    self.raiseError("Invalid underscore in based integer literal",
                                    startLine, startCol)
                sawUnderscore = true
                lastWasUnderscore = true
                self.advance()
            elif c.isAlphaNumeric or c == '_':
                self.raiseError("Invalid digit '" & $c & "' in base " & $base &
                                " integer literal", startLine, startCol)
            else:
                break
        if digits.len == 0:
            self.raiseError("Invalid based integer literal", startLine, startCol)
        if lastWasUnderscore:
            self.raiseError("Invalid trailing underscore in integer literal",
                            startLine, startCol)
        discard sawUnderscore
        let value = (if base == 16: "0x" elif base == 2: "0b" else: "0o") & digits
        self.push(TokenKind.Integer, value, startLine, startCol)
        return

    var digits = if leadingDot: "0" else: ""
    var lastWasUnderscore = false
    while not leadingDot and self.isNotEnd and
          (self.peek().isDigit or self.peek() == '_'):
        if self.peek() == '_':
            if digits.len == 0:
                self.raiseError("Numeric literal cannot start with an underscore",
                                startLine, startCol)
            if lastWasUnderscore:
                self.raiseError("Consecutive underscores are not allowed in a numeric literal",
                                startLine, startCol)
            lastWasUnderscore = true
            self.advance()
        else:
            digits.add(self.peek())
            lastWasUnderscore = false
            self.advance()
    if lastWasUnderscore:
        self.raiseError("Numeric literal cannot end with an underscore",
                        startLine, startCol)

    if leadingDot:
        digits.add('.')
        while self.isNotEnd and self.peek().isDigit:
            digits.add(self.peek())
            self.advance()
    elif self.peek() == '.' and self.peek(1).isDigit:
        isFloat = true
        digits.add('.')
        self.advance()
        while self.isNotEnd and (self.peek().isDigit or self.peek() == '_'):
            if self.peek() == '_':
                if lastWasUnderscore:
                    self.raiseError("Consecutive underscores are not allowed in a numeric literal",
                                    startLine, startCol)
                lastWasUnderscore = true
                self.advance()
            else:
                digits.add(self.peek())
                lastWasUnderscore = false
                self.advance()
        if lastWasUnderscore:
            self.raiseError("Numeric literal cannot end with an underscore",
                            startLine, startCol)
    elif self.peek() == '.' and
         (self.peek(1) in {'e', 'E'} or
          (not self.peek(1).isAlphaAscii and not self.peek(1).isDigit and
           self.peek(1) notin {'_', '.'})):
        isFloat = true
        digits.add('.')
        self.advance()

    if self.peek() in {'e', 'E'}:
        isFloat = true
        digits.add('e')
        self.advance()
        if self.peek() in {'+', '-'}:
            digits.add(self.peek())
            self.advance()
        if not self.peek().isDigit:
            self.raiseError("Malformed exponent: expected digits after '" & digits & "'",
                            startLine, startCol)
        var exponentDigits = 0
        var previousUnderscore = false
        while self.isNotEnd and (self.peek().isDigit or self.peek() == '_'):
            if self.peek() == '_':
                if exponentDigits == 0 or previousUnderscore:
                    self.raiseError("Invalid underscore in exponent",
                                    startLine, startCol)
                previousUnderscore = true
            else:
                digits.add(self.peek())
                inc exponentDigits
                previousUnderscore = false
            self.advance()
        if previousUnderscore:
            self.raiseError("Invalid trailing underscore in exponent",
                            startLine, startCol)

    if self.peek().isAlphaNumeric or self.peek() == '_':
        self.raiseError("Invalid character in numeric literal", startLine, startCol)
    if self.isBanglaDigitAt(self.pos):
        self.raiseError("Cannot mix Bangla and English digits in one number",
                        startLine, startCol)

    if isFloat:
        self.push(TokenKind.Float, digits, startLine, startCol)
    else:
        self.push(TokenKind.Integer, digits, startLine, startCol)

proc isMultilineQuote(self: Lexer, quote: char): bool =
    self.peek() == quote and self.peek(1) == quote and self.peek(2) == quote

proc readString(self: var Lexer) =
    let startLine = self.line
    let startCol = self.column
    let quote = self.peek()
    let multiline = self.isMultilineQuote(quote)

    self.advance()
    if multiline:
        self.advance()
        self.advance()

    var text = ""
    var closed = false
    while self.isNotEnd:
        if multiline:
            if self.peek() == quote and self.peek(1) == quote and self.peek(
                    2) == quote:
                self.advance()
                self.advance()
                self.advance()
                closed = true
                break
        elif self.peek() == quote:
            self.advance()
            closed = true
            break

        if self.peek() == '\\':
            let escapeLine = self.line
            let escapeCol = self.column
            self.advance()
            if not self.isNotEnd:
                break
            let escaped = self.peek()
            self.advance()
            if escaped in escapeChars:
                text.add(escapeChars[escaped])
            elif escaped == 'u':
                text.appendUtf8(self.readHexEscape(4, escapeLine, escapeCol))
            elif escaped == 'U':
                text.appendUtf8(self.readHexEscape(8, escapeLine, escapeCol))
            elif escaped == 'x':
                text.add(char(self.readHexEscape(2, escapeLine, escapeCol)))
            else:
                self.raiseError("Invalid escape sequence '\\" & $escaped & "'",
                                escapeLine, escapeCol)
        elif self.peek() == '\n':
            if not multiline:
                self.raiseError("Unterminated string literal: newline in string",
                                startLine, startCol)
            text.add('\n')
            self.advance()
        else:
            text.add(self.peek())
            self.advance()

    if not closed:
        self.raiseError("Unterminated string literal", startLine, startCol)
    self.push(TokenKind.String, text, startLine, startCol)

proc readRawString(self: var Lexer) =
    let startLine = self.line
    let startCol = self.column
    self.advance() # opening backtick
    var text = ""
    var closed = false
    while self.isNotEnd:
        if self.peek() == '`':
            self.advance()
            closed = true
            break
        if self.peek() == '\n':
            text.add('\n')
            self.advance()
        else:
            text.add(self.peek())
            self.advance()
    if not closed:
        self.raiseError("Unterminated raw string literal", startLine, startCol)
    self.push(TokenKind.RawString, text, startLine, startCol)

proc readIdentifier(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    while self.isNotEnd and isIdentChar(self.peek()):
        self.advance()
    if self.isNotEnd and ord(self.peek()) >= 128:
        self.raiseError("Cannot mix Bangla and English characters in one identifier",
                        startLine, startCol)
    let value = self.getByIndex(start)
    if value in englishKeywords:
        self.push(englishKeywords[value], value, startLine, startCol)
    else:
        self.push(TokenKind.Identifier, value, startLine, startCol)

proc readBanglaIdentifier(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    while self.isNotEnd:
        let c = self.peek()
        if c.isAlphaAscii:
            self.raiseError("Cannot mix Bangla and English characters in one identifier",
                            startLine, startCol)
        elif c.isDigit or c == '_':
            self.advance()
        else:
            let rune = runeAt(self.source, self.pos)
            let codePoint = int(rune)
            if isBanglaLetter(codePoint) or isBanglaDigitCodePoint(codePoint):
                var runeSize = runeLenAt(self.source, self.pos)
                while runeSize > 0:
                    self.advance()
                    dec runeSize
            elif isBanglaCombiningMark(codePoint) and self.pos > start:
                var runeSize = runeLenAt(self.source, self.pos)
                while runeSize > 0:
                    self.advance()
                    dec runeSize
            elif codePoint <= 127:
                break
            else:
                if isBanglaCombiningMark(codePoint):
                    self.raiseError("A Bangla identifier cannot start with a combining mark",
                                    startLine, startCol)
                self.raiseError("Unsupported Unicode character in Bangla identifier",
                                startLine, startCol)
    let value = self.getByIndex(start)
    if value in banglaKeywords:
        self.push(banglaKeywords[value], value, startLine, startCol)
    else:
        self.push(TokenKind.Identifier, value, startLine, startCol)

proc isBoundaryStar(self: Lexer, starLength: int): bool =
    ## `*` / `**` directly before a name, after '(' or ',', is a starred
    ## parameter/argument marker rather than multiplication/power:
    ##   func f(*args, **kw) / f(*items) / a, *rest = ...
    ## Called before the operator characters are consumed.
    let next = self.peek(starLength)
    if not (next.isAlphaAscii or next == '_' or ord(next) >= 128):
        return false
    var index = self.pos - 1
    while index >= 0 and self.source[index] in {' ', '\t'}:
        dec index
    if index < 0:
        return true
    self.source[index] in {'(', ',', '[', '{'}

proc readOperator(self: var Lexer) =
    let startLine = self.line
    let startCol = self.column
    for op in operatorNames:
        if self.pos + op.len <= self.source.len and
           self.source[self.pos ..< self.pos + op.len] == op:
            var kind = operatorKind(op)
            if kind in {TokenKind.Mul, TokenKind.Power} and self.isBoundaryStar(op.len):
                kind = if kind == TokenKind.Mul: TokenKind.Star else: TokenKind.StarStar
            for ignored in 0 ..< op.len:
                self.advance()
            self.push(kind, op, startLine, startCol)
            return
    let bad = self.peek()
    if bad == '!':
        self.raiseError("Unexpected character '!': use 'not' for logical negation",
                        startLine, startCol)
    self.raiseError("Unexpected character '" & $bad & "'", startLine, startCol)

proc tokenize*(self: var Lexer): seq[Token] =
    ## Tokenizes the whole source and always emits exactly one trailing Eof.
    let invalidUtf8 = validateUtf8(self.source)
    if invalidUtf8 >= 0:
        raise newSyntaxError(self.file, "Invalid UTF-8 at byte " & $invalidUtf8,
                             1, 1, self.sourceLine(1))
    self.tokens = @[]
    self.line = 1
    self.column = 1
    self.pos = 0
    self.digitScript = dsNone
    self.groupingDepth = 0
    while self.isNotEnd:
        let c = self.peek()
        if c in {' ', '\t'}:
            self.skipSpace()
        elif c == '\n':
            let line = self.line
            let column = self.column
            self.advance()
            self.push(TokenKind.Newline, "\n", line, column)
            if self.groupingDepth == 0:
                self.digitScript = dsNone
        elif c == '#':
            self.skipComment()
        elif c.isDigit:
            self.readNumberToken()
        elif c in {'"', '\''}:
            self.readString()
        elif c == '`':
            self.readRawString()
        elif self.isBanglaDigitAt(self.pos):
            self.readBanglaNumberToken()
        elif c.isAlphaAscii or c == '_':
            self.readIdentifier()
        elif ord(c) >= 128:
            self.readBanglaIdentifier()
        else:
            let startLine = self.line
            let startCol = self.column
            self.advance()
            case c
            of '(':
                inc self.groupingDepth
                self.push(TokenKind.LParen, "(", startLine, startCol)
            of ')':
                self.groupingDepth = max(0, self.groupingDepth - 1)
                self.push(TokenKind.RParen, ")", startLine, startCol)
            of '{': self.push(TokenKind.LBrace, "{", startLine, startCol)
            of '}': self.push(TokenKind.RBrace, "}", startLine, startCol)
            of '[':
                inc self.groupingDepth
                self.push(TokenKind.LBracket, "[", startLine, startCol)
            of ']':
                self.groupingDepth = max(0, self.groupingDepth - 1)
                self.push(TokenKind.RBracket, "]", startLine, startCol)
            of ',': self.push(TokenKind.Comma, ",", startLine, startCol)
            of ':': self.push(TokenKind.Colon, ":", startLine, startCol)
            of ';':
                self.push(TokenKind.Semicolon, ";", startLine, startCol)
                if self.groupingDepth == 0:
                    self.digitScript = dsNone
            of '@': self.push(TokenKind.At, "@", startLine, startCol)
            of '.':
                if self.peek().isDigit:
                    # a float that started with '.' e.g. `.5`
                    self.readNumberToken(leadingDot = true)
                else:
                    self.push(TokenKind.Dot, ".", startLine, startCol)
            else:
                self.pos.inc(-1)
                self.column.dec
                self.readOperator()

    self.push(TokenKind.Eof, "", self.line, self.column)
    result = self.tokens
