import unittest
import std/tables

import ../src/parser/lexer
import ../src/parser/parser

from ../src/parser/ast import Expr, FStringExpr, StringExpr, IntegerExpr, BinaryExpr,
    AssignmentExpr, IdentifierExpr, CallExpr, TryExpr, RaiseExpr, ExceptClause,
    PassExpr, SourceLocation, Visitor, Value, ValueKind, accept, intValue
from ../src/parser/token import Token, TokenKind
from ../src/interpreter/interp import newInterpreter, interpret, interpretSource,
    lookup, listValue, ThmError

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
        expect ThmError:
            discard interpreter.interpret(programs)

    test "unhandled user-raised exceptions become Thm errors with call frames":
        let source = "func inner() do { raise ValueError(\"boom\") }\n" &
                    "func outer() do { inner() }\nouter()"
        let interpreter = newInterpreter("raise.thm")
        var caught: ThmError = nil
        try:
            discard interpreter.interpretSource(source, "raise.thm")
        except ThmError as error:
            caught = error

        check caught != nil
        check caught.exceptionName == "ValueError"
        check caught.detail == "boom"
        check caught.traceback.len >= 3
        check caught.traceback[0].inBlock == "inner"
        check caught.traceback[^1].inBlock == "outer"

    test "negative indexing and slicing work":
        var lexer = newLexer("items = [1, 2, 3]\na = items[-1]\nb = items[1:]\nc = items[::-1]", "test.thm")
        var parser = newParser(lexer.tokenize())
        let interpreter = newInterpreter()
        discard interpreter.interpret(parser.parse())
        let a = interpreter.lookup("a").value
        let b = interpreter.lookup("b").value
        let c = interpreter.lookup("c").value
        check a.intValue == 3
        check listValue(b).len == 2
        check listValue(b)[0].intValue == 2
        check listValue(c)[0].intValue == 3

    test "and and or short circuit":
        var lexer = newLexer("a = false and missing\nb = true or missing", "test.thm")
        var parser = newParser(lexer.tokenize())
        let interpreter = newInterpreter()
        discard interpreter.interpret(parser.parse())
        let a = interpreter.lookup("a").value
        let b = interpreter.lookup("b").value
        check a.kind == ValueKind.vkBool
        check not a.boolValue
        check b.kind == ValueKind.vkBool
        check b.boolValue

    test "finally runs through return":
        var lexer = newLexer(
            "x = 0\nfunc test() do { try do { return 42 } finally do { x = x + 1 } }\ny = test()",
            "test.thm"
        )
        var parser = newParser(lexer.tokenize())
        let interpreter = newInterpreter()
        discard interpreter.interpret(parser.parse())
        let x = interpreter.lookup("x").value
        let y = interpreter.lookup("y").value
        check x.intValue == 1
        check y.intValue == 42

    test "keyword arguments bind by parameter name":
        var lexer = newLexer("func pair(a, b) do { return a * 10 + b }\nx = pair(b=2, a=3)", "test.thm")
        var parser = newParser(lexer.tokenize())
        let interpreter = newInterpreter()
        discard interpreter.interpret(parser.parse())
        let x = interpreter.lookup("x").value
        check x.intValue == 32
