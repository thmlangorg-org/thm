from token import TokenKind, Token

import strutils
import tables

from ../errors/error import NoStackError, ErrorType


var escapeChars = {'n': '\n', 't': '\t', 'r': '\r', '\\': '\\',
                   '\'': '\'', '"': '"'}.toTable

var banglaKeywords = {
    "যদি": TokenKind.If,
    "নহলে": TokenKind.ElIf,
    "অন্যথায়": TokenKind.Else,
    "অন্যথা": TokenKind.Else,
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
    "ল্যাম্বডা": TokenKind.Lambda,
    "ধরন": TokenKind.Typedef,
    "টাইপ": TokenKind.Typedef,
    "স্থির": TokenKind.Static
}.toTable

var englishKeywords = {
    "if": TokenKind.If,
    "elif": TokenKind.ElIf,
    "else": TokenKind.Else,
    "while": TokenKind.While,
    "for": TokenKind.For,
    "break": TokenKind.Break,
    "continue": TokenKind.Continue,
    "func": TokenKind.Function,
    "async": TokenKind.Async,
    "await": TokenKind.Await,
    "lambda": TokenKind.Lambda,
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
    "is": TokenKind.Is
}.toTable

const operatorNames = [
    "**=", "//=", "<<=", ">>=", ">=", "<=", "==", "!=", "+=", "-=", "*=", "/=", "%=",
    "&=", "|=", "^=", "<<", ">>", "**", "//", "=", "+", "-", "*", "/", "%", "<", ">",
    "&", "|", "^", "~"
]

proc operatorKind(op: string): TokenKind =
    case op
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
    else: Identifier

type
    Lexer* = object
        source*: string
        file*: string
        line*: int
        column*: int
        pos*: int
        tokens*: seq[Token]

proc newLexer*(source, file: string): Lexer =
    Lexer(source: source, file: file, line: 1, column: 1, pos: 0, tokens: @[])

proc isNotEnd(self: Lexer): bool =
    self.pos < self.source.len

proc peek(self: Lexer, offset = 0): char =
    let index = self.pos + offset
    if index >= 0 and index < self.source.len:
        self.source[index]
    else:
        '\0'

proc advance(self: var Lexer) =
    if self.isNotEnd:
        inc self.pos
        inc self.column

proc getByIndex(self: Lexer, start: int): string =
    if start < self.source.len:
        self.source[start ..< self.pos]
    else:
        ""

proc raiseError(self: Lexer, msg, source: string) =
    raise NoStackError(
        file: self.file,
        line: self.line,
        column: self.column,
        typeis: ErrorType.syntaxError,
        source: source,
        message: msg
    )

proc push(self: var Lexer, kind: TokenKind, value: string,
          startLine = 0, startCol = 0) =
    var token: Token
    case kind
    of TokenKind.Fstring:
        token = Token(kind: kind, fstringValue: @[Token(kind: TokenKind.String, value: value)])
    else:
        token = Token(kind: kind, value: value)
    token.line = if startLine == 0: self.line else: startLine
    token.column = if startCol == 0: self.column else: startCol
    token.endLine = self.line
    token.endCol = self.column
    self.tokens.add(token)

proc skipSpace(self: var Lexer) =
    while self.isNotEnd and self.peek() in {' ', '\t', '\r'}:
        self.advance()

proc skipComment(self: var Lexer) =
    while self.isNotEnd and self.peek() != '\n':
        self.advance()

proc skipNewline(self: var Lexer) =
    if self.peek() == '\n':
        self.advance()
        inc self.line
        self.column = 1

