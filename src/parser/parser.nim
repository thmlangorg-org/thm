#
# Parser for Thm.
#
# Precedence (lowest to highest), Python-like:
#
#   lambda                       lambda x: e
#   conditional                  a if c else b
#   or
#   and
#   not x
#   comparison                   == != < <= > >= in, not in, is, is not
#   bitwise or                   |
#   bitwise xor                  ^
#   bitwise and                  &
#   shift                        << >>
#   additive                     + -
#   multiplicative               * / // %
#   unary                        +x -x ~x
#   power                        **   (right associative)
#   primary/postfix              call, index, slice, attribute
#
# Statements are separated by newlines or ';'. Blocks are `do { ... }` (or the
# Bangla `কর { ... }`), so statements never rely on indentation.
#
# `if` is an expression: `x = if c do { 1 } else do { 2 }`. In statement
# position a trailing `=` is treated as a following statement even without a
# newline (`tab.stop = 4`), so the two forms do not collide.
#

import std/strutils
import std/tables

from token import Token, TokenKind, isAssignmentKind
from ./lexer import Lexer, newLexer, tokenize
import ./ast
from ../errors/error import NoStackError, newSyntaxError, sourceLineAt, excerpt

type
    Parser* = object
        tokens: seq[Token]
        filePath*: string
        pos: int
        tok: Token
        lines: seq[string]

proc skipSeparators(self: var Parser)
proc parseExpression(self: var Parser): Expr
proc parseStatement(self: var Parser): Expr
proc parseBlock(self: var Parser): seq[Expr]
proc parseOr(self: var Parser): Expr
proc parsePrimary(self: var Parser): Expr
proc parseUnary(self: var Parser): Expr
proc parseTarget(self: var Parser): Expr
proc parseSubscriptSuffix(self: var Parser, target: Expr): Expr
proc parseSimpleStatement(self: var Parser): Expr
proc parseTypeExpression(self: var Parser): string
proc parseComprehension(self: var Parser, kind: ComprehensionKind,
        element: Expr): Expr
proc buildFString(self: var Parser, token: Token): Expr
proc parseBraceLiteral(self: var Parser): Expr

proc newParser*(tokens: seq[Token], filePath = ""): Parser =
    result = Parser(tokens: tokens, filePath: filePath, pos: 0, lines: @[])
    if tokens.len > 0:
        result.tok = tokens[0]
        result.pos = 1

proc newSourceParser*(source: string, filePath = ""): Parser =
    ## Convenience: tokenizes `source` and returns a ready parser.
    var lexer = newLexer(source, filePath)
    let tokens = lexer.tokenize()
    result = newParser(tokens, filePath)
    var line = 1
    while line <= tokens[^1].line:
        result.lines.add(sourceLineAt(source, line))
        inc line

proc locationOf(self: Parser, token: Token): SourceLocation =
    SourceLocation(file: self.filePath, line: token.line, column: token.column)

proc tokenSource(self: Parser, token: Token): string =
    if token.line >= 1 and token.line <= self.lines.len:
        return excerpt(self.lines[token.line - 1], token.column)
    token.value

proc raiseError*(self: Parser, msg: string, token: Token) =
    raise newSyntaxError(self.filePath, msg, token.line, token.column,
                         self.tokenSource(token))

proc raiseErrorWithCurrentToken(self: Parser, msg: string) =
    self.raiseError(msg, self.tok)

proc advance(self: var Parser) =
    if self.pos < self.tokens.len:
        self.tok = self.tokens[self.pos]
        inc self.pos
    else:
        self.tok = Token(kind: TokenKind.Eof)

proc peekKind(self: Parser, offset = 0): TokenKind =
    ## The kind of the token `offset` places after the current token
    ## (offset 0 is the next token, not the current one).
    let index = self.pos + offset
    if index >= 0 and index < self.tokens.len:
        self.tokens[index].kind
    else:
        TokenKind.Eof

proc currentKind*(self: Parser): TokenKind =
    self.tok.kind

proc atNewline(self: Parser): bool =
    self.tok.kind == TokenKind.Newline

proc nextToken(self: var Parser): Token =
    ## Consumes and returns the current token.
    result = self.tok
    self.advance()

proc expect(self: var Parser, kind: TokenKind, msg: string): Token {.discardable.} =
    if self.tok.kind != kind:
        self.raiseErrorWithCurrentToken(msg)
    result = self.tok
    self.advance()

proc match(self: var Parser, kind: TokenKind): bool =
    if self.tok.kind == kind:
        self.advance()
        true
    else:
        false

proc isName(self: Parser, token: Token): bool =
    token.kind == TokenKind.Identifier

proc parseName(self: var Parser, msg = "Expected a name"): string =
    if self.tok.kind != TokenKind.Identifier:
        self.raiseErrorWithCurrentToken(msg)
    result = self.tok.value
    self.advance()

proc skipSeparators(self: var Parser) =
    while self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon}:
        self.advance()

proc atStatementEnd(self: Parser): bool =
    self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon, TokenKind.RBrace,
                      TokenKind.Eof}

proc atBlockEnd(self: Parser): bool =
    self.tok.kind in {TokenKind.ElIf, TokenKind.Else, TokenKind.Except,
                      TokenKind.Finally, TokenKind.Eof}

# ---- blocks and statements --------------------------------------------------

proc parseBlock(self: var Parser): seq[Expr] =
    discard self.match(TokenKind.Do)
    discard self.expect(TokenKind.LBrace, "Expected '{' at the start of a block " &
                "(blocks are written `do { ... }`)")
    skipSeparators(self)
    result = @[]
    while self.tok.kind != TokenKind.RBrace and self.tok.kind != TokenKind.Eof:
        let start = self.tok
        let statement = self.parseStatement()
        if statement.sourceLoc.line == 0:
            statement.sourceLoc = self.locationOf(start)
        result.add(statement)
        skipSeparators(self)
    self.expect(TokenKind.RBrace, "Expected '}' at the end of a block")

proc parseInlineOrBlock(self: var Parser): seq[Expr] =
    ## Loop bodies may be a block or a single inline statement.
    if self.tok.kind in {TokenKind.LBrace, TokenKind.Do}:
        self.parseBlock()
    elif self.atNewline() or self.tok.kind == TokenKind.Eof:
        @[]
    else:
        let statement = self.parseSimpleStatement()
        @[statement]

