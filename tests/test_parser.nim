import unittest

import ../src/parser/lexer
import ../src/parser/parser
import ../src/parser/ast

suite "Parser":
    test "parses integer expressions":
        var lexer = newLexer("12", "test.thm")
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()

        check programs.statements.len == 1
        let expr = programs.statements[0]
        check expr of IntegerExpr
        check IntegerExpr(expr).value == 12

    test "parses binary expressions":
        var lexer = newLexer("1 + 2 * 3", "test.thm")
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()

        check programs.statements.len == 1
        let expr = programs.statements[0]
        check expr of BinaryExpr

    test "parses assignments and calls":
        var lexer = newLexer("name = \"Thm\"\nwrite(name)", "test.thm")
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        check programs.statements.len == 2
        check programs.statements[0] of AssignmentExpr
        check programs.statements[1] of CallExpr

    test "parses functions, control flow, and collections":
        var lexer = newLexer(
            "func add(a:int, b:int):int do { return a + b }\n" &
            "if true do { items = [1, 2] } else do { pass }\n" &
            "for x in range(3) do { write(x) }",
            "test.thm"
        )
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        check programs.statements.len == 3
        check programs.statements[0] of FunctionExpr
        check programs.statements[1] of IfExpr
        check programs.statements[2] of ForExpr

    test "parses try raise and bangla exceptions":
        var lexer = newLexer(
            "try do { raise ValueError(\"bad\") } except ValueError as e do { write(e) }",
            "test.thm"
        )
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        check programs.statements.len == 1
        check programs.statements[0] of TryExpr
