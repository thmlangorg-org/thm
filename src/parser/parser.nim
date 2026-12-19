#
# Parser for Thm.
#
# Precedence (lowest to highest), Python-like:
#
#   function expressions         func(params) do { ... }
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
        recovering: bool
        diagnostics: seq[NoStackError]
        expressionDepth: int

const MaxExpressionDepth* = 100

proc skipSeparators(self: var Parser)
proc synchronize(self: var Parser, inBlock: bool)
proc parseExpression(self: var Parser): Expr
proc parseStatement(self: var Parser): Expr
proc parseBlock(self: var Parser): seq[Expr]
proc parseOr(self: var Parser): Expr
proc parsePrimary(self: var Parser): Expr
proc parseUnary(self: var Parser): Expr
proc parseTarget(self: var Parser): Expr
proc parseBracketTarget(self: var Parser): Expr
proc parseStarredTarget(self: var Parser, starToken: Token): Expr
proc parseSubscriptSuffix(self: var Parser, target: Expr): Expr
proc parseAnonymousFunctionExpression(self: var Parser): Expr
proc parseSimpleStatement(self: var Parser): Expr
proc parseTypeExpression(self: var Parser): string
proc parseComprehension(self: var Parser, kind: ComprehensionKind,
        element: Expr): Expr
proc buildFString(self: var Parser, token: Token): Expr
proc parseBraceLiteral(self: var Parser): Expr
proc parseCallArguments(self: var Parser): tuple[list: seq[CallArgument],
    positional: seq[Expr], keywords: seq[tuple[name: string, value: Expr]]]
proc parseParameter(self: var Parser): Parameter
proc validateParameters(self: var Parser, parsed: seq[Parameter],
    openMessage: string): seq[Parameter]

proc validStoreTarget(target: Expr): bool =
    ## Targets accepted by `=`, unpacking and `for`: `name`, `a.b`, `items[i]`,
    ## `items[a:b]` (slice assignment) and nested tuple/list patterns with at
    ## most one starred element per level.
    if target == nil: return false
    if target of IdentifierExpr or target of AttributeExpr or target of IndexExpr or
       target of SliceExpr:
        return true
    if target of TargetExpr:
        let pattern = TargetExpr(target)
        if pattern.rest != nil:
            if not validStoreTarget(pattern.rest): return false
            ## A starred target binds a list; only a plain name (or attribute /
            ## index) can receive it.  Parsed starred targets are RestTargetExpr.
            if pattern.rest of TargetExpr: return false
        for element in pattern.elements:
            if not validStoreTarget(element): return false
        return true
    false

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

proc enterExpression(self: var Parser) =
    ## Guards the recursive-descent expression parser against deeply nested
    ## input such as thousands of parentheses or unary operators.
    inc self.expressionDepth
    if self.expressionDepth > MaxExpressionDepth:
        dec self.expressionDepth
        raise newSyntaxError(self.filePath,
            "expression nesting is too deep (maximum " & $MaxExpressionDepth & ")",
            self.tok.line, self.tok.column, self.tokenSource(self.tok))
proc leaveExpression(self: var Parser) =
    if self.expressionDepth > 0: dec self.expressionDepth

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

proc synchronize(self: var Parser, inBlock: bool) =
    while self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon,
                                TokenKind.RBrace, TokenKind.Eof}:
        self.advance()
    if self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon}:
        self.advance()
    elif self.tok.kind == TokenKind.RBrace and not inBlock:
        self.advance()

# ---- blocks and statements --------------------------------------------------

proc diagnostics*(self: Parser): seq[NoStackError] =
    ## Errors collected by the most recent parse/parseRecovering call.
    self.diagnostics

proc parseBlock(self: var Parser): seq[Expr] =
    discard self.match(TokenKind.Do)
    discard self.expect(TokenKind.LBrace, "Expected '{' at the start of a block " &
                "(blocks are written `do { ... }`)")
    skipSeparators(self)
    result = @[]
    while self.tok.kind != TokenKind.RBrace and self.tok.kind != TokenKind.Eof:
        let start = self.tok
        try:
            let statement = self.parseStatement()
            if self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon,
                                    TokenKind.RBrace, TokenKind.Eof}:
                self.raiseErrorWithCurrentToken("Expected a newline or ';' after the statement")
            if statement.sourceLoc.line == 0:
                statement.sourceLoc = self.locationOf(start)
            result.add(statement)
        except NoStackError as error:
            if not self.recovering:
                raise
            self.diagnostics.add(error)
            self.synchronize(true)
            if self.tok.kind == TokenKind.Eof:
                break
        skipSeparators(self)
    if self.tok.kind == TokenKind.Eof and self.recovering:
        self.diagnostics.add(newSyntaxError(self.filePath,
            "Expected '}' at the end of a block", self.tok.line, self.tok.column,
            self.tokenSource(self.tok)))
        return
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