proc parseLambdaExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Lambda, "Expected 'lambda'")
    var parameters: seq[Parameter] = @[]
    var seenKeywordOnly = false
    var varargsSeen = false
    var kwargsSeen = false
    while self.tok.kind != TokenKind.Colon and self.tok.kind != TokenKind.Eof:
        if self.tok.kind in {TokenKind.Star, TokenKind.Mul}:
            self.advance()
            seenKeywordOnly = true
            if self.tok.kind in {TokenKind.Comma, TokenKind.Colon, TokenKind.Eof}:
                ## bare `*`: keyword-only separator
                discard
            else:
                if varargsSeen:
                    self.raiseErrorWithCurrentToken("Duplicate '*args' parameter")
                varargsSeen = true
                parameters.add(Parameter(name: self.parseName("Expected parameter after '*'"),
                                         isVarargs: true))
        elif self.tok.kind in {TokenKind.StarStar, TokenKind.Power}:
            self.advance()
            if kwargsSeen:
                self.raiseErrorWithCurrentToken("Duplicate '**kwargs' parameter")
            kwargsSeen = true
            parameters.add(Parameter(name: self.parseName("Expected parameter after '**'"),
                                     isKwargs: true))
        else:
            if kwargsSeen:
                self.raiseErrorWithCurrentToken("'**kwargs' must be the last parameter")
            var parameter = Parameter(name: self.parseName("Expected lambda parameter"))
            if self.match(TokenKind.Colon):
                parameter.typeName = self.parseTypeExpression()
            if self.match(TokenKind.Assign):
                parameter.defaultValue = self.parseExpression()
            parameter.keywordOnly = seenKeywordOnly
            parameters.add(parameter)
        if not self.match(TokenKind.Comma):
            break
    self.expect(TokenKind.Colon, "Expected ':' after lambda parameters")
    result = Expr(LambdaExpr(parameters: parameters, body: self.parseExpression()))
    result.sourceLoc = self.locationOf(start)

proc parseIfExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.If, "Expected 'if'")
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
        elseBranch = self.parseInlineOrBlock()
    result = Expr(IfExpr(condition: condition, thenBranch: thenBranch,
                    elifBranches: elifBranches, elseBranch: elseBranch))
    result.sourceLoc = self.locationOf(start)

proc parseWhileExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.While, "Expected 'while'")
    let condition = self.parseExpression()
    let body = self.parseInlineOrBlock()
    var elseBody: seq[Expr] = @[]
    if self.tok.kind == TokenKind.Else:
        self.advance()
        elseBody = self.parseInlineOrBlock()
    result = Expr(WhileExpr(condition: condition, body: body, elseBody: elseBody))
    result.sourceLoc = self.locationOf(start)

proc parseTarget(self: var Parser): Expr =
    ## An assignment/for target: `name`, `a.b`, `items[i]`, `data[1:3]`.
    var target = self.parsePrimary()
    while true:
        if self.tok.kind == TokenKind.LBracket:
            let bracket = self.tok
            self.advance()
            target = self.parseSubscriptSuffix(target)
            target.sourceLoc = self.locationOf(bracket)
        elif self.tok.kind == TokenKind.Dot:
            self.advance()
            let attribute = self.parseName("Expected attribute name")
            let attributeExpr = AttributeExpr(objectExpr: target, attribute: attribute)
            attributeExpr.sourceLoc = target.sourceLoc
            target = attributeExpr
        else:
            break
    if not (target of IdentifierExpr or target of AttributeExpr or target of IndexExpr or
            target of SliceExpr):
        self.raiseError("Invalid assignment target", self.tokens[max(0, self.pos - 2)])
    target

proc parseTupleTarget(self: var Parser, first: Expr, closeKind: TokenKind): Expr =
    var elements: seq[Expr] = @[first]
    var rest: Expr = nil
    while self.match(TokenKind.Comma):
        if self.tok.kind == closeKind:
            break
        if self.tok.kind == TokenKind.Star:
            self.advance()
            rest = self.parseTarget()
        else:
            elements.add(self.parseTarget())
    if closeKind != TokenKind.Comma:
        self.expect(closeKind, "Expected closing bracket in assignment target")
    if rest == nil:
        for element in elements:
            if not (element of IdentifierExpr or element of AttributeExpr or
                    element of IndexExpr):
                self.raiseErrorWithCurrentToken("Invalid assignment target")
    result = TargetExpr(elements: elements, rest: rest,
                        kind: if closeKind == TokenKind.RBracket: LBracket else: Comma)

proc parseForExpression(self: var Parser, isAsync = false): Expr =
    let start = self.tok
    self.expect(TokenKind.For, "Expected 'for'")
    var targetExpr: Expr = nil
    var target = ""
    if self.tok.kind == TokenKind.LBracket:
        self.advance()
        targetExpr = self.parseTupleTarget(self.parseTarget(), TokenKind.RBracket)
        self.expect(TokenKind.In, "Expected 'in' in for statement")
    else:
        let first = self.parseTarget()
        if self.tok.kind == TokenKind.Comma:
            var elements: seq[Expr] = @[first]
            while self.match(TokenKind.Comma):
                if self.tok.kind == TokenKind.In:
                    break
                elements.add(self.parseTarget())
            self.expect(TokenKind.In, "Expected 'in' in for statement")
            targetExpr = TargetExpr(elements: elements, kind: TokenKind.Comma)
        else:
            targetExpr = first
            target = IdentifierExpr(first).name
            self.expect(TokenKind.In, "Expected 'in' in for statement")
    targetExpr.sourceLoc = self.locationOf(start)
    let iterable = self.parseOr()
    let body = self.parseInlineOrBlock()
    var elseBody: seq[Expr] = @[]
    if self.tok.kind == TokenKind.Else:
        self.advance()
        elseBody = self.parseInlineOrBlock()
    result = Expr(ForExpr(target: target, targetExpr: targetExpr, iterable: iterable, body: body,
                     elseBody: elseBody, isAsync: isAsync))
    result.sourceLoc = self.locationOf(start)

proc parseTryExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Try, "Expected 'try'")
    let tryBody = self.parseBlock()
    var exceptClauses: seq[ExceptClause] = @[]
    while self.tok.kind == TokenKind.Except:
        self.advance()
        var exceptionName = ""
        if self.tok.kind == TokenKind.Identifier:
            exceptionName = self.tok.value
            self.advance()
            while self.match(TokenKind.Dot):
                exceptionName &= "." & self.parseName("Expected exception class name")
        var alias = ""
        if self.match(TokenKind.As):
            alias = self.parseName("Expected a name after 'as'")
        let body = self.parseBlock()
        exceptClauses.add(ExceptClause(exceptionName: exceptionName, alias: alias, body: body))
    var elseBody: seq[Expr] = @[]
    if self.tok.kind == TokenKind.Else:
        self.advance()
        elseBody = self.parseBlock()
    var finallyBody: seq[Expr] = @[]
    if self.tok.kind == TokenKind.Finally:
        self.advance()
        finallyBody = self.parseBlock()
    if exceptClauses.len == 0 and finallyBody.len == 0:
        self.raiseErrorWithCurrentToken("'try' needs at least one 'except' or 'finally' block")
    result = Expr(TryExpr(tryBody: tryBody, exceptClauses: exceptClauses, elseBody: elseBody,
                     finallyBody: finallyBody))
    result.sourceLoc = self.locationOf(start)

proc parseRaiseExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Raise, "Expected 'raise'")
    var exceptionName = ""
    var argument: Expr = nil
    if not self.atStatementEnd():
        if self.tok.kind == TokenKind.Identifier:
            exceptionName = self.tok.value
            self.advance()
            while self.match(TokenKind.Dot):
                exceptionName &= "." & self.parseName("Expected exception class name")
            if self.match(TokenKind.LParen):
                if self.tok.kind != TokenKind.RParen:
                    argument = self.parseExpression()
                self.expect(TokenKind.RParen, "Expected ')' after exception message")
        else:
            self.raiseErrorWithCurrentToken("Expected an exception name after 'raise'")
    result = Expr(RaiseExpr(exceptionName: exceptionName, argument: argument))
    result.sourceLoc = self.locationOf(start)

