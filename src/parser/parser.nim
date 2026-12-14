# The parser converts lexer tokens into a visitor-ready abstract syntax tree.
from token import Token, TokenKind
import ./ast
import strutils
from ../errors/error import NoStackError, ErrorType, StackBack, TraceBackError

type
    Parser* = object
        tokens*: seq[Token]
        filePath*: string
        pos*: int
        traces*: seq[StackBack]
        tok*: Token

proc advance(self: var Parser)
proc parseExpression(self: var Parser): Expr
proc parseStatement(self: var Parser): Expr
proc parseBlock(self: var Parser): seq[Expr]
proc parsePostfix(self: var Parser): Expr
proc peekKindAfterIdentifier(self: Parser): TokenKind
proc parseOr(self: var Parser): Expr
proc parseAnd(self: var Parser): Expr
proc parseNot(self: var Parser): Expr
proc parseComparison(self: var Parser): Expr
proc parseAdditive(self: var Parser): Expr
proc parseMultiplicative(self: var Parser): Expr
proc parseUnary(self: var Parser): Expr
proc parseLambdaExpression(self: var Parser): Expr
proc hasColonBeforeRBrace(self: Parser): bool

proc newParser*(tokens: seq[Token], filePath = ""): Parser =
    result = Parser(tokens: tokens, filePath: filePath, pos: 0, traces: @[])
    result.advance()

proc advance(self: var Parser) =
    if self.pos < self.tokens.len:
        self.tok = self.tokens[self.pos]
        inc self.pos
    else:
        self.tok = Token(kind: TokenKind.Eof, value: "")

proc raiseErrorWithCurrentToken(self: Parser, msg: string) =
    raise NoStackError(
        message: msg,
        typeis: ErrorType.syntaxError,
        file: self.filePath,
        line: self.tok.line,
        column: self.tok.column,
        source: self.tok.value
    )

proc consume(self: var Parser, kind: TokenKind, msg: string) =
    if self.tok.kind == kind:
        self.advance()
    else:
        self.raiseErrorWithCurrentToken(msg)

proc match(self: var Parser, kind: TokenKind): bool =
    if self.tok.kind == kind:
        self.advance()
        true
    else:
        false

proc skipSeparators(self: var Parser) =
    while self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon}:
        self.advance()

proc parseIdentifier(self: var Parser, msg = "Expected identifier"): string =
    if self.tok.kind != TokenKind.Identifier:
        self.raiseErrorWithCurrentToken(msg)
    let name = self.tok.value
    self.advance()
    name

proc parseTypeName(self: var Parser): string =
    let name = self.parseIdentifier("Expected type name")
    var typeNameResult = name
    if self.tok.kind == TokenKind.LBracket:
        self.advance()
        var parts: seq[string] = @[]
        if self.tok.kind != TokenKind.RBracket:
            parts.add(self.parseTypeName())
            while self.match(TokenKind.Comma):
                parts.add(self.parseTypeName())
        self.consume(TokenKind.RBracket, "Expected ']' in type")
        typeNameResult &= "[" & parts.join(",") & "]"
    typeNameResult

proc parseBlock(self: var Parser): seq[Expr] =
    discard self.match(TokenKind.Do)
    self.consume(TokenKind.LBrace, "Expected '{' to start block")
    skipSeparators(self)
    var statements: seq[Expr] = @[]
    while self.tok.kind != TokenKind.RBrace and self.tok.kind != TokenKind.Eof:
        statements.add(self.parseStatement())
        skipSeparators(self)
    self.consume(TokenKind.RBrace, "Expected '}' to close block")
    statements

proc parseParameter(self: var Parser): Parameter =
    var parameter = Parameter(name: "", typeName: "", defaultValue: nil)
    parameter.name = self.parseIdentifier("Expected parameter name")
    if self.match(TokenKind.Colon):
        parameter.typeName = self.parseTypeName()
    if self.match(TokenKind.Assign):
        parameter.defaultValue = self.parseExpression()
    parameter