proc isAssignmentTargetKind(target: Expr): bool =
    ## Targets accepted by a plain `target = value` (or augmented assignment).
    ## Slices are included so `items[1:3] = [10, 20]` parses; the interpreter
    ## performs list slice assignment and rejects it for other types.
    target of IdentifierExpr or target of AttributeExpr or target of IndexExpr or
        target of SliceExpr

proc parseTarget(self: var Parser): Expr =
    ## An assignment/for target: `name`, `a.b`, `items[i]`, `data[1:3]`.
    ## A bracketed `[a, b]` here starts a nested list pattern.
    if self.tok.kind == TokenKind.LBracket:
        self.advance()
        return self.parseBracketTarget()
    if self.tok.kind == TokenKind.LParen:
        self.advance()
        if self.tok.kind == TokenKind.RParen:
            self.raiseErrorWithCurrentToken("Empty unpacking target")
        let first = self.parseTarget()
        if self.match(TokenKind.Comma):
            var elements = @[first]
            var rest: Expr = nil
            while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
                if self.tok.kind == TokenKind.Star:
                    let starToken = self.tok
                    self.advance()
                    if rest != nil:
                        self.raiseErrorWithCurrentToken(
                            "Only one starred target is allowed per unpacking level")
                    rest = self.parseStarredTarget(starToken)
                else:
                    elements.add(self.parseTarget())
                if not self.match(TokenKind.Comma):
                    break
            self.expect(TokenKind.RParen, "Expected ')' in assignment target")
            return TargetExpr(elements: elements, rest: rest, kind: TokenKind.Comma)
        self.expect(TokenKind.RParen, "Expected ')' in assignment target")
        return first
    let startToken = self.tok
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
    if not isAssignmentTargetKind(target):
        self.raiseError("Invalid assignment target", startToken)
    target

proc parseStarredTarget(self: var Parser, starToken: Token): Expr =
    ## After the `*` of a pattern: `*rest`, `*obj.attr`, `*items[0]`.
    ## A nested tuple/list is not allowed directly after `*`.
    let inner = self.parseTarget()
    let rest = RestTargetExpr(target: inner)
    rest.sourceLoc = self.locationOf(starToken)
    rest

proc parseBracketTarget(self: var Parser): Expr =
    ## After `[` has been consumed: `[a, b]`, `[*rest, x]`, `[a, [b, c]]`.
    var elements: seq[Expr] = @[]
    var rest: Expr = nil
    if self.tok.kind == TokenKind.RBracket:
        self.raiseErrorWithCurrentToken("Empty unpacking target")
    while true:
        if self.tok.kind == TokenKind.Star:
            let starToken = self.tok
            self.advance()
            if rest != nil:
                self.raiseErrorWithCurrentToken(
                    "Only one starred target is allowed per unpacking level")
            rest = self.parseStarredTarget(starToken)
        else:
            elements.add(self.parseTarget())
        if not self.match(TokenKind.Comma):
            break
        if self.tok.kind == TokenKind.RBracket:
            break
    self.expect(TokenKind.RBracket, "Expected closing bracket in assignment target")
    TargetExpr(elements: elements, rest: rest, kind: TokenKind.LBracket)

proc parseForTarget(self: var Parser, keyword: string): Expr =
    ## `for` target: a name, `a.b`, `items[i]`, `items[a:b]`, `a, b`, `[a, b]`.
    if self.tok.kind == TokenKind.LBracket:
        self.advance()
        return self.parseBracketTarget()
    let first = self.parseTarget()
    if self.tok.kind != TokenKind.Comma:
        return first
    var elements: seq[Expr] = @[first]
    while self.match(TokenKind.Comma):
        if self.tok.kind == TokenKind.In:
            break
        elements.add(self.parseTarget())
    TargetExpr(elements: elements, kind: TokenKind.Comma)