proc parseImportNames(self: var Parser): tuple[names, aliases: seq[string]] =
    var names: seq[string] = @[]
    var aliases: seq[string] = @[]
    if self.match(TokenKind.LParen):
        while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
            var name = "*"
            if self.tok.kind == TokenKind.Mul:
                self.advance()
            else:
                name = self.parseName("Expected imported name")
                while self.match(TokenKind.Dot):
                    name &= "." & self.parseName("Expected module name")
            var alias = ""
            if self.match(TokenKind.As):
                alias = self.parseName("Expected import alias")
            names.add(name)
            aliases.add(alias)
            if not self.match(TokenKind.Comma):
                break
        self.expect(TokenKind.RParen, "Expected ')' after imported names")
    else:
        var name = "*"
        if self.tok.kind == TokenKind.Mul:
            self.advance()
        else:
            name = self.parseName("Expected imported name")
            while self.match(TokenKind.Dot):
                name &= "." & self.parseName("Expected module name")
        var alias = ""
        if self.match(TokenKind.As):
            alias = self.parseName("Expected import alias")
        names.add(name)
        aliases.add(alias)
    (names, aliases)

proc parseImportExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Import, "Expected 'import'")
    var modules: seq[tuple[moduleName: string, alias: string]] = @[]
    var first = self.parseName("Expected module name")
    while self.match(TokenKind.Dot):
        first &= "." & self.parseName("Expected module name")
    var alias = ""
    if self.match(TokenKind.As):
        alias = self.parseName("Expected import alias")
    modules.add((first, alias))
    while self.match(TokenKind.Comma):
        var nextName = self.parseName("Expected module name")
        while self.match(TokenKind.Dot):
            nextName &= "." & self.parseName("Expected module name")
        var nextAlias = ""
        if self.match(TokenKind.As):
            nextAlias = self.parseName("Expected import alias")
        modules.add((nextName, nextAlias))
    let imported = ImportExpr(moduleName: modules[0].moduleName, names: @[],
                              aliases: if modules[0].alias.len > 0: @[modules[0].alias] else: @[],
                              isFrom: false, level: 0)
    for index in 1 ..< modules.len:
        imported.extraModules.add(modules[index])
    imported.sourceLoc = self.locationOf(start)
    result = imported

proc parseFromExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.From, "Expected 'from'")
    var level = 0
    while self.match(TokenKind.Dot):
        inc level
    var moduleName = ""
    if self.tok.kind == TokenKind.Identifier:
        moduleName = self.parseName("Expected module name")
        while self.match(TokenKind.Dot):
            moduleName &= "." & self.parseName("Expected module name")
    if moduleName.len == 0 and level == 0:
        self.raiseErrorWithCurrentToken("Expected a module name after 'from'")
    self.expect(TokenKind.Import, "Expected 'import' after the module name")
    let imported = self.parseImportNames()
    result = ImportExpr(moduleName: moduleName, names: imported.names,
                        aliases: imported.aliases, isFrom: true, level: level)
    result.sourceLoc = self.locationOf(start)

proc parseTypeDefExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Typedef, "Expected 'typedef'")
    let name = self.parseName("Expected a type name")
    self.expect(TokenKind.Assign, "Expected '=' in a typedef")
    var types: seq[string] = @[self.parseTypeExpression()]
    while self.match(TokenKind.BitwiseOr):
        types.add(self.parseTypeExpression())
    result = TypeDefExpr(name: name, unionTypes: types)
    result.sourceLoc = self.locationOf(start)

proc parseDecorators(self: var Parser): seq[Expr] =
    result = @[]
    while self.tok.kind == TokenKind.At:
        let atToken = self.tok
        self.advance()
        var decorator: Expr
        if self.tok.kind == TokenKind.Static:
            decorator = IdentifierExpr(name: "staticmethod")
            self.advance()
        else:
            decorator = self.parsePrimary()
            while true:
                if self.match(TokenKind.LParen):
                    var arguments: seq[CallArgument] = @[]
                    var positional: seq[Expr] = @[]
                    var keywords: seq[tuple[name: string, value: Expr]] = @[]
                    if self.tok.kind != TokenKind.RParen:
                        while true:
                            if self.tok.kind == TokenKind.Identifier and
                               self.peekKind() == TokenKind.Assign:
                                let name = self.parseName()
                                self.advance()
                                let value = self.parseExpression()
                                arguments.add(CallArgument(kind: argKeyword, name: name,
                                                           value: value))
                                keywords.add((name, value))
                            else:
                                let value = self.parseExpression()
                                arguments.add(CallArgument(kind: argPositional, value: value))
                                positional.add(value)
                            if not self.match(TokenKind.Comma):
                                break
                    self.expect(TokenKind.RParen, "Expected ')' in decorator arguments")
                    let call = CallExpr(callee: decorator, argumentList: arguments,
                                        arguments: positional, keywordArguments: keywords)
                    call.sourceLoc = self.locationOf(atToken)
                    decorator = call
                elif self.match(TokenKind.Dot):
                    let attribute = AttributeExpr(objectExpr: decorator,
                                                  attribute: self.parseName("Expected attribute name"))
                    attribute.sourceLoc = self.locationOf(atToken)
                    decorator = attribute
                else:
                    break
        decorator.sourceLoc = self.locationOf(atToken)
        result.add(decorator)
        skipSeparators(self)

# ---- functions and classes --------------------------------------------------

proc parseTypeExpression(self: var Parser): string =
    ## Type annotations are kept as (normalized) text: `int`, `str | none`,
    ## `list[int]`, `dict[str, list[int]]`, `Optional[int]`.
    proc parseType(self: var Parser): string
    proc parseType(self: var Parser): string =
        if self.tok.kind == TokenKind.LParen:
            self.advance()
            var items: seq[string] = @[]
            while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
                items.add(parseType(self))
                if not self.match(TokenKind.Comma):
                    break
            self.expect(TokenKind.RParen, "Expected ')' in type")
            return "(" & items.join(", ") & ")"
        let name = self.parseName("Expected a type name")
        result = name
        if self.match(TokenKind.LBracket):
            var parameters: seq[string] = @[]
            while self.tok.kind != TokenKind.RBracket and self.tok.kind != TokenKind.Eof:
                parameters.add(parseType(self))
                if not self.match(TokenKind.Comma):
                    break
            self.expect(TokenKind.RBracket, "Expected ']' in type")
            result = name & "[" & parameters.join(", ") & "]"
    var alternatives: seq[string] = @[parseType(self)]
    while self.match(TokenKind.BitwiseOr):
        alternatives.add(parseType(self))
    alternatives.join("|")