proc parseFunctionExpression(self: var Parser, isAsync = false,
                             decorators: seq[Expr] = @[]): Expr =
    let startToken = self.tok
    self.consume(TokenKind.Function, "Expected 'func'")
    var name = ""
    if self.tok.kind == TokenKind.Identifier:
        name = self.parseIdentifier()
    var generics: seq[string] = @[]
    if self.match(TokenKind.LBracket):
        if self.tok.kind != TokenKind.RBracket:
            generics.add(self.parseIdentifier("Expected generic parameter"))
            while self.match(TokenKind.Comma):
                generics.add(self.parseIdentifier("Expected generic parameter"))
        self.consume(TokenKind.RBracket, "Expected ']' after generic parameters")
    self.consume(TokenKind.LParen, "Expected '(' after function name")
    var parameters: seq[Parameter] = @[]
    if self.tok.kind != TokenKind.RParen:
        parameters.add(self.parseParameter())
        while self.match(TokenKind.Comma):
            parameters.add(self.parseParameter())
    self.consume(TokenKind.RParen, "Expected ')' after parameters")
    var returnType = ""
    if self.match(TokenKind.Colon):
        returnType = self.parseTypeName()
    let body = self.parseBlock()
    let function = FunctionExpr(
        name: name,
        parameters: parameters,
        returnType: returnType,
        generics: generics,
        body: body,
        isAsync: isAsync,
        decorators: decorators
    )
    function.sourceLoc = SourceLocation(line: startToken.line, column: startToken.column)
    function

proc parseClassExpression(self: var Parser): Expr =
    self.consume(TokenKind.Class, "Expected 'class'")
    let name = self.parseIdentifier("Expected class name")
    var bases: seq[Expr] = @[]
    if self.match(TokenKind.LParen):
        if self.tok.kind != TokenKind.RParen:
            bases.add(self.parsePostfix())
            while self.match(TokenKind.Comma):
                bases.add(self.parsePostfix())
        self.consume(TokenKind.RParen, "Expected ')' after base classes")
    let body = self.parseBlock()
    ClassExpr(name: name, bases: bases, body: body)

proc parseIfExpression(self: var Parser): Expr =
    let startToken = self.tok
    self.consume(TokenKind.If, "Expected 'if'")
    let condition = self.parseExpression()
    let thenBranch = self.parseBlock()
    var elifBranches: seq[tuple[condition: Expr, body: seq[Expr]]] = @[]
    var elseBranch: seq[Expr] = @[]
    while self.tok.kind == TokenKind.ElIf:
        self.advance()
        let elifCondition = self.parseExpression()
        let elifBody = self.parseBlock()
        elifBranches.add((elifCondition, elifBody))
    if self.tok.kind == TokenKind.Else:
        self.advance()
        elseBranch = self.parseBlock()
    let ifResult = IfExpr(
        condition: condition,
        thenBranch: thenBranch,
        elifBranches: elifBranches,
        elseBranch: elseBranch
    )
    ifResult.sourceLoc = SourceLocation(line: startToken.line, column: startToken.column)
    ifResult

proc parseWhileExpression(self: var Parser): Expr =
    self.consume(TokenKind.While, "Expected 'while'")
    let condition = self.parseExpression()
    let body = self.parseBlock()
    WhileExpr(condition: condition, body: body)

proc parseForExpression(self: var Parser): Expr =
    self.consume(TokenKind.For, "Expected 'for'")
    let target = self.parseIdentifier("Expected loop variable")
    self.consume(TokenKind.In, "Expected 'in'")
    let iterable = self.parseExpression()
    let body = self.parseBlock()
    ForExpr(target: target, iterable: iterable, body: body)

proc parseTryExpression(self: var Parser): Expr =
    self.consume(TokenKind.Try, "Expected 'try'")
    let tryBody = self.parseBlock()
    var exceptClauses: seq[ExceptClause] = @[]
    while self.tok.kind == TokenKind.Except:
        self.advance()
        var exceptionName = ""
        if self.tok.kind == TokenKind.Identifier:
            exceptionName = self.parseIdentifier()
        var alias = ""
        if self.match(TokenKind.As):
            alias = self.parseIdentifier("Expected exception alias")
        let body = self.parseBlock()
        exceptClauses.add(ExceptClause(
            exceptionName: exceptionName,
            alias: alias,
            body: body
        ))
    var finallyBody: seq[Expr] = @[]
    if self.tok.kind == TokenKind.Finally:
        self.advance()
        finallyBody = self.parseBlock()
    TryExpr(
        tryBody: tryBody,
        exceptClauses: exceptClauses,
        finallyBody: finallyBody
    )