proc parseForExpression(self: var Parser, isAsync = false): Expr =
    let start = self.tok
    self.expect(TokenKind.For, "Expected 'for'")
    let targetExpr = self.parseForTarget("for")
    self.expect(TokenKind.In, "Expected 'in' in for statement")
    ## The attribute name is only the fast path for `for name in ...`;
    ## attribute, index, slice and unpacking targets keep their full AST.
    var target = ""
    if targetExpr of IdentifierExpr:
        target = IdentifierExpr(targetExpr).name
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
    let parenthesized = self.match(TokenKind.LParen)
    while self.tok.kind != TokenKind.Eof and
          (not parenthesized or self.tok.kind != TokenKind.RParen):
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
        # A trailing comma is useful in parenthesized import lists.
        if parenthesized and self.tok.kind == TokenKind.RParen:
            break
        if not parenthesized and self.tok.kind == TokenKind.Newline:
            self.raiseErrorWithCurrentToken("Expected imported name after ','")
    if parenthesized:
        self.expect(TokenKind.RParen, "Expected ')' after imported names")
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
    ## The type parser consumes the whole union: `typedef X = int | none`.
    result = TypeDefExpr(name: name, unionTypes: @[self.parseTypeExpression()])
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
                    let parsed = self.parseCallArguments()
                    self.expect(TokenKind.RParen, "Expected ')' in decorator arguments")
                    let call = CallExpr(callee: decorator, argumentList: parsed.list,
                                        arguments: parsed.positional,
                                        keywordArguments: parsed.keywords)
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

proc escapeLiteral(text: string): string =
    ## Canonical quoted form of a string literal used inside a type expression.
    result = "\""
    for c in text:
        case c
        of '\n': result.add("\\n")
        of '\t': result.add("\\t")
        of '\r': result.add("\\r")
        of '\\': result.add("\\\\")
        of '"': result.add("\\\"")
        else: result.add(c)
    result.add('"')

proc skipBalancedBraces(self: var Parser) =
    ## Skips a `{ ... }` block (nested braces included) without parsing it.
    if self.tok.kind != TokenKind.LBrace: return
    var depth = 0
    while self.tok.kind != TokenKind.Eof:
        if self.tok.kind == TokenKind.LBrace: inc depth
        elif self.tok.kind == TokenKind.RBrace:
            dec depth
            if depth == 0:
                self.advance()
                return
        self.advance()