proc parseParameter(self: var Parser): Parameter =
    if self.tok.kind in {TokenKind.Star, TokenKind.Mul}:
        self.advance()
        var varargs = Parameter(isVarargs: true)
        if self.tok.kind in {TokenKind.Comma, TokenKind.RParen, TokenKind.Colon}:
            ## bare `*`: keyword-only separator (annotation on it is skipped)
            if self.tok.kind == TokenKind.Colon:
                discard self.parseTypeExpression()
            return varargs
        varargs.name = self.parseName("Expected parameter name after '*'")
        if self.match(TokenKind.Colon):
            varargs.typeName = self.parseTypeExpression()
        return varargs
    if self.tok.kind in {TokenKind.StarStar, TokenKind.Power}:
        self.advance()
        var kwargs = Parameter(isKwargs: true,
                               name: self.parseName("Expected parameter name after '**'"))
        if self.match(TokenKind.Colon):
            kwargs.typeName = self.parseTypeExpression()
        return kwargs
    var parameter = Parameter()
    parameter.name = self.parseName("Expected parameter name")
    if self.match(TokenKind.Colon):
        parameter.typeName = self.parseTypeExpression()
    if self.match(TokenKind.Assign):
        parameter.defaultValue = self.parseExpression()
    parameter

proc parseParameters(self: var Parser): seq[Parameter] =
    self.expect(TokenKind.LParen, "Expected '(' after the function name")
    var parameters: seq[Parameter] = @[]
    var seenDefault = false
    var keywordOnly = false
    var varargsSeen = false
    var kwargsSeen = false
    var names: seq[string] = @[]
    while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
        let parameter = self.parseParameter()
        if kwargsSeen:
            self.raiseErrorWithCurrentToken("'**kwargs' must be the last parameter")
        if parameter.isVarargs:
            if varargsSeen:
                self.raiseErrorWithCurrentToken("Duplicate '*args' parameter")
            varargsSeen = true
            keywordOnly = true
            if parameter.name.len > 0:
                if parameter.name in names:
                    self.raiseErrorWithCurrentToken("Duplicate parameter name '" &
                                                    parameter.name & "'")
                names.add(parameter.name)
                parameters.add(parameter)
        elif parameter.isKwargs:
            kwargsSeen = true
            if parameter.name in names:
                self.raiseErrorWithCurrentToken("Duplicate parameter name '" &
                                                parameter.name & "'")
            names.add(parameter.name)
            parameters.add(parameter)
        else:
            if parameter.name in names:
                self.raiseErrorWithCurrentToken("Duplicate parameter name '" &
                                                parameter.name & "'")
            if parameter.defaultValue != nil:
                seenDefault = true
            elif seenDefault and not keywordOnly:
                self.raiseErrorWithCurrentToken("Non-default parameter '" & parameter.name &
                                                "' follows a default parameter")
            if not keywordOnly and self.tok.kind == TokenKind.Div:
                self.raiseErrorWithCurrentToken(
                    "Positional-only parameters ('/') are not part of Thm")
            names.add(parameter.name)
            if keywordOnly:
                var keywordParameter = parameter
                keywordParameter.keywordOnly = true
                parameters.add(keywordParameter)
            else:
                parameters.add(parameter)
        if not self.match(TokenKind.Comma):
            break
    self.expect(TokenKind.RParen, "Expected ')' after parameters")
    parameters

proc parseFunctionNameAndSignature(self: var Parser):
        tuple[name: string, generics: seq[string], parameters: seq[Parameter],
              returnType: string, body: seq[Expr]] =
    discard self.match(TokenKind.Func)
    if self.tok.kind != TokenKind.Lambda:
        discard self.match(TokenKind.Function)
    if self.tok.kind == TokenKind.Identifier:
        result.name = self.parseName()
    if self.match(TokenKind.LBracket):
        if self.tok.kind != TokenKind.RBracket:
            result.generics.add(self.parseName("Expected generic parameter"))
            while self.match(TokenKind.Comma):
                result.generics.add(self.parseName("Expected generic parameter"))
        self.expect(TokenKind.RBracket, "Expected ']' after generic parameters")
    result.parameters = self.parseParameters()
    if self.match(TokenKind.Arrow):
        result.returnType = self.parseTypeExpression()
    elif self.match(TokenKind.Colon):
        result.returnType = self.parseTypeExpression()
    result.body = self.parseBlock()

proc parseFunctionExpression(self: var Parser, start: Token,
                             isAsync = false, decorators: seq[Expr] = @[]): Expr =
    let signature = self.parseFunctionNameAndSignature()
    var function = FunctionExpr(name: signature.name, parameters: signature.parameters,
                                returnType: signature.returnType,
                                generics: signature.generics, body: signature.body,
                                isAsync: isAsync, decorators: decorators)
    function.sourceLoc = self.locationOf(start)
    function

proc parseClassExpression(self: var Parser, start: Token,
                          decorators: seq[Expr] = @[]): Expr =
    self.expect(TokenKind.Class, "Expected 'class'")
    let name = self.parseName("Expected a class name")
    var generics: seq[string] = @[]
    if self.match(TokenKind.LBracket):
        if self.tok.kind != TokenKind.RBracket:
            generics.add(self.parseName("Expected generic parameter"))
            while self.match(TokenKind.Comma):
                generics.add(self.parseName("Expected generic parameter"))
        self.expect(TokenKind.RBracket, "Expected ']' after generic parameters")
    var bases: seq[Expr] = @[]
    if self.match(TokenKind.LParen):
        while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
            bases.add(self.parseOr())
            if not self.match(TokenKind.Comma):
                break
        self.expect(TokenKind.RParen, "Expected ')' after base classes")
    discard self.match(TokenKind.Do)
    self.expect(TokenKind.LBrace, "Expected '{' at the start of the class body")
    skipSeparators(self)
    var body: seq[Expr] = @[]
    while self.tok.kind != TokenKind.RBrace and self.tok.kind != TokenKind.Eof:
        if self.tok.kind == TokenKind.At:
            let classDecorators = self.parseDecorators()
            let functionStart = self.tok
            if self.tok.kind != TokenKind.Function:
                self.raiseErrorWithCurrentToken("A method decorator must precede 'func ...'")
            body.add(self.parseFunctionExpression(functionStart, false, classDecorators))
        elif self.tok.kind == TokenKind.Async:
            let asyncStart = self.tok
            self.advance()
            if self.tok.kind != TokenKind.Function:
                self.raiseErrorWithCurrentToken("Expected 'func' after 'async'")
            body.add(self.parseFunctionExpression(asyncStart, true))
        elif self.tok.kind == TokenKind.Function:
            body.add(self.parseFunctionExpression(self.tok))
        elif self.tok.kind == TokenKind.Class:
            body.add(self.parseClassExpression(self.tok))
        else:
            body.add(self.parseStatement())
        skipSeparators(self)
    self.expect(TokenKind.RBrace, "Expected '}' at the end of the class body")
    result = ClassExpr(name: name, generics: generics, bases: bases,
                       body: body, decorators: decorators)
    result.sourceLoc = self.locationOf(start)

# ---- expression operators ---------------------------------------------------