proc parseImportExpression(self: var Parser): Expr =
    self.consume(TokenKind.Import, "Expected 'import'")
    let first = self.parseIdentifier("Expected module name")
    var moduleName = first
    while self.match(TokenKind.Dot):
        moduleName &= "." & self.parseIdentifier("Expected module name")
    var names: seq[string] = @[]
    var aliases: seq[string] = @[]
    if self.match(TokenKind.As):
        names.add(moduleName)
        aliases.add(self.parseIdentifier("Expected import alias"))
    ImportExpr(
        moduleName: moduleName,
        names: names,
        aliases: aliases,
        isFrom: false
    )

proc parseFromExpression(self: var Parser): Expr =
    self.consume(TokenKind.From, "Expected 'from'")
    let first = self.parseIdentifier("Expected source module")
    var moduleName = first
    while self.match(TokenKind.Dot):
        moduleName &= "." & self.parseIdentifier("Expected module name")
    self.consume(TokenKind.Import, "Expected 'import'")
    var names: seq[string] = @[]
    var aliases: seq[string] = @[]
    if self.match(TokenKind.LParen):
        if self.tok.kind != TokenKind.RParen:
            names.add(self.parseIdentifier("Expected imported name"))
            while self.match(TokenKind.Comma):
                names.add(self.parseIdentifier("Expected imported name"))
        self.consume(TokenKind.RParen, "Expected ')' after imported names")
    else:
        names.add(self.parseIdentifier("Expected imported name"))
    if names.len == 1 and self.match(TokenKind.As):
        aliases.add(self.parseIdentifier("Expected import alias"))
    else:
        for ignored in names:
            aliases.add("")
    ImportExpr(
        moduleName: moduleName,
        names: names,
        aliases: aliases,
        isFrom: true
    )

proc parseTypeDefExpression(self: var Parser): Expr =
    self.consume(TokenKind.Typedef, "Expected 'typedef'")
    let name = self.parseIdentifier("Expected type name")
    self.consume(TokenKind.Assign, "Expected '=' in typedef")
    var types: seq[string] = @[]
    types.add(self.parseTypeName())
    while self.match(TokenKind.BitwiseOr):
        types.add(self.parseTypeName())
    TypeDefExpr(name: name, unionTypes: types)

proc parseRaiseExpression(self: var Parser): Expr =
    self.consume(TokenKind.Raise, "Expected 'raise'")
    var exceptionName = ""
    var argument: Expr = nil
    if self.tok.kind == TokenKind.Identifier:
        exceptionName = self.parseIdentifier()
        if self.match(TokenKind.LParen):
            if self.tok.kind != TokenKind.RParen:
                argument = self.parseExpression()
            self.consume(TokenKind.RParen, "Expected ')' after exception argument")
    RaiseExpr(exceptionName: exceptionName, argument: argument)

proc parseStatement(self: var Parser): Expr =
    skipSeparators(self)
    var decorators: seq[Expr] = @[]
    while self.tok.kind == TokenKind.At:
        self.advance()
        if self.tok.kind == TokenKind.Static:
            decorators.add(IdentifierExpr(name: "staticfunc"))
            self.advance()
        else:
            decorators.add(self.parsePostfix())
    var isAsync = false
    if self.tok.kind == TokenKind.Async:
        isAsync = true
        self.advance()
    if self.tok.kind == TokenKind.Function:
        return self.parseFunctionExpression(isAsync, decorators)
    if decorators.len > 0:
        self.raiseErrorWithCurrentToken("Decorator must precede a function or class")
    case self.tok.kind
    of TokenKind.If:
        self.parseIfExpression()
    of TokenKind.While:
        self.parseWhileExpression()
    of TokenKind.For:
        self.parseForExpression()
    of TokenKind.Try:
        self.parseTryExpression()
    of TokenKind.Function:
        self.parseFunctionExpression(false)
    of TokenKind.Class:
        self.parseClassExpression()
    of TokenKind.Import:
        self.parseImportExpression()
    of TokenKind.From:
        self.parseFromExpression()
    of TokenKind.Typedef:
        self.parseTypeDefExpression()
    of TokenKind.Return:
        self.advance()
        if self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon, TokenKind.RBrace, TokenKind.Eof}:
            ReturnExpr(value: nil)
        else:
            ReturnExpr(value: self.parseExpression())
    of TokenKind.Break:
        self.advance()
        BreakExpr()
    of TokenKind.Continue:
        self.advance()
        ContinueExpr()
    of TokenKind.Pass:
        self.advance()
        PassExpr()
    of TokenKind.Raise:
        self.parseRaiseExpression()
    else:
        if self.tok.kind == TokenKind.Identifier:
            let name = self.tok.value
            if self.pos < self.tokens.len and self.tokens[self.pos].kind == TokenKind.Colon:
                self.advance()
                self.consume(TokenKind.Colon, "Expected ':'")
                let typeName = self.parseTypeName()
                self.consume(TokenKind.Assign, "Expected '=' after type annotation")
                let value = self.parseExpression()
                return AssignmentExpr(name: name, value: value, typeName: typeName,
                                      target: IdentifierExpr(name: name))
        self.parseExpression()