proc parseTypeExpression(self: var Parser): string =
    ## Type annotations are kept as (normalized) text: `int`, `str | none`,
    ## `list[int | str]`, `dict[str, list[int | none]]`, `Optional[int]`.
    ## Grammar:  type   := union
    ##           union  := atom ('|' atom)*
    ##           atom   := NAME | 'none' | NAME '[' union (',' union)* ']'
    ##                   | '(' union (',' union)* [','] ')'
    ##                   | '{' [field (',' field)*] '}'      (object type)
    ##                   | '[' [union (',' union)*] ']'      (literal list)
    ##                   | STRING | NUMBER | 'true' | 'false' | 'none'
    ##                   | 'func' '(' params ')' [':' union] 'do' '{...}'
    ##           field  := NAME ':' union | STRING ':' union
    ##
    ## Union alternatives are joined without spaces and a generic argument is
    ## itself a full union, so `dict[str, int | none]` splits at runtime only
    ## at the top-level `|`.
    proc parseUnion(self: var Parser): string
    proc parseLiteral(self: var Parser): string =
        ## A literal value used as a type (e.g. `"red"` in a union).
        case self.tok.kind
        of TokenKind.String, TokenKind.RawString:
            let value = self.tok.value
            self.advance()
            return escapeLiteral(value)
        of TokenKind.Integer:
            let value = self.tok.value
            self.advance()
            return value
        of TokenKind.Float:
            let value = self.tok.value
            self.advance()
            return value
        of TokenKind.Sub:
            self.advance()
            let value = "-" & self.tok.value
            self.advance()
            return value
        of TokenKind.True:
            self.advance()
            return "true"
        of TokenKind.False:
            self.advance()
            return "false"
        of TokenKind.None:
            self.advance()
            return "none"
        else:
            self.raiseErrorWithCurrentToken("Expected a literal value in type")
    proc parseAtom(self: var Parser): string =
        if self.tok.kind == TokenKind.LParen:
            self.advance()
            var items: seq[string] = @[]
            if self.tok.kind != TokenKind.RParen:
                while true:
                    items.add(self.parseUnion())
                    if not self.match(TokenKind.Comma): break
                    if self.tok.kind == TokenKind.RParen: break
            self.expect(TokenKind.RParen, "Expected ')' in type")
            if items.len == 1:
                ## Parentheses only group a type: `(int | str)` -> `int|str`.
                return items[0]
            return "(" & items.join(", ") & ")"
        if self.tok.kind == TokenKind.LBrace:
            ## Object type: `{name:str, age:int}`.
            self.advance()
            var fields: seq[string] = @[]
            if self.tok.kind != TokenKind.RBrace:
                while true:
                    var fieldName = ""
                    if self.tok.kind in {TokenKind.String, TokenKind.RawString}:
                        fieldName = escapeLiteral(self.tok.value)
                        self.advance()
                    elif self.tok.kind == TokenKind.Identifier:
                        fieldName = self.parseName()
                    else:
                        self.raiseErrorWithCurrentToken("Expected a field name in object type")
                    self.expect(TokenKind.Colon, "Expected ':' after object type field '" & fieldName & "'")
                    let fieldType = self.parseUnion()
                    fields.add(fieldName & ":" & fieldType)
                    if not self.match(TokenKind.Comma): break
                    if self.tok.kind == TokenKind.RBrace: break
            self.expect(TokenKind.RBrace, "Expected '}' in object type")
            return "{" & fields.join(", ") & "}"
        if self.tok.kind == TokenKind.LBracket:
            ## Literal list type: `["sobuj", "masum"]`.
            self.advance()
            var items: seq[string] = @[]
            if self.tok.kind != TokenKind.RBracket:
                while true:
                    items.add(self.parseUnion())
                    if not self.match(TokenKind.Comma): break
                    if self.tok.kind == TokenKind.RBracket: break
            self.expect(TokenKind.RBracket, "Expected ']' in list type")
            return "[" & items.join(",") & "]"
        if self.tok.kind in {TokenKind.String, TokenKind.RawString, TokenKind.Integer,
                             TokenKind.Float, TokenKind.True, TokenKind.False, TokenKind.Sub}:
            return self.parseLiteral()
        if self.tok.kind in {TokenKind.Function, TokenKind.Func} and
                self.peekKind() == TokenKind.LParen:
            ## Function type: `func(a:int, b:str):int do{}`.
            self.advance()
            var parameters: seq[string] = @[]
            self.expect(TokenKind.LParen, "Expected '(' in function type")
            if self.tok.kind != TokenKind.RParen:
                while true:
                    var parameterName = ""
                    if self.tok.kind == TokenKind.Identifier:
                        parameterName = self.parseName()
                    elif self.tok.kind in {TokenKind.Star, TokenKind.Mul, TokenKind.StarStar}:
                        parameterName = "*"
                        self.advance()
                        if self.tok.kind == TokenKind.Identifier:
                            parameterName = "*" & self.parseName()
                    if self.match(TokenKind.Colon):
                        parameterName &= ":" & self.parseUnion()
                    parameters.add(parameterName)
                    if self.match(TokenKind.Assign):
                        discard self.parseExpression()
                    if not self.match(TokenKind.Comma): break
                    if self.tok.kind == TokenKind.RParen: break
            self.expect(TokenKind.RParen, "Expected ')' in function type")
            var signature = "func(" & parameters.join(", ") & ")"
            if self.match(TokenKind.Colon):
                signature &= ":" & self.parseUnion()
            if self.match(TokenKind.Do):
                self.skipBalancedBraces()
            return signature
        var name = ""
        if self.tok.kind == TokenKind.None:
            self.advance()
            name = "none"
        elif self.tok.kind == TokenKind.Identifier:
            name = self.parseName()
        else:
            self.raiseErrorWithCurrentToken("Expected a type name")
        result = name
        if self.match(TokenKind.LBracket):
            var parameters: seq[string] = @[]
            if self.tok.kind != TokenKind.RBracket:
                while true:
                    parameters.add(self.parseUnion())
                    if not self.match(TokenKind.Comma): break
                    if self.tok.kind == TokenKind.RBracket: break
            self.expect(TokenKind.RBracket, "Expected ']' in type")
            result = name & "[" & parameters.join(", ") & "]"
    proc parseUnion(self: var Parser): string =
        var alternatives: seq[string] = @[self.parseAtom()]
        while self.match(TokenKind.BitwiseOr):
            alternatives.add(self.parseAtom())
        alternatives.join("|")
    parseUnion(self)