proc parseCallArguments(self: var Parser): tuple[list: seq[CallArgument],
                                                 positional: seq[Expr],
                                                 keywords: seq[tuple[name: string, value: Expr]]] =
    var seenKeyword = initTable[string, bool]()
    var seenStarStar = false
    skipSeparators(self)
    while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
        if self.tok.kind in {TokenKind.StarStar, TokenKind.Power}:
            self.advance()
            let value = self.parseExpression()
            result.list.add(CallArgument(kind: argStarStar, value: value))
            seenStarStar = true
        elif self.tok.kind in {TokenKind.Star, TokenKind.Mul}:
            self.advance()
            let value = self.parseExpression()
            result.list.add(CallArgument(kind: argStar, value: value))
            if seenKeyword.len > 0:
                self.raiseErrorWithCurrentToken(
                    "Starred argument cannot follow a keyword argument")
        elif self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Assign:
            let name = self.parseName()
            self.advance()
            if name in seenKeyword:
                self.raiseErrorWithCurrentToken("Duplicate keyword argument '" & name & "'")
            seenKeyword[name] = true
            let value = self.parseExpression()
            result.list.add(CallArgument(kind: argKeyword, name: name, value: value))
            result.keywords.add((name, value))
        else:
            ## a plain positional argument may follow `*args` (f(*xs, 10))
            if seenKeyword.len > 0 or seenStarStar:
                self.raiseErrorWithCurrentToken(
                    "Positional argument cannot follow a keyword argument")
            let value = self.parseExpression()
            result.list.add(CallArgument(kind: argPositional, value: value))
            result.positional.add(value)
        skipSeparators(self)
        if not self.match(TokenKind.Comma):
            break
        skipSeparators(self)

proc parseSubscriptSuffix(self: var Parser, target: Expr): Expr =
    ## After '[' has been consumed: index, slice `[a:b:c]`, or a tuple index.
    proc slicePart(self: var Parser): Expr =
        if self.tok.kind in {TokenKind.Colon, TokenKind.RBracket}:
            return nil
        self.parseOr()
    var first: Expr = nil
    if self.tok.kind != TokenKind.Colon:
        first = self.parseExpression()
    if self.tok.kind == TokenKind.Colon:
        self.advance()
        let stop = slicePart(self)
        var step: Expr = nil
        if self.match(TokenKind.Colon):
            step = slicePart(self)
        self.expect(TokenKind.RBracket, "Expected ']' at the end of the slice")
        return SliceExpr(objectExpr: target, start: first, stop: stop, step: step)
    if self.tok.kind == TokenKind.Comma:
        var elements: seq[Expr] = @[]
        if first != nil:
            elements.add(first)
        while self.match(TokenKind.Comma):
            if self.tok.kind == TokenKind.RBracket:
                break
            elements.add(self.parseExpression())
        self.expect(TokenKind.RBracket, "Expected ']' at the end of the index")
        return IndexExpr(objectExpr: target, index: TupleExpr(elements: elements))
    self.expect(TokenKind.RBracket, "Expected ']' at the end of the index")
    IndexExpr(objectExpr: target, index: first)

proc parsePrimary(self: var Parser): Expr =
    let start = self.tok
    var expression: Expr
    case self.tok.kind
    of TokenKind.Integer:
        let token = self.nextToken()
        var value: int
        try:
            if token.value.startsWith("0x"):
                value = parseHexInt(token.value[2 .. ^1])
            elif token.value.startsWith("0b"):
                value = parseBinInt(token.value[2 .. ^1])
            elif token.value.startsWith("0o"):
                value = parseOctInt(token.value[2 .. ^1])
            else:
                value = parseInt(token.value.replace("_", ""))
        except ValueError:
            self.raiseError("Integer literal out of range", token)
        expression = IntegerExpr(value: value)
    of TokenKind.Float:
        let token = self.nextToken()
        try:
            expression = FloatExpr(value: parseFloat(token.value))
        except ValueError:
            self.raiseError("Invalid float literal", token)
    of TokenKind.String:
        let token = self.nextToken()
        if "${" in token.value:
            expression = self.buildFString(token)
        else:
            expression = StringExpr(value: token.value)
    of TokenKind.RawString:
        expression = StringExpr(value: self.nextToken().value)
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
        expression = IdentifierExpr(name: self.nextToken().value)
    of TokenKind.Super:
        let token = self.nextToken()
        expression = IdentifierExpr(name: "super")
        discard token
    of TokenKind.Lambda:
        expression = self.parseLambdaExpression()
    of TokenKind.If:
        expression = self.parseIfExpression()
    of TokenKind.Await:
        self.advance()
        let value = self.parseUnary()
        let awaitExpr = AwaitExpr(value: value)
        awaitExpr.sourceLoc = self.locationOf(start)
        expression = awaitExpr
    of TokenKind.Yield:
        self.advance()
        var value: Expr = nil
        var isFrom = false
        if self.tok.kind == TokenKind.From:
            self.advance()
            isFrom = true
            value = self.parseExpression()
        elif self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon, TokenKind.RParen,
                                  TokenKind.RBracket, TokenKind.RBrace, TokenKind.Colon,
                                  TokenKind.Comma, TokenKind.Eof}:
            value = self.parseExpression()
        let yieldExpr = YieldExpr(value: value, isFrom: isFrom)
        yieldExpr.sourceLoc = self.locationOf(start)
        expression = yieldExpr
    of TokenKind.LParen:
        self.advance()
        skipSeparators(self)
        if self.tok.kind == TokenKind.RParen:
            self.advance()
            expression = TupleExpr(elements: @[])
        else:
            let first = self.parseExpression()
            skipSeparators(self)
            if self.tok.kind == TokenKind.For:
                let comprehension = ComprehensionExpr(self.parseComprehension(ckGenerator, first))
                self.expect(TokenKind.RParen,
                            "Expected ')' at the end of the generator expression")
                expression = comprehension
            elif self.tok.kind == TokenKind.Comma:
                var elements: seq[Expr] = @[first]
                while self.match(TokenKind.Comma):
                    skipSeparators(self)
                    if self.tok.kind == TokenKind.RParen:
                        break
                    elements.add(self.parseExpression())
                    skipSeparators(self)
                self.expect(TokenKind.RParen, "Expected ')'")
                expression = TupleExpr(elements: elements)
            else:
                self.expect(TokenKind.RParen, "Expected ')'")
                expression = first
    of TokenKind.LBracket:
        self.advance()
        skipSeparators(self)
        if self.tok.kind == TokenKind.RBracket:
            self.advance()
            expression = ListExpr(elements: @[])
        else:
            let first = self.parseExpression()
            if self.tok.kind == TokenKind.For:
                let comprehension = ComprehensionExpr(self.parseComprehension(ckList, first))
                skipSeparators(self)
                self.expect(TokenKind.RBracket, "Expected ']' at the end of the comprehension")
                expression = comprehension
            else:
                var elements: seq[Expr] = @[first]
                skipSeparators(self)
                while self.match(TokenKind.Comma):
                    skipSeparators(self)
                    if self.tok.kind == TokenKind.RBracket:
                        break
                    elements.add(self.parseExpression())
                    skipSeparators(self)
                self.expect(TokenKind.RBracket, "Expected ']' at the end of the list")
                expression = ListExpr(elements: elements)
    of TokenKind.LBrace:
        expression = self.parseBraceLiteral()
    else:
        self.raiseErrorWithCurrentToken("Unexpected " & $self.tok & " in an expression")
    expression.sourceLoc = self.locationOf(start)
    expression