proc parseOr(self: var Parser): Expr =
    var left = self.parseAnd()
    while self.tok.kind == TokenKind.Or:
        let opr = self.tok
        self.advance()
        left = BinaryExpr(left: left, right: self.parseAnd(), opr: opr)
    left

proc parseAnd(self: var Parser): Expr =
    var left = self.parseNot()
    while self.tok.kind == TokenKind.And:
        let opr = self.tok
        self.advance()
        left = BinaryExpr(left: left, right: self.parseNot(), opr: opr)
    left

proc parseNot(self: var Parser): Expr =
    if self.tok.kind == TokenKind.Not:
        let opr = self.tok
        self.advance()
        return UnaryExpr(operand: self.parseNot(), opr: opr)
    self.parseComparison()

proc parseComparison(self: var Parser): Expr =
    var left = self.parseAdditive()
    while self.tok.kind in {
        TokenKind.EqEq, TokenKind.Neq, TokenKind.Lt, TokenKind.LtEq,
        TokenKind.Gt, TokenKind.GtEq, TokenKind.In, TokenKind.NotIn,
        TokenKind.Is, TokenKind.IsNot
    }:
        var opr = self.tok
        self.advance()
        if opr.kind == TokenKind.Is and self.tok.kind == TokenKind.Not:
            opr = Token(
                kind: TokenKind.IsNot,
                value: "is not",
                line: opr.line,
                column: opr.column,
                endLine: opr.endLine,
                endCol: opr.endCol
            )
            self.advance()
        left = BinaryExpr(left: left, right: self.parseAdditive(), opr: opr)
    left

proc parseAdditive(self: var Parser): Expr =
    var left = self.parseMultiplicative()
    while self.tok.kind in {TokenKind.Add, TokenKind.Sub, TokenKind.BitwiseOr,
                            TokenKind.BitwiseXor}:
        let opr = self.tok
        self.advance()
        left = BinaryExpr(left: left, right: self.parseMultiplicative(), opr: opr)
    left

proc parseMultiplicative(self: var Parser): Expr =
    var left = self.parseUnary()
    while self.tok.kind in {TokenKind.Mul, TokenKind.Div, TokenKind.Mod,
                            TokenKind.Power, TokenKind.FloorDiv, TokenKind.BitwiseAnd,
                            TokenKind.ShiftLeft, TokenKind.ShiftRight}:
        let opr = self.tok
        self.advance()
        left = BinaryExpr(left: left, right: self.parseUnary(), opr: opr)
    left

proc parseUnary(self: var Parser): Expr =
    if self.tok.kind in {TokenKind.Add, TokenKind.Sub, TokenKind.BitwiseNot}:
        let opr = self.tok
        self.advance()
        return UnaryExpr(operand: self.parseUnary(), opr: opr)
    self.parsePostfix()

proc parseLambdaExpression(self: var Parser): Expr =
    self.consume(TokenKind.Lambda, "Expected 'lambda'")
    var parameters: seq[Parameter] = @[]
    if self.tok.kind notin {TokenKind.Colon, TokenKind.Newline, TokenKind.RParen,
                            TokenKind.RBrace, TokenKind.Eof}:
        while self.tok.kind == TokenKind.Identifier:
            parameters.add(Parameter(name: self.parseIdentifier(), typeName: "", defaultValue: nil))
            if not self.match(TokenKind.Comma):
                break
    self.consume(TokenKind.Colon, "Expected ':' in lambda")
    LambdaExpr(parameters: parameters, body: self.parseExpression())