proc parseParameter(self: var Parser): Parameter =
    ## One parameter of a function:
    ##   name [: type] [= default] | `*` (bare separator) | `*name [: type]`
    ##   | `**name [: type]`
    if self.tok.kind in {TokenKind.Star, TokenKind.Mul}:
        self.advance()
        var varargs = Parameter(isVarargs: true)
        if self.tok.kind in {TokenKind.Comma, TokenKind.RParen, TokenKind.Colon,
                             TokenKind.Eof}:
            ## bare `*`: keyword-only separator.  It carries no name and is not
            ## added to the parameter list, so it never collides with `*args`.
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
        if self.tok.kind in {TokenKind.Comma, TokenKind.RParen, TokenKind.Colon,
                             TokenKind.Eof}:
            self.raiseErrorWithCurrentToken("Expected a default value after '='")
        parameter.defaultValue = self.parseExpression()
    parameter

proc validateParameters(self: var Parser, parsed: seq[Parameter],
                        openMessage: string): seq[Parameter] =
    ## THM parameter rules:  positional parameters (with optional defaults)
    ## come first; a default makes every following positional parameter default
    ## as well; then at most one `*args` or one bare `*` keyword-only
    ## separator; then keyword-only parameters (defaults optional); then at
    ## most one `**kwargs`, which must be last.  Names must be unique across
    ## all forms.  Positional-only `/` is not part of THM.
    result = @[]
    var names: seq[string] = @[]
    var seenDefault = false
    var keywordOnly = false
    var varargsSeen = false
    var separatorSeen = false
    var kwargsSeen = false
    var quoted: seq[Parameter] = @[]
    for parameter in parsed:
        quoted.add(parameter)
        if kwargsSeen:
            self.raiseErrorWithCurrentToken("Parameter after '**kwargs': '**kwargs' must be the last parameter")
        if parameter.isVarargs:
            if varargsSeen:
                self.raiseErrorWithCurrentToken("Duplicate variadic parameter: '*args' may appear only once")
            if separatorSeen:
                self.raiseErrorWithCurrentToken("Bare '*' keyword-only separator must come before '*args'")
            if parameter.name.len == 0:
                separatorSeen = true
            else:
                varargsSeen = true
                if parameter.name in names:
                    self.raiseErrorWithCurrentToken("Duplicate parameter name '" &
                                                    parameter.name & "'")
                names.add(parameter.name)
                result.add(parameter)
            keywordOnly = true
        elif parameter.isKwargs:
            if parameter.name in names:
                self.raiseErrorWithCurrentToken("Duplicate parameter name '" &
                                                parameter.name & "'")
            kwargsSeen = true
            names.add(parameter.name)
            result.add(parameter)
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
            if keywordOnly and not parameter.keywordOnly:
                var keywordParameter = parameter
                keywordParameter.keywordOnly = true
                result.add(keywordParameter)
            else:
                result.add(parameter)
    if separatorSeen:
        ## A bare `*` directly before `**kwargs`, `)` or end of input is not a
        ## separator: there is no keyword-only parameter for it to introduce.
        var hasKeywordOnly = false
        for index in 0 ..< quoted.len:
            let item = quoted[index]
            if item.isVarargs and item.name.len == 0:
                hasKeywordOnly = index + 1 < quoted.len and
                    not (quoted[index + 1].isKwargs or
                         (quoted[index + 1].isVarargs and quoted[index + 1].name.len == 0))
                break
        if not hasKeywordOnly:
            self.raiseErrorWithCurrentToken("Bare '*' must be followed by keyword-only parameters")
    discard openMessage

proc parseParameters(self: var Parser): seq[Parameter] =
    self.expect(TokenKind.LParen, "Expected '(' after the function name")
    var parsed: seq[Parameter] = @[]
    skipSeparators(self)
    while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
        parsed.add(self.parseParameter())
        skipSeparators(self)
        if not self.match(TokenKind.Comma):
            break
        skipSeparators(self)
        if self.tok.kind == TokenKind.RParen:
            break
    result = self.validateParameters(parsed, "Expected ')' after parameters")
    self.expect(TokenKind.RParen, "Expected ')' after parameters")

proc parseFunctionNameAndSignature(self: var Parser):
        tuple[name: string, generics: seq[string], parameters: seq[Parameter],
              returnType: string, body: seq[Expr]] =
    discard self.match(TokenKind.Function)
    if self.tok.kind == TokenKind.Identifier:
        result.name = self.parseName()
    else:
        self.raiseErrorWithCurrentToken("Expected a function name after 'func'")
    if self.match(TokenKind.LBracket):
        if self.tok.kind != TokenKind.RBracket:
            result.generics.add(self.parseName("Expected generic parameter"))
            while self.match(TokenKind.Comma):
                result.generics.add(self.parseName("Expected generic parameter"))
        self.expect(TokenKind.RBracket, "Expected ']' after generic parameters")
    if self.tok.kind != TokenKind.LParen:
        self.raiseErrorWithCurrentToken("Expected '(' after the function name")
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