proc buildFString(self: var Parser, token: Token): Expr =
    ## Splits `text ${expression} text` into literal and expression parts.
    let text = token.value
    var parts: seq[Expr] = @[]
    var index = 0
    while index < text.len:
        let open = text.find("${", index)
        if open < 0:
            if index < text.len:
                parts.add(StringExpr(value: text[index .. ^1]))
            break
        if open > index:
            parts.add(StringExpr(value: text[index ..< open]))
        var close = -1
        var depth = 0
        var cursor = open + 2
        while cursor < text.len:
            if text[cursor] == '{':
                inc depth
            elif text[cursor] == '}':
                if depth == 0:
                    close = cursor
                    break
                dec depth
            cursor.inc
        if close < 0:
            self.raiseError("Unterminated interpolation in string literal: missing '}'",
                            token)
        let expressionText = text[open + 2 ..< close].strip()
        if expressionText.len == 0:
            self.raiseError("Empty interpolation in string literal", token)
        var inner = newSourceParser(expressionText, "f-string")
        var parsed: Expr
        try:
            parsed = inner.parseExpression()
            if inner.currentKind() notin {TokenKind.Newline, TokenKind.Eof, TokenKind.Semicolon}:
                self.raiseError("Unexpected " & $inner.tok & " in interpolation", token)
        except NoStackError as error:
            raise newSyntaxError(self.filePath, "in interpolation: " & error.message,
                                 token.line, token.column, self.tokenSource(token))
        parts.add(parsed)
        index = close + 1
    let fstring = FStringExpr(parts: parts)
    fstring.sourceLoc = self.locationOf(token)
    fstring

proc parseBraceLiteral(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.LBrace, "Expected '{'")
    skipSeparators(self)
    if self.tok.kind == TokenKind.RBrace:
        self.advance()
        return DictExpr(keys: @[], values: @[])
    var firstKey: Expr
    var isDict = false
    var shorthandKey = false
    if self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Colon:
        firstKey = StringExpr(value: self.tok.value)
        shorthandKey = true
        self.advance()  # identifier
        self.advance()  # ':'
        isDict = true
    else:
        firstKey = self.parseExpression()
        if self.tok.kind == TokenKind.Colon:
            self.advance()  # ':'
            isDict = true
    if isDict:
        let value = self.parseExpression()
        skipSeparators(self)
        if self.tok.kind == TokenKind.For:
            ## dict comprehension `{k: v for x in xs}`: a bare identifier key
            ## is an expression here, not the `{key: value}` string shorthand
            if shorthandKey:
                firstKey = IdentifierExpr(name: StringExpr(firstKey).value)
            let comprehension = ComprehensionExpr(self.parseComprehension(ckDict, firstKey))
            comprehension.valueExpr = value
            self.expect(TokenKind.RBrace,
                        "Expected '}' at the end of the dictionary comprehension")
            return comprehension
        var keys: seq[Expr] = @[firstKey]
        var values: seq[Expr] = @[value]
        while self.match(TokenKind.Comma):
            skipSeparators(self)
            if self.tok.kind == TokenKind.RBrace:
                break
            if self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Colon:
                keys.add(StringExpr(value: self.tok.value))
                self.advance()  # identifier
                self.advance()  # ':'
            else:
                keys.add(self.parseExpression())
                self.expect(TokenKind.Colon, "Expected ':' in a dictionary entry")
            values.add(self.parseExpression())
            skipSeparators(self)
        self.expect(TokenKind.RBrace, "Expected '}' at the end of the dictionary")
        return DictExpr(keys: keys, values: values)
    if self.tok.kind == TokenKind.For:
        ## set comprehension `{x for x in xs}`
        let comprehension = ComprehensionExpr(self.parseComprehension(ckSet, firstKey))
        self.expect(TokenKind.RBrace, "Expected '}' at the end of the set comprehension")
        return comprehension
    var elements: seq[Expr] = @[firstKey]
    skipSeparators(self)
    while self.match(TokenKind.Comma):
        skipSeparators(self)
        if self.tok.kind == TokenKind.RBrace:
            break
        elements.add(self.parseExpression())
        skipSeparators(self)
    self.expect(TokenKind.RBrace, "Expected '}' at the end of the set")
    discard start
    SetExpr(elements: elements)

proc parseComprehension(self: var Parser, kind: ComprehensionKind,
        element: Expr): Expr =
    ## After the element expression: one or more `for target in iterable`
    ## clauses, each followed by zero or more `if condition` filters. A filter
    ## is stored as a clause with a nil iterable and a condition expression.
    var clauses: seq[ComprehensionClause] = @[]
    while self.tok.kind == TokenKind.For:
        self.advance()
        var clause = ComprehensionClause()
        if self.tok.kind == TokenKind.LBracket:
            self.advance()
            clause.targetExpr = self.parseTupleTarget(self.parseTarget(), TokenKind.RBracket)
            self.expect(TokenKind.In, "Expected 'in' in a comprehension")
        else:
            let first = self.parseTarget()
            if self.tok.kind == TokenKind.Comma:
                var elements: seq[Expr] = @[first]
                while self.match(TokenKind.Comma):
                    if self.tok.kind == TokenKind.In:
                        break
                    elements.add(self.parseTarget())
                clause.targetExpr = TargetExpr(elements: elements, kind: TokenKind.Comma)
            else:
                clause.targetExpr = first
                if first of IdentifierExpr:
                    clause.target = IdentifierExpr(first).name
            self.expect(TokenKind.In, "Expected 'in' in a comprehension")
        clause.iterable = self.parseOr()
        clauses.add(clause)
        while self.tok.kind == TokenKind.If:
            self.advance()
            let condition = self.parseOr()
            clauses.add(ComprehensionClause(condition: condition))
    ComprehensionExpr(kind: kind, elementExpr: element, clauses: clauses)

proc parsePostfix(self: var Parser): Expr =
    var expression = self.parsePrimary()
    while true:
        case self.tok.kind
        of TokenKind.LParen:
            self.advance()
            let arguments = self.parseCallArguments()
            self.expect(TokenKind.RParen, "Expected ')' after the arguments")
            let call = CallExpr(callee: expression, argumentList: arguments.list,
                                arguments: arguments.positional,
                                keywordArguments: arguments.keywords)
            call.sourceLoc = expression.sourceLoc
            expression = call
        of TokenKind.LBracket:
            self.advance()
            let subscript = self.parseSubscriptSuffix(expression)
            subscript.sourceLoc = expression.sourceLoc
            expression = subscript
        of TokenKind.Dot:
            self.advance()
            let attribute = AttributeExpr(objectExpr: expression,
                                          attribute: self.parseName("Expected an attribute name"))
            attribute.sourceLoc = expression.sourceLoc
            expression = attribute
        else:
            break
    expression

proc parsePower(self: var Parser): Expr =
    let left = self.parsePostfix()
    if self.tok.kind == TokenKind.Power:
        let operatorToken = self.nextToken()
        let right = self.parseUnary()
        let binary = BinaryExpr(left: left, right: right, opr: operatorToken)
        binary.sourceLoc = left.sourceLoc
        return binary
    left

