import unittest

import ../src/parser/lexer
import ../src/parser/parser

from ../src/parser/ast import Expr, FStringExpr, StringExpr, IntegerExpr, BinaryExpr,
    AssignmentExpr, IdentifierExpr, CallExpr, TryExpr, RaiseExpr, ExceptClause,
    PassExpr, SourceLocation, Visitor, Value, ValueKind, accept, intValue
from ../src/parser/token import Token, TokenKind
from ../src/interpreter/interp import newInterpreter, interpret

type
    TestVisitor* = ref object of Visitor
        visited*: bool

method visitStringExpr*(self: TestVisitor, expr: StringExpr): Value =
    self.visited = expr.value == "hello" and expr.sourceLoc.line == 2
    intValue(0)

suite "AST":
    test "string expression dispatches to visitor":
        let visitor = TestVisitor(visited: false)
        let expr = StringExpr(
            value: "hello",
            sourceLoc: SourceLocation(line: 2, column: 4)
        )

        discard expr.accept(visitor)
        check visitor.visited

    test "f-string expression stores child expressions":
        let child: Expr = StringExpr(value: "world")
        let expr = FStringExpr(parts: @[child])

        check expr.parts.len == 1
        check expr.parts[0] == child

    test "interpreter dispatches binary expressions through accept":
        let expr = BinaryExpr(
            left: IntegerExpr(value: 12),
            right: IntegerExpr(value: 8),
            opr: Token(kind: TokenKind.Add)
        )
        let interpreter = newInterpreter()
        let value = expr.accept(interpreter)

        check value.kind == vkInt
        check value.intValue == 20

    test "interpreter evaluates assignments and identifiers":
        let assignment = AssignmentExpr(
            name: "answer",
            value: IntegerExpr(value: 42)
        )
        let interpreter = newInterpreter()
        discard assignment.accept(interpreter)
        let identifier = IdentifierExpr(name: "answer")
        let value = identifier.accept(interpreter)
        check value.kind == vkInt
        check value.intValue == 42

    test "interpreter executes functions and collections":
        var lexer = newLexer("func add(a:int, b:int):int do { return a + b }", "test.thm")
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        let interpreter = newInterpreter()
        discard interpreter.interpret(programs)
        let call = CallExpr(
            callee: IdentifierExpr(name: "add"),
            arguments: @[Expr(IntegerExpr(value: 20)), Expr(IntegerExpr(value: 22))],
            keywordArguments: @[]
        )
        let value = call.accept(interpreter)
        check value.kind == vkInt
        check value.intValue == 42

    test "interpreter enforces annotated assignments":
        var lexer = newLexer("x:int = \"wrong\"", "test.thm")
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        let interpreter = newInterpreter()
        expect ValueError:
            discard interpreter.interpret(programs)