proc parseAnonymousFunctionExpression(self: var Parser): Expr =
    let start = self.tok
    self.expect(TokenKind.Function, "Expected 'func'")
    if self.tok.kind != TokenKind.LParen:
        self.raiseErrorWithCurrentToken(
            "An anonymous function expression must use 'func(parameters) do { ... }'")
    let parameters = self.parseParameters()
    var returnType = ""
    if self.match(TokenKind.Arrow) or self.match(TokenKind.Colon):
        returnType = self.parseTypeExpression()
    let body = self.parseBlock()
    result = FunctionExpr(name: "", parameters: parameters, returnType: returnType,
                          body: body)
    result.sourceLoc = self.locationOf(start)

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
            if self.tok.kind == TokenKind.Async:
                self.advance()
                if self.tok.kind != TokenKind.Function:
                    self.raiseErrorWithCurrentToken("Expected 'func' after 'async'")
                body.add(self.parseFunctionExpression(functionStart, true, classDecorators))
            elif self.tok.kind == TokenKind.Function:
                body.add(self.parseFunctionExpression(functionStart, false, classDecorators))
            elif self.tok.kind == TokenKind.Class:
                body.add(self.parseClassExpression(functionStart, classDecorators))
            else:
                self.raiseErrorWithCurrentToken("A decorator must precede a function or class declaration")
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
    ## Shared by calls and decorator arguments: positional, `name=value`,
    ## `*iterable` and `**mapping` in source order.  Sources may be separated
    ## by newlines inside the parentheses.  Expansion order is decided at run
    ## time, so `f(1, *args, key=2, **kwargs)` is valid; only structural errors
    ## (a plain positional after `name=value` or `**mapping`, a duplicate
    ## keyword, `*` after a keyword) are rejected here.
    var seenKeyword = initTable[string, bool]()
    var seenStarStar = false
    skipSeparators(self)
    while self.tok.kind != TokenKind.RParen and self.tok.kind != TokenKind.Eof:
        if self.tok.kind in {TokenKind.StarStar, TokenKind.Power}:
            self.advance()
            if self.tok.kind in {TokenKind.Comma, TokenKind.RParen, TokenKind.Eof}:
                self.raiseErrorWithCurrentToken("Expected an expression after '**'")
            let value = self.parseExpression()
            result.list.add(CallArgument(kind: argStarStar, value: value))
            seenStarStar = true
        elif self.tok.kind in {TokenKind.Star, TokenKind.Mul}:
            self.advance()
            if self.tok.kind in {TokenKind.Comma, TokenKind.RParen, TokenKind.Eof}:
                self.raiseErrorWithCurrentToken("Expected an expression after '*'")
            let value = self.parseExpression()
            if seenKeyword.len > 0:
                self.raiseErrorWithCurrentToken(
                    "Starred argument cannot follow a keyword argument")
            result.list.add(CallArgument(kind: argStar, value: value))
        elif self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Assign:
            let nameToken = self.tok
            let name = self.parseName()
            self.advance()
            if name in seenKeyword:
                self.raiseError("Duplicate keyword argument '" & name & "'", nameToken)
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
    if self.tok.kind == TokenKind.RBracket:
        ## `value[]` is never valid: an index or a slice is required.
        self.raiseErrorWithCurrentToken("Expected an index or slice expression")
    if self.tok.kind != TokenKind.Colon:
        first = self.parseExpression()
    if self.tok.kind == TokenKind.Colon:
        self.advance()
        let stop = slicePart(self)
        var step: Expr = nil
        if self.match(TokenKind.Colon):
            step = slicePart(self)
        if self.tok.kind == TokenKind.Colon:
            self.raiseErrorWithCurrentToken("Too many ':' in slice expression")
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
    of TokenKind.Function:
        expression = self.parseAnonymousFunctionExpression()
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
            if self.tok.kind == TokenKind.Async:
                self.raiseErrorWithCurrentToken("Async comprehensions are not supported")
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
            if self.tok.kind == TokenKind.Async:
                self.raiseErrorWithCurrentToken("Async comprehensions are not supported")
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