proc parseExpression(self: var Parser): Expr =
    var expression = self.parseOr()
    if self.tok.kind == TokenKind.If:
        self.advance()
        let condition = self.parseOr()
        self.consume(TokenKind.Else, "Expected 'else' in ternary expression")
        let elseExpression = self.parseExpression()
        expression = TernaryExpr(thenExpr: expression, condition: condition,
                                 elseExpr: elseExpression)
    elif self.tok.kind in {TokenKind.Assign, TokenKind.AddAssign, TokenKind.SubAssign,
                           TokenKind.MulAssign, TokenKind.DivAssign, TokenKind.ModAssign,
                           TokenKind.PowerAssign, TokenKind.FloorDivAssign}:
        let assignmentOperator = self.tok
        self.advance()
        let right = self.parseExpression()
        if expression of IdentifierExpr:
            return AssignmentExpr(name: IdentifierExpr(expression).name, value: right,
                                  typeName: "", operatorKind: assignmentOperator,
                                  target: expression)
        if expression of IndexExpr or expression of AttributeExpr:
            return AssignmentExpr(name: "", value: right, typeName: "",
                                  operatorKind: assignmentOperator, target: expression)
        return BinaryExpr(left: expression, right: right, opr: assignmentOperator)
    expression

proc parseDictEntry(self: var Parser): tuple[key: Expr, value: Expr] =
    var key: Expr
    if self.tok.kind == TokenKind.String:
        key = StringExpr(value: self.tok.value)
        self.advance()
    elif self.tok.kind == TokenKind.Identifier:
        key = StringExpr(value: self.tok.value)
        self.advance()
    else:
        key = self.parseExpression()
    self.consume(TokenKind.Colon, "Expected ':' after dictionary key")
    (key, self.parseExpression())