proc readNumber(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    var isFloat = false

    if self.peek() == '0' and self.peek(1) in {'x', 'X', 'b', 'B', 'o', 'O'}:
        let basePrefix = self.peek(1)
        self.advance()
        self.advance()
        var digitCount = 0
        while self.isNotEnd:
            let c = self.peek()
            let validDigit =
                if basePrefix in {'x', 'X'}:
                    c.isDigit or c in {'a'..'f', 'A'..'F'}
                elif basePrefix in {'b', 'B'}:
                    c in {'0', '1'}
                else:
                    c in {'0'..'7'}
            if validDigit:
                self.advance()
                inc digitCount
            elif c == '_':
                self.advance()
            else:
                break
        if digitCount == 0:
            self.raiseError("Invalid based integer literal", self.getByIndex(start))
        let value = self.getByIndex(start).replace("_", "")
        self.push(TokenKind.Integer, value, startLine, startCol)
        return

    while self.isNotEnd and (self.peek().isDigit or self.peek() == '_'):
        if self.peek() == '_':
            self.advance()
        else:
            self.advance()

    if self.peek() == '.':
        isFloat = true
        self.advance()
        if not self.peek().isDigit:
            self.raiseError("Number cannot end with a decimal point",
                            self.getByIndex(start))
        while self.isNotEnd and self.peek().isDigit:
            self.advance()

    if self.peek() in {'e', 'E'}:
        isFloat = true
        self.advance()
        if self.peek() in {'+', '-'}:
            self.advance()
        if not self.peek().isDigit:
            self.raiseError("Invalid exponent format", self.getByIndex(start))
        while self.isNotEnd and self.peek().isDigit:
            self.advance()

    if self.peek().isAlphaAscii or self.peek() == '_':
        self.raiseError("Invalid character in number", self.getByIndex(start))

    let value = self.getByIndex(start).replace("_", "")
    if isFloat:
        self.push(TokenKind.Float, value, startLine, startCol)
    else:
        self.push(TokenKind.Integer, value, startLine, startCol)

proc isMultilineString(self: Lexer): bool =
    (self.peek() == '"' and self.peek(1) == '"' and self.peek(2) == '"') or
    (self.peek() == '\'' and self.peek(1) == '\'' and self.peek(2) == '\'')

proc readString(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    let quote = self.peek()
    let multiline = self.isMultilineString()

    self.advance()
    if multiline:
        self.advance()
        self.advance()

    var text = ""
    var closed = false
    while self.isNotEnd:
        if multiline:
            if self.peek() == quote and self.peek(1) == quote and self.peek(2) == quote:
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
            self.advance()
            if not self.isNotEnd:
                break
            let escaped = self.peek()
            self.advance()
            if escaped in escapeChars:
                text.add(escapeChars[escaped])
            else:
                self.raiseError("Invalid escape sequence", self.getByIndex(start))
        elif self.peek() == '\n':
            if not multiline:
                self.raiseError("Unterminated string literal", self.getByIndex(start))
            text.add('\n')
            self.advance()
            inc self.line
            self.column = 1
        else:
            text.add(self.peek())
            self.advance()

    if not closed:
        self.raiseError("Unterminated string literal", self.getByIndex(start))
    if "${" in text:
        self.push(TokenKind.Fstring, text, startLine, startCol)
    else:
        self.push(TokenKind.String, text, startLine, startCol)

proc readFstring(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    self.advance()

    var text = ""
    var closed = false
    while self.isNotEnd:
        if self.peek() == '`':
            self.advance()
            closed = true
            break
        if self.peek() == '\\':
            self.advance()
            if not self.isNotEnd:
                break
            let escaped = self.peek()
            self.advance()
            if escaped in escapeChars:
                text.add(escapeChars[escaped])
            else:
                self.raiseError("Invalid escape sequence", self.getByIndex(start))
        elif self.peek() == '\n':
            text.add('\n')
            self.advance()
            inc self.line
            self.column = 1
        else:
            text.add(self.peek())
            self.advance()

    if not closed:
        self.raiseError("Unterminated f-string literal", self.getByIndex(start))
    self.push(TokenKind.Fstring, text, startLine, startCol)

proc readIdentifier(self: var Lexer) =
    let start = self.pos
    let startLine = self.line
    let startCol = self.column
    while self.isNotEnd and
          (self.peek().isAlphaAscii or self.peek().isDigit or
           self.peek() == '_'):
        self.advance()
    if self.isNotEnd and ord(self.peek()) >= 128:
        self.raiseError("Cannot mix Bangla and English characters in identifiers",
                        self.getByIndex(start))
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
        if ord(c) >= 128:
            self.advance()
        elif c.isDigit or c == '_':
            self.advance()
        elif c.isAlphaAscii:
            self.raiseError("Cannot mix Bangla and English characters in identifiers",
                            self.getByIndex(start))
        else:
            break

    let value = self.getByIndex(start)
    if value in banglaKeywords:
        self.push(banglaKeywords[value], value, startLine, startCol)
    else:
        self.push(TokenKind.Identifier, value, startLine, startCol)

proc readOperator(self: var Lexer) =
    let startLine = self.line
    let startCol = self.column
    for op in operatorNames:
        if self.source[self.pos ..< min(self.source.len, self.pos + op.len)] == op:
            for ignored in 0 ..< op.len:
                self.advance()
            self.push(operatorKind(op), op, startLine, startCol)
            return
    self.raiseError("Unrecognized character", $self.peek())

proc tokenize*(self: var Lexer): seq[Token] =
    self.tokens = @[]
    while self.isNotEnd:
        let c = self.peek()
        if c in {' ', '\t', '\r'}:
            self.skipSpace()
        elif c == '\n':
            self.push(TokenKind.Newline, "\n")
            self.skipNewline()
        elif c == '#':
            self.skipComment()
        elif c.isDigit:
            self.readNumber()
        elif c in {'"', '\''}:
            self.readString()
        elif c == '`':
            self.readFstring()
        elif c.isAlphaAscii or c == '_':
            self.readIdentifier()
        elif ord(c) >= 128:
            self.readBanglaIdentifier()
        else:
            case c
            of '(':
                self.advance()
                self.push(TokenKind.LParen, "(", self.line, self.column - 1)
            of ')':
                self.advance()
                self.push(TokenKind.RParen, ")", self.line, self.column - 1)
            of '{':
                self.advance()
                self.push(TokenKind.LBrace, "{", self.line, self.column - 1)
            of '}':
                self.advance()
                self.push(TokenKind.RBrace, "}", self.line, self.column - 1)
            of '[':
                self.advance()
                self.push(TokenKind.LBracket, "[", self.line, self.column - 1)
            of ']':
                self.advance()
                self.push(TokenKind.RBracket, "]", self.line, self.column - 1)
            of ',':
                self.advance()
                self.push(TokenKind.Comma, ",", self.line, self.column - 1)
            of '.':
                self.advance()
                self.push(TokenKind.Dot, ".", self.line, self.column - 1)
            of ':':
                self.advance()
                self.push(TokenKind.Colon, ":", self.line, self.column - 1)
            of ';':
                self.advance()
                self.push(TokenKind.Semicolon, ";", self.line, self.column - 1)
            of '@':
                self.advance()
                self.push(TokenKind.At, "@", self.line, self.column - 1)
            else:
                self.readOperator()

    self.push(TokenKind.Eof, "", self.line, self.column)
    result = self.tokens