proc leadingWhitespace(text: string): int =
    while result < text.len and text[result] in {' ', '\t'}:
        inc result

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
        var quote = '\0'
        var quoteWidth = 0
        var escaped = false
        var inComment = false
        ## Scans the interpolation expression: braces inside nested string
        ## literals (`"}"`, `'}'`, `` `}` ``), inside nested `${...}` of a
        ## nested f-string, and after `#` comments do not close the `{`.
        ## Nested strings follow the lexer's rules: `\` escapes and
        ## doubled quotes (`""`) inside `'...'`/`"..."`; backticks are raw
        ## and have no escapes; triple-quoted forms (including `'''`) may span
        ## lines.  The interpolation itself may contain comments and newlines.
        while cursor < text.len:
            let ch = text[cursor]
            if inComment:
                if ch == '\n': inComment = false
            elif quote != '\0':
                if escaped:
                    escaped = false
                elif quote != '`' and ch == '\\':
                    escaped = true
                elif quoteWidth == 3 and ch == quote and cursor + 2 < text.len and
                     text[cursor + 1] == quote and text[cursor + 2] == quote:
                    quote = '\0'
                    cursor += 2
                elif quoteWidth == 1 and ch == quote:
                    if cursor + 1 < text.len and text[cursor + 1] == quote and
                       quote != '`':
                        ## `""`/`''` inside a single-quoted string is an escaped quote.
                        cursor += 1
                    else:
                        quote = '\0'
            elif ch == '#' :
                inComment = true
            elif ch in {'"', '\'', '`'}:
                quote = ch
                quoteWidth = if ch != '`' and cursor + 2 < text.len and
                    text[cursor + 1] == ch and text[cursor + 2] == ch: 3 else: 1
                if quoteWidth == 3: cursor += 2
            elif ch == '{':
                inc depth
            elif ch == '}':
                if depth == 0:
                    close = cursor
                    break
                dec depth
            cursor.inc
        if close < 0:
            self.raiseError("Unterminated interpolation in string literal: missing '}'",
                            token)
        let rawExpression = text[open + 2 ..< close]
        let expressionText = rawExpression.strip()
        if expressionText.len == 0:
            self.raiseError("Empty interpolation in string literal", token)
        var inner = newSourceParser(expressionText, "f-string")
        var parsed: Expr
        try:
            parsed = inner.parseExpression()
            if inner.currentKind() notin {TokenKind.Newline, TokenKind.Eof, TokenKind.Semicolon}:
                self.raiseError("Unexpected " & $inner.tok & " in interpolation", token)
        except NoStackError as error:
            ## Report the position of the failing token inside the source line
            ## when the interpolation stays on the opening token's line.
            var column = token.column
            var line = token.line
            let newlineOffset = rawExpression.find('\n')
            if error.line > 1 and newlineOffset >= 0:
                line = token.line + error.line - 1
                column = error.column
            else:
                column = token.column + open + 2 + leadingWhitespace(rawExpression) +
                    error.column - 1
            raise newSyntaxError(self.filePath, "in interpolation: " & error.message,
                                 line, column, self.tokenSource(token))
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
    var firstValue: Expr = nil
    var isDict = false
    var shorthandKey = false
    if self.tok.kind == TokenKind.StarStar:
        self.advance()
        firstValue = self.parseExpression()
        isDict = true
    elif self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Colon:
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
        let value = if firstValue != nil: firstValue else: self.parseExpression()
        skipSeparators(self)
        if self.tok.kind == TokenKind.Async:
            self.raiseErrorWithCurrentToken("Async comprehensions are not supported")
        if self.tok.kind == TokenKind.For:
            if firstKey == nil:
                self.raiseErrorWithCurrentToken("Dictionary unpacking cannot start a comprehension")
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
            if self.tok.kind == TokenKind.StarStar:
                self.advance()
                keys.add(nil)
                values.add(self.parseExpression())
            elif self.tok.kind == TokenKind.Identifier and self.peekKind() == TokenKind.Colon:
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
    if self.tok.kind == TokenKind.Async:
        self.raiseErrorWithCurrentToken("Async comprehensions are not supported")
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
        clause.targetExpr = self.parseForTarget("comprehension")
        self.expect(TokenKind.In, "Expected 'in' in a comprehension")
        if clause.targetExpr != nil and clause.targetExpr of IdentifierExpr:
            clause.target = IdentifierExpr(clause.targetExpr).name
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
    self.enterExpression()
    defer: self.leaveExpression()
    var expression: Expr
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
            ## `(a, b) = value` reaches here because parentheses are parsed as
            ## a tuple expression.  Each element is a plain target; nested
            ## patterns must be written with brackets (`[a, [b, c]] = ...`).
            let tupleExpr = TupleExpr(expression)
            if tupleExpr.elements.len == 0:
                self.raiseError("Invalid assignment target", self.tokens[max(0, self.pos - 2)])
            var targets: seq[Expr] = @[]
            var rest: Expr = nil
            for element in tupleExpr.elements:
                if isAssignmentTargetKind(element):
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
        if isAssignmentTargetKind(expression):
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
            if rest != nil:
                self.raiseErrorWithCurrentToken("Only one starred target is allowed per unpacking level")
            let starToken = self.tok
            self.advance()
            rest = self.parseStarredTarget(starToken)
        else:
            elements.add(self.parseTarget())
        if not self.match(TokenKind.Comma):
            break
        if self.tok.kind in {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof,
                             TokenKind.RBrace, TokenKind.Assign}:
            self.raiseErrorWithCurrentToken("Expected another assignment target after ','")
    let pattern = TargetExpr(elements: elements, rest: rest, kind: TokenKind.Comma)
    if elements.len == 0:
        self.raiseErrorWithCurrentToken("Unpacking needs at least one non-starred target")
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