proc parsePostfix(self: var Parser): Expr =
    var expression: Expr
    let tok = self.tok
    case tok.kind
    of TokenKind.Integer:
        var value: int
        if tok.value.startsWith("0x") or tok.value.startsWith("0X"):
            value = parseHexInt(tok.value[2 .. ^1])
        elif tok.value.startsWith("0b") or tok.value.startsWith("0B"):
            value = parseBinInt(tok.value[2 .. ^1])
        elif tok.value.startsWith("0o") or tok.value.startsWith("0O"):
            value = parseOctInt(tok.value[2 .. ^1])
        else:
            value = parseInt(tok.value)
        self.advance()
        expression = IntegerExpr(value: value)
    of TokenKind.Float:
        expression = FloatExpr(value: parseFloat(tok.value))
        self.advance()
    of TokenKind.String:
        expression = StringExpr(value: tok.value)
        self.advance()
    of TokenKind.Fstring:
        let text = if tok.fstringValue.len > 0: tok.fstringValue[0].value else: ""
        self.advance()
        var parts: seq[Expr] = @[]
        var start = 0
        while start < text.len:
            let openAt = text.find("${", start)
            if openAt < 0:
                if start < text.len:
                    parts.add(StringExpr(value: text[start .. ^1]))
                break
            if openAt > start:
                parts.add(StringExpr(value: text[start ..< openAt]))
            let closeAt = text.find("}", openAt + 2)
            if closeAt < 0:
                parts.add(StringExpr(value: text[openAt .. ^1]))
                break
            let name = text[openAt + 2 ..< closeAt].strip()
            if name.len > 0:
                parts.add(IdentifierExpr(name: name))
            start = closeAt + 1
        expression = FStringExpr(parts: parts)
    of TokenKind.True:
        self.advance()
        expression = BoolExpr(value: true)
    of TokenKind.False:
        self.advance()
        expression = BoolExpr(value: false)
    of TokenKind.None:
        self.advance()
        expression = NoneExpr()
    of TokenKind.Identifier:
        let name = tok.value
        self.advance()
        expression = IdentifierExpr(name: name)
    of TokenKind.Super:
        self.advance()
        expression = IdentifierExpr(name: "super")
    of TokenKind.LParen:
        self.advance()
        if self.tok.kind == TokenKind.RParen:
            self.advance()
            expression = TupleExpr(elements: @[])
        else:
            let first = self.parseExpression()
            if self.match(TokenKind.Comma):
                var elements: seq[Expr] = @[first]
                if self.tok.kind != TokenKind.RParen:
                    elements.add(self.parseExpression())
                    while self.match(TokenKind.Comma):
                        if self.tok.kind == TokenKind.RParen:
                            break
                        elements.add(self.parseExpression())
                self.consume(TokenKind.RParen, "Expected ')'")
                expression = TupleExpr(elements: elements)
            else:
                self.consume(TokenKind.RParen, "Expected ')'")
                expression = first
    of TokenKind.LBracket:
        self.advance()
        var elements: seq[Expr] = @[]
        if self.tok.kind != TokenKind.RBracket:
            elements.add(self.parseExpression())
            while self.match(TokenKind.Comma):
                if self.tok.kind == TokenKind.RBracket:
                    break
                elements.add(self.parseExpression())
        self.consume(TokenKind.RBracket, "Expected ']'")
        expression = ListExpr(elements: elements)
    of TokenKind.LBrace:
        self.advance()
        if self.tok.kind == TokenKind.RBrace:
            self.advance()
            expression = DictExpr(keys: @[], values: @[])
        elif self.hasColonBeforeRBrace():
            var keys: seq[Expr] = @[]
            var values: seq[Expr] = @[]
            let entry = self.parseDictEntry()
            keys.add(entry.key)
            values.add(entry.value)
            while self.match(TokenKind.Comma):
                if self.tok.kind == TokenKind.RBrace:
                    break
                let nextEntry = self.parseDictEntry()
                keys.add(nextEntry.key)
                values.add(nextEntry.value)
            self.consume(TokenKind.RBrace, "Expected '}'")
            expression = DictExpr(keys: keys, values: values)
        else:
            var elements: seq[Expr] = @[]
            if self.tok.kind != TokenKind.RBrace:
                elements.add(self.parseExpression())
                while self.match(TokenKind.Comma):
                    if self.tok.kind == TokenKind.RBrace:
                        break
                    elements.add(self.parseExpression())
            self.consume(TokenKind.RBrace, "Expected '}'")
            expression = SetExpr(elements: elements)
    of TokenKind.Lambda:
        expression = self.parseLambdaExpression()
    of TokenKind.Await:
        self.advance()
        expression = AwaitExpr(value: self.parseUnary())
    else:
        self.raiseErrorWithCurrentToken("Unexpected token in expression")

    while true:
        if self.match(TokenKind.LParen):
            var arguments: seq[tuple[name: string, value: Expr]] = @[]
            if self.tok.kind != TokenKind.RParen:
                if self.tok.kind == TokenKind.Identifier and self.peekKindAfterIdentifier() == TokenKind.Assign:
                    let name = self.parseIdentifier()
                    self.consume(TokenKind.Assign, "Expected '='")
                    arguments.add((name, self.parseExpression()))
                    while self.match(TokenKind.Comma):
                        if self.tok.kind == TokenKind.Identifier and self.peekKindAfterIdentifier() == TokenKind.Assign:
                            let keywordName = self.parseIdentifier()
                            self.consume(TokenKind.Assign, "Expected '='")
                            arguments.add((keywordName, self.parseExpression()))
                        else:
                            arguments.add(("", self.parseExpression()))
                else:
                    arguments.add(("", self.parseExpression()))
                    while self.match(TokenKind.Comma):
                        arguments.add(("", self.parseExpression()))
            self.consume(TokenKind.RParen, "Expected ')' after arguments")
            expression = CallExpr(callee: expression, arguments:
                block:
                    var positional: seq[Expr] = @[]
                    for argument in arguments:
                        positional.add(argument.value)
                    positional,
                keywordArguments: arguments)
        elif self.match(TokenKind.LBracket):
            let index = self.parseExpression()
            self.consume(TokenKind.RBracket, "Expected ']'")
            expression = IndexExpr(objectExpr: expression, index: index)
        elif self.match(TokenKind.Dot):
            let attribute = self.parseIdentifier("Expected attribute name")
            expression = AttributeExpr(objectExpr: expression, attribute: attribute)
        else:
            break
    expression.sourceLoc = SourceLocation(line: tok.line, column: tok.column)
    expression

proc peekKindAfterIdentifier(self: Parser): TokenKind =
    if self.pos < self.tokens.len:
        self.tokens[self.pos].kind
    else:
        TokenKind.Eof

proc hasColonBeforeRBrace(self: Parser): bool =
    var index = self.pos
    var depth = 0
    while index < self.tokens.len:
        let kind = self.tokens[index].kind
        case kind
        of TokenKind.LBrace:
            inc depth
        of TokenKind.RBrace:
            if depth == 0:
                break
            dec depth
        of TokenKind.Colon:
            if depth == 0:
                return true
        else:
            discard
        inc index
    false

proc parse*(self: var Parser): Programs =
    var programs = Programs(statements: @[])
    skipSeparators(self)
    while self.tok.kind != TokenKind.Eof:
        programs.statements.add(self.parseStatement())
        if self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof}:
            continue
        skipSeparators(self)
    programs