proc parseUnary(self: var Parser): Expr =
    if self.tok.kind in {TokenKind.Add, TokenKind.Sub, TokenKind.BitwiseNot}:
        let operatorToken = self.nextToken()
        let operand = self.parseUnary()
        let unary = UnaryExpr(operand: operand, opr: operatorToken)
        unary.sourceLoc = self.locationOf(operatorToken)
        return unary
    self.parsePower()

proc binaryLevel(self: var Parser, kinds: openArray[TokenKind],
                 next: proc(self: var Parser): Expr {.nimcall.}): Expr =
    result = next(self)
    while self.tok.kind in kinds:
        let operatorToken = self.nextToken()
        let right = next(self)
        let binary = BinaryExpr(left: result, right: right, opr: operatorToken)
        binary.sourceLoc = result.sourceLoc
        result = binary

proc parseMultiplicative(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.Mul, TokenKind.Div, TokenKind.FloorDiv, TokenKind.Mod],
                parseUnary)

proc parseAdditive(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.Add, TokenKind.Sub], parseMultiplicative)

proc parseShift(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.ShiftLeft, TokenKind.ShiftRight], parseAdditive)

proc parseBitwiseAnd(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.BitwiseAnd], parseShift)

proc parseBitwiseXor(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.BitwiseXor], parseBitwiseAnd)

proc parseBitwiseOr(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.BitwiseOr], parseBitwiseXor)

proc parseComparison(self: var Parser): Expr =
    let first = self.parseBitwiseOr()
    var operands: seq[Expr] = @[first]
    var operators: seq[Token] = @[]
    while true:
        var operatorToken = self.tok
        case operatorToken.kind
        of TokenKind.EqEq, TokenKind.Neq, TokenKind.Lt, TokenKind.LtEq,
           TokenKind.Gt, TokenKind.GtEq, TokenKind.In:
            self.advance()
        of TokenKind.Not:
            self.advance()
            if self.tok.kind != TokenKind.In:
                self.raiseError("Expected 'in' after 'not' in a comparison", operatorToken)
            operatorToken = Token(kind: TokenKind.NotIn, value: "not in",
                                  line: operatorToken.line, column: operatorToken.column)
            self.advance()
        of TokenKind.Is:
            self.advance()
            if self.tok.kind == TokenKind.Not:
                operatorToken = Token(kind: TokenKind.IsNot, value: "is not",
                                      line: operatorToken.line, column: operatorToken.column)
                self.advance()
        else:
            break
        operands.add(self.parseBitwiseOr())
        operators.add(operatorToken)
    if operators.len == 0:
        return first
    if operators.len == 1:
        let binary = BinaryExpr(left: operands[0], right: operands[1], opr: operators[0])
        binary.sourceLoc = first.sourceLoc
        return binary
    let comparison = CompareExpr(operands: operands, operators: operators)
    comparison.sourceLoc = first.sourceLoc
    comparison

proc parseNot(self: var Parser): Expr =
    if self.tok.kind == TokenKind.Not:
        let operatorToken = self.nextToken()
        let operand = self.parseNot()
        let unary = UnaryExpr(operand: operand, opr: operatorToken)
        unary.sourceLoc = self.locationOf(operatorToken)
        return unary
    self.parseComparison()

proc parseAnd(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.And], parseNot)

proc parseOr(self: var Parser): Expr =
    binaryLevel(self, [TokenKind.Or], parseAnd)

proc parseExpression(self: var Parser): Expr =
    var expression: Expr
    if self.tok.kind == TokenKind.Lambda:
        expression = self.parseLambdaExpression()
    else:
        expression = self.parseOr()
        if self.tok.kind == TokenKind.If:
            self.advance()
            let condition = self.parseOr()
            self.expect(TokenKind.Else, "Expected 'else' in a conditional expression")
            let elseExpression = self.parseExpression()
            let ternary = TernaryExpr(thenExpr: expression, condition: condition,
                                      elseExpr: elseExpression)
            ternary.sourceLoc = expression.sourceLoc
            expression = ternary

    # assignment (right associative): target = value, target += value
    if self.tok.kind.isAssignmentKind():
        if expression of TupleExpr:
            let tupleExpr = TupleExpr(expression)
            var targets: seq[Expr] = @[]
            var rest: Expr = nil
            for element in tupleExpr.elements:
                if element of IdentifierExpr or element of AttributeExpr or
                   element of IndexExpr:
                    targets.add(element)
                else:
                    self.raiseError("Invalid assignment target", self.tokens[max(0, self.pos - 2)])
            let operatorToken = self.nextToken()
            if operatorToken.kind != TokenKind.Assign:
                self.raiseError("Augmented assignment needs a single target", operatorToken)
            let value = self.parseExpression()
            let targetExpr = TargetExpr(elements: targets, rest: rest, kind: TokenKind.Comma)
            targetExpr.sourceLoc = expression.sourceLoc
            let assignment = AssignmentExpr(name: "", value: value, operatorKind: operatorToken,
                                           target: targetExpr)
            assignment.sourceLoc = expression.sourceLoc
            return assignment
        if expression of IdentifierExpr or expression of AttributeExpr or
           expression of IndexExpr:
            let operatorToken = self.nextToken()
            let value = self.parseExpression()
            let name = if expression of IdentifierExpr: IdentifierExpr(expression).name else: ""
            let assignment = AssignmentExpr(name: name, value: value, operatorKind: operatorToken,
                                            target: expression)
            assignment.sourceLoc = expression.sourceLoc
            return assignment
        self.raiseError("Invalid assignment target", self.tokens[max(0, self.pos - 2)])
    expression

# ---- statements -------------------------------------------------------------

proc looksLikeTupleTarget(self: Parser): bool =
    ## True when the statement begins with `a, b, ... =` (a multi-target
    ## assignment) rather than with an expression.
    var index = self.pos - 1
    var depth = 0
    var sawComma = false
    while index >= 0 and index < self.tokens.len:
        let kind = self.tokens[index].kind
        if kind in {TokenKind.LParen, TokenKind.LBracket, TokenKind.LBrace}:
            inc depth
        elif kind in {TokenKind.RParen, TokenKind.RBracket, TokenKind.RBrace}:
            dec depth
            if depth < 0:
                return false
        elif kind == TokenKind.Comma:
            if depth == 0:
                sawComma = true
        elif kind == TokenKind.Assign:
            return sawComma and depth == 0
        elif kind in {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof}:
            return false
        inc index
    false

proc parseTupleAssignment(self: var Parser, start: Token): Expr =
    ## Parses `target, target, [*rest] = value` / `[t1, t2] = value`.
    var elements: seq[Expr] = @[]
    var rest: Expr = nil
    while true:
        if self.tok.kind == TokenKind.Star:
            self.advance()
            rest = self.parseTarget()
        else:
            elements.add(self.parseTarget())
        if not self.match(TokenKind.Comma):
            break
        if self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof,
                             TokenKind.RBrace}:
            self.raiseErrorWithCurrentToken("Expected another assignment target after ','")
    let pattern = TargetExpr(elements: elements, rest: rest, kind: TokenKind.Comma)
    pattern.sourceLoc = self.locationOf(start)
    let operatorToken = self.tok
    if operatorToken.kind != TokenKind.Assign:
        self.raiseErrorWithCurrentToken("Expected '=' after the assignment targets")
    self.advance()
    result = AssignmentExpr(name: "", value: self.parseExpression(),
                            operatorKind: operatorToken, target: pattern)

