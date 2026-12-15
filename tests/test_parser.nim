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

    test "parses lists across lines including nested lists":
        var lexer = newLexer(
            "items = [\n  \"one\",\n  [\"two\", \"three\"]\n]\n",
            "test.thm"
        )
        var parser = newParser(lexer.tokenize())
        let programs = parser.parse()
        check programs.statements.len == 1
        let assignment = AssignmentExpr(programs.statements[0])
        check assignment.value of ListExpr
        check ListExpr(assignment.value).elements.len == 2
        check ListExpr(ListExpr(assignment.value).elements[1]).elements.len == 2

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

    test "raw strings do not create interpolation expressions":
        var parser = newSourceParser("value = `text ${name}`", "test.thm")
        let programs = parser.parse()
        let assignment = AssignmentExpr(programs.statements[0])
        check assignment.value of StringExpr
        check StringExpr(assignment.value).value == "text ${name}"

    test "parses multiline calls and parenthesized tuples":
        var parser = newSourceParser(
            "value = (\n  first,\n  second,\n)\n" &
            "result = combine(\n  value,\n  3,\n)\n", "test.thm")
        let programs = parser.parse()
        check programs.statements.len == 2
        let tupleAssignment = AssignmentExpr(programs.statements[0])
        check tupleAssignment.value of TupleExpr
        check TupleExpr(tupleAssignment.value).elements.len == 2
        let callAssignment = AssignmentExpr(programs.statements[1])
        check callAssignment.value of CallExpr
        check CallExpr(callAssignment.value).arguments.len == 2

    test "parses Bangla switch and case keywords with Bangla numbers":
        var parser = newSourceParser(
            "নির্বাচন (status) {\n" &
            "  ক্ষেত্র ২০০:\n" &
            "    pass\n" &
            "  ডিফল্ট:\n" &
            "    pass\n" &
            "}", "test.thm")
        let programs = parser.parse()
        check programs.statements.len == 1
        check programs.statements[0] of SwitchExpr
        check SwitchExpr(programs.statements[0]).clauses.len == 2
        check IntegerExpr(SwitchExpr(programs.statements[0]).clauses[0].caseValue).value == 200

    test "parses Bangla switch with direct statements and do case bodies":
        var parser = newSourceParser(
            "নির্বাচন (১০) do {\n" &
            "  ক্ষেত্র ৫:\n" &
            "    দেখাও(\"হ্যালো এটা ৫\")\n" &
            "  ডিফল্ট: do {\n" &
            "    দেখাও(\"এটা নয়\")\n" &
            "  }\n" &
            "}", "test.thm")
        let programs = parser.parse()
        check programs.statements.len == 1
        let switchStatement = SwitchExpr(programs.statements[0])
        check switchStatement.clauses.len == 2
        check switchStatement.clauses[0].body.len == 1
        check switchStatement.clauses[1].body.len == 1