proc bracketAssignmentAhead(self: Parser): bool =
    var index = self.pos - 1
    if index < 0:
        index = 0
    var depth = 0
    while index < self.tokens.len:
        let kind = self.tokens[index].kind
        if kind == TokenKind.LBracket:
            inc depth
        elif kind == TokenKind.RBracket:
            dec depth
            if depth == 0:
                inc index
                return index < self.tokens.len and
                    self.tokens[index].kind.isAssignmentKind()
        elif depth == 0:
            break
        inc index
    false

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
        if bracketAssignmentAhead(self):
            # `[a, b] = value`
            self.advance()
            if self.tok.kind == TokenKind.RBracket:
                self.raiseErrorWithCurrentToken("Empty assignment target")
            let pattern = self.parseBracketTarget()
            let operatorToken = self.tok
            if operatorToken.kind != TokenKind.Assign:
                self.raiseErrorWithCurrentToken("Expected '=' after the assignment target")
            self.advance()
            result = AssignmentExpr(name: "", value: self.parseExpression(),
                                    operatorKind: operatorToken, target: pattern)
        else:
            result = self.parseExpression()
    of TokenKind.Identifier:
        if start.value == "type" and self.peekKind() == TokenKind.Identifier and
                self.peekKind(1) == TokenKind.Assign:
            ## `type Label = str` is an alias of `typedef Label = str`.
            self.advance()
            let name = self.parseName("Expected a type name")
            self.expect(TokenKind.Assign, "Expected '=' in a type alias")
            result = TypeDefExpr(name: name, unionTypes: @[self.parseTypeExpression()])
            result.sourceLoc = self.locationOf(start)
        elif self.peekKind() == TokenKind.Colon:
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
    ## Parses the whole token stream.  Stops at the first syntax error (raised
    ## as NoStackError); use `parseRecovering` to collect every error.
    self.diagnostics = @[]
    result = Programs(statements: @[])
    skipSeparators(self)
    while self.tok.kind != TokenKind.Eof:
        try:
            let statement = self.parseStatement()
            if self.tok.kind notin {TokenKind.Newline, TokenKind.Semicolon, TokenKind.Eof,
                                    TokenKind.RBrace}:
                self.raiseErrorWithCurrentToken("Expected a newline or ';' after the statement")
            result.statements.add(statement)
        except NoStackError as error:
            if not self.recovering:
                raise
            self.diagnostics.add(error)
            self.synchronize(false)
            continue
        skipSeparators(self)

proc parseRecovering*(self: var Parser): tuple[programs: Programs,
                                                  errors: seq[NoStackError]] =
    ## Parses the whole token stream, collecting every syntax error.
    ## Recovery skips to the end of the malformed statement (newline, ';' or
    ## a closing brace at the outermost level) and resumes there, so later
    ## independent errors are still reported with their own line and column.
    ## Statements that parsed before or after an error are kept in `programs`;
    ## a malformed statement never produces a partial AST node.
    self.recovering = true
    self.diagnostics = @[]
    try:
        result.programs = self.parse()
        result.errors = self.diagnostics
    finally:
        self.recovering = false