proc parseSwitchExpression(self: var Parser, start: Token): Expr =
    ## JavaScript-style switch:
    ##   switch (expr) { case v: ... break  default: ... }
    ## Case/default labels must be direct children of the switch body.
    self.expect(TokenKind.LParen, "Expected '(' after 'switch'")
    let controlling = self.parseExpression()
    self.expect(TokenKind.RParen, "Expected ')' after the switch expression")
    discard self.match(TokenKind.Do)
    self.expect(TokenKind.LBrace, "Expected '{' at the start of the switch body")
    var clauses: seq[SwitchClause] = @[]
    var seenDefault = false
    skipSeparators(self)
    while self.tok.kind != TokenKind.RBrace and self.tok.kind != TokenKind.Eof:
        if self.tok.kind == TokenKind.Case:
            self.advance()
            let caseValue = self.parseExpression()
            self.expect(TokenKind.Colon, "Expected ':' after the case value")
            clauses.add(SwitchClause(caseValue: caseValue, isDefault: false))
        elif self.tok.kind == TokenKind.Default:
            if seenDefault:
                self.raiseErrorWithCurrentToken("Duplicate 'default' clause in switch")
            seenDefault = true
            self.advance()
            self.expect(TokenKind.Colon, "Expected ':' after 'default'")
            clauses.add(SwitchClause(isDefault: true))
        elif self.tok.kind in {TokenKind.RBrace, TokenKind.Eof}:
            break
        else:
            if clauses.len == 0:
                self.raiseErrorWithCurrentToken(
                    "Expected 'case' or 'default' at the start of a switch body")
            if self.tok.kind == TokenKind.Do:
                let caseBody = self.parseBlock()
                for statement in caseBody:
                    clauses[^1].body.add(statement)
            else:
                let statementStart = self.tok
                let statement = self.parseStatement()
                clauses[^1].body.add(statement)
                if statement.sourceLoc.line == 0:
                    statement.sourceLoc = self.locationOf(statementStart)
        skipSeparators(self)
    self.expect(TokenKind.RBrace, "Expected '}' at the end of the switch body")
    let switchExpr = SwitchExpr(controllingExpr: controlling, clauses: clauses)
    switchExpr.sourceLoc = self.locationOf(start)
    switchExpr

proc parseNameList(self: var Parser, keyword: string): seq[string] =
    result = @[]
    while true:
        result.add(self.parseName("Expected a name after '" & keyword & "'"))
        if not self.match(TokenKind.Comma):
            break
    return result

proc parseSimpleStatement(self: var Parser): Expr =
    skipSeparators(self)
    let start = self.tok
    case start.kind
    of TokenKind.Return:
        self.advance()
        var value: Expr = nil
        if not self.atStatementEnd():
            value = self.parseExpression()
        result = ReturnExpr(value: value)
    of TokenKind.Break:
        self.advance()
        result = BreakExpr()
    of TokenKind.Continue:
        self.advance()
        result = ContinueExpr()
    of TokenKind.Pass:
        self.advance()
        result = PassExpr()
    of TokenKind.Raise:
        result = self.parseRaiseExpression()
    of TokenKind.If:
        result = self.parseIfExpression()
    of TokenKind.While:
        result = self.parseWhileExpression()
    of TokenKind.For:
        result = self.parseForExpression()
    of TokenKind.Try:
        result = self.parseTryExpression()
    of TokenKind.Class:
        result = self.parseClassExpression(start)
    of TokenKind.Import:
        result = self.parseImportExpression()
    of TokenKind.From:
        result = self.parseFromExpression()
    of TokenKind.Typedef:
        result = self.parseTypeDefExpression()
    of TokenKind.Global:
        self.advance()
        result = Expr(GlobalExpr(names: self.parseNameList("global")))
    of TokenKind.Nonlocal:
        self.advance()
        result = Expr(NonlocalExpr(names: self.parseNameList("nonlocal")))
    of TokenKind.Switch:
        self.advance()
        result = self.parseSwitchExpression(start)
    of TokenKind.Async:
        self.advance()
        if self.tok.kind == TokenKind.For:
            result = self.parseForExpression(true)
        else:
            self.expect(TokenKind.Function, "Expected 'func' or 'for' after 'async'")
            result = self.parseFunctionExpression(start, true)
    of TokenKind.Function:
        result = self.parseFunctionExpression(start)
    of TokenKind.LBracket:
        # `[a, b] = value`
        self.advance()
        if self.tok.kind == TokenKind.RBracket:
            self.raiseErrorWithCurrentToken("Empty assignment target")
        let pattern = self.parseTupleTarget(self.parseTarget(), TokenKind.RBracket)
        let operatorToken = self.tok
        if operatorToken.kind != TokenKind.Assign:
            self.raiseErrorWithCurrentToken("Expected '=' after the assignment target")
        self.advance()
        result = AssignmentExpr(name: "", value: self.parseExpression(),
                                operatorKind: operatorToken, target: pattern)
    of TokenKind.Identifier:
        if self.peekKind() == TokenKind.Colon:
            # typed declaration: name:type = value
            let nameToken = self.tok
            self.advance()
            self.advance()
            let typeName = self.parseTypeExpression()
            if self.tok.kind != TokenKind.Assign and not self.tok.kind.isAssignmentKind():
                self.raiseErrorWithCurrentToken("Expected '=' after the type annotation")
            let operatorToken = self.nextToken()
            let value = self.parseExpression()
            let target = IdentifierExpr(name: nameToken.value)
            target.sourceLoc = self.locationOf(nameToken)
            result = AssignmentExpr(name: nameToken.value, value: value,
                                    typeName: typeName, operatorKind: operatorToken,
                                    target: target)
        elif self.looksLikeTupleTarget():
            result = self.parseTupleAssignment(start)
        else:
            result = self.parseExpression()
    else:
        result = self.parseExpression()
    if result.sourceLoc.line == 0:
        result.sourceLoc = self.locationOf(start)

proc parseStatement(self: var Parser): Expr =
    skipSeparators(self)
    if self.tok.kind == TokenKind.At:
        let decorators = self.parseDecorators()
        let start = self.tok
        if self.tok.kind == TokenKind.Async:
            self.advance()
            self.expect(TokenKind.Function, "Expected 'func' after 'async'")
            return self.parseFunctionExpression(start, true, decorators)
        if self.tok.kind == TokenKind.Class:
            return self.parseClassExpression(start, decorators)
        if self.tok.kind != TokenKind.Function:
            self.raiseErrorWithCurrentToken("A decorator must precede a function or class declaration")
        return self.parseFunctionExpression(start, false, decorators)
    self.parseSimpleStatement()

proc parse*(self: var Parser): Programs =
    result = Programs(statements: @[])
    skipSeparators(self)
    while self.tok.kind != TokenKind.Eof:
        result.statements.add(self.parseStatement())
        if self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof,
                                TokenKind.RBrace}:
            self.raiseErrorWithCurrentToken("Expected a newline or ';' after the statement")
        skipSeparators(self)

        skipSeparators(self)
