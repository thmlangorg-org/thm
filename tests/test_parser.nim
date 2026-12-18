import unittest
import std/strutils

import ../src/parser/lexer
import ../src/parser/parser
import ../src/parser/ast
import ../src/errors/error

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

    test "parses list literals and comprehensions as statements":
        var parser = newSourceParser("[1, 2]\n[x * 2 for x in [1, 2]]")
        let statements = parser.parse().statements
        check statements.len == 2
        check statements[0] of ListExpr
        check statements[1] of ComprehensionExpr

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

    test "accepts attribute and index for targets":
        var parser = newSourceParser("for person.name in people do { pass }\n" &
                                     "for items[0] in values do { pass }")
        let programs = parser.parse()
        check programs.statements.len == 2
        check ForExpr(programs.statements[0]).targetExpr of AttributeExpr
        check ForExpr(programs.statements[1]).targetExpr of IndexExpr
        var invalid = newSourceParser("for 1 in values do { pass }")
        expect NoStackError:
            discard invalid.parse()

    test "parses recursive generic unions and none annotations":
        var parser = newSourceParser("a: list[int | str] = []\n" &
            "b: dict[str, int | float] = {}\n" &
            "c: list[dict[str, int | none]] = []")
        let programs = parser.parse()
        check AssignmentExpr(programs.statements[0]).typeName == "list[int|str]"
        check AssignmentExpr(programs.statements[1]).typeName == "dict[str, int|float]"
        check AssignmentExpr(programs.statements[2]).typeName == "list[dict[str, int|none]]"

    test "rejects empty indices and accepts slice assignment consistently":
        var parser = newSourceParser("value[]")
        expect NoStackError:
            discard parser.parse()
        var sliceParser = newSourceParser("value[:] = values")
        let sliceAssignment = AssignmentExpr(sliceParser.parse().statements[0])
        check sliceAssignment.target of SliceExpr
        var boundedSlice = newSourceParser("items[1:3] = [10, 20]")
        let boundedAssignment = AssignmentExpr(boundedSlice.parse().statements[0])
        check boundedAssignment.target of SliceExpr
        check SliceExpr(boundedAssignment.target).start of IntegerExpr
        check SliceExpr(boundedAssignment.target).stop of IntegerExpr
        var readSliceParser = newSourceParser("value[:]")
        check readSliceParser.parse().statements[0] of SliceExpr
        var indexParser = newSourceParser("value[0]")
        check indexParser.parse().statements[0] of IndexExpr
        var indexAssignment = newSourceParser("value[0] = 1")
        check AssignmentExpr(indexAssignment.parse().statements[0]).target of IndexExpr
        var malformedSlice = newSourceParser("value[1::2:3]")
        expect NoStackError:
            discard malformedSlice.parse()
        var callTarget = newSourceParser("f() = 1")
        expect NoStackError:
            discard callTarget.parse()
        var emptyTupleTarget = newSourceParser("() = 1")
        expect NoStackError:
            discard emptyTupleTarget.parse()

    test "decorators accept all normal call argument forms":
        var parser = newSourceParser("@decorator(1, *args, key=2, **kwargs)\n" &
                                     "func test() do { pass }")
        let function = FunctionExpr(parser.parse().statements[0])
        check function.decorators.len == 1
        check CallExpr(function.decorators[0]).argumentList.len == 4

    test "class methods may be decorated async functions":
        var parser = newSourceParser("class C {\n@decorator\nasync func method() do { pass }\n}")
        let klass = ClassExpr(parser.parse().statements[0])
        check FunctionExpr(klass.body[0]).isAsync
        check FunctionExpr(klass.body[0]).decorators.len == 1

    test "validates nested unpacking and rejects repeated stars":
        var validParser = newSourceParser("[a, [b, c]] = values\n[*head, tail] = values\n" &
                                          "a, (b, c) = values")
        let statements = validParser.parse().statements
        let assignment = AssignmentExpr(statements[0])
        check TargetExpr(assignment.target).elements[1] of TargetExpr
        let restPattern = TargetExpr(AssignmentExpr(statements[1]).target)
        check restPattern.rest of RestTargetExpr
        check RestTargetExpr(restPattern.rest).target of IdentifierExpr
        check restPattern.elements[0] of IdentifierExpr
        let tuplePattern = TargetExpr(AssignmentExpr(statements[2]).target)
        check tuplePattern.elements[1] of TargetExpr
        var invalidParser = newSourceParser("[a, *b, *c] = values")
        expect NoStackError:
            discard invalidParser.parse()
        var nestedRepeated = newSourceParser("[a, [*b, *c]] = values")
        expect NoStackError:
            discard nestedRepeated.parse()
        var tupleRepeated = newSourceParser("a, *b, *c = values")
        expect NoStackError:
            discard tupleRepeated.parse()
        var starredNested = newSourceParser("[a, *[b, c]] = values")
        expect NoStackError:
            discard starredNested.parse()
        var starredAttribute = newSourceParser("[a, *obj.rest] = values")
        check AssignmentExpr(starredAttribute.parse().statements[0]).target of TargetExpr
        var invalidElement = newSourceParser("[a, 1] = values")
        expect NoStackError:
            discard invalidElement.parse()
        var nestedInvalid = newSourceParser("[a, [b, f()]] = values")
        expect NoStackError:
            discard nestedInvalid.parse()

    test "supports keyword-only separators and rejects duplicate parameters":
        var parser = newSourceParser("func a(*, key) do { pass }\n" &
                                     "func b(*args, key) do { pass }")
        check parser.parse().statements.len == 2
        var duplicate = newSourceParser("func bad(a, a) do { pass }")
        expect NoStackError:
            discard duplicate.parse()
        var order = newSourceParser("func bad(a=1, b) do { pass }")
        expect NoStackError:
            discard order.parse()
        var conflict = newSourceParser("func bad(*args, *, key) do { pass }")
        expect NoStackError:
            discard conflict.parse()

    test "f-string braces inside nested strings do not close interpolation":
        var parser = newSourceParser("value = \"${format(\\\"}\\\", {\\\"x\\\": 1})}\"")
        let assignment = AssignmentExpr(parser.parse().statements[0])
        check assignment.value of FStringExpr
        var malformed = newSourceParser("value = \"${call(}\"")
        expect NoStackError:
            discard malformed.parse()

    test "async comprehensions receive an explicit unsupported diagnostic":
        var parser = newSourceParser("values = [x async for x in source]")
        expect NoStackError:
            discard parser.parse()

    test "recovering parse reports independent errors with locations":
        var parser = newSourceParser("first = )\nsecond = ]\nthird = 3", "errors.thm")
        let parsed = parser.parseRecovering()
        check parsed.errors.len == 2
        check parsed.errors[0].line == 1
        check parsed.errors[1].line == 2
        check parsed.programs.statements.len == 1
        var blockParser = newSourceParser("if true do {\nfirst = )\nsecond = ]\n}\nafter = 1")
        let blockParsed = blockParser.parseRecovering()
        check blockParsed.errors.len == 2
        check blockParsed.programs.statements.len == 2

    test "parses relative imports and rejects malformed imports":
        var parser = newSourceParser("from ..pkg.mod import value")
        let imported = ImportExpr(parser.parse().statements[0])
        check imported.level == 2
        check imported.moduleName == "pkg.mod"
        var malformed = newSourceParser("import a,")
        expect NoStackError:
            discard malformed.parse()

    test "parses dictionary unpacking, nested comprehensions, and empty dictionaries":
        var parser = newSourceParser("empty = {}\n" &
            "merged = {**base, key: value}\n" &
            "nested = {key: {item for item in items} for key in keys}")
        let statements = parser.parse().statements
        check DictExpr(AssignmentExpr(statements[0]).value).keys.len == 0
        check DictExpr(AssignmentExpr(statements[1]).value).keys[0] == nil
        check AssignmentExpr(statements[2]).value of ComprehensionExpr
        var malformed = newSourceParser("value = {key:}")
        expect NoStackError:
            discard malformed.parse()

    test "covers operator precedence, exponentiation associativity, and chains":
        var parser = newSourceParser("power = 2 ** 3 ** 2\n" &
            "mixed = -1 + 2 * 3 << 1 & 7 ^ 2 | 1\n" &
            "logic = not false\n" &
            "boolean = false or true and false\n" &
            "comparison = a < b <= c")
        let statements = parser.parse().statements
        let power = AssignmentExpr(statements[0]).value
        check power of BinaryExpr
        check BinaryExpr(power).right of BinaryExpr
        check AssignmentExpr(statements[1]).value of BinaryExpr
        check AssignmentExpr(statements[2]).value of UnaryExpr
        check AssignmentExpr(statements[3]).value of BinaryExpr
        check AssignmentExpr(statements[4]).value of CompareExpr

    test "parses every binary and unary operator":
        var parser = newSourceParser(
            "a = x + y\nb = x - y\nc = x * y\nd = x / y\n" &
            "e = x // y\nf = x % y\ng = x ** y\nh = x << y\n" &
            "i = x >> y\nj = x & y\nk = x ^ y\nl = x | y\n" &
            "m = x == y\nn = x != y\no = x < y\np = x <= y\n" &
            "q = x > y\nr = x >= y\ns = x in y\nt = x not in y\n" &
            "u = x is y\nv = x is not y\nw = x and y\nz = x or y\n" &
            "u1 = +x\nu2 = -x\nu3 = ~x\nu4 = not x")
        check parser.parse().statements.len == 28

    test "diagnostics retain line and column locations":
        var parser = newSourceParser("valid = 1\n  broken = )", "location.thm")
        var caught: NoStackError = nil
        try:
            discard parser.parse()
        except NoStackError as error:
            caught = error
        check caught != nil
        check caught.line == 2
        check caught.column > 0
        check caught.file == "location.thm"

    test "function declarations require names":
        var parser = newSourceParser("func () do { pass }")
        expect NoStackError:
            discard parser.parse()
        for source in ["func () do { pass }", "async func () do { pass }",
                       "func do { pass }", "func f do { pass }",
                       "func f(a) pass", "class C {\n func () do { pass }\n }"]:
            var bad = newSourceParser(source, "malformed.thm")
            expect NoStackError:
                discard bad.parse()
        var missingName = newSourceParser("func () do { pass }", "malformed.thm")
        var caught: NoStackError = nil
        try:
            discard missingName.parse()
        except NoStackError as error:
            caught = error
        check caught != nil
        check caught.message.contains("function name")
        check caught.line == 1
        check caught.column == 6

    test "parses anonymous func expressions and rejects lambda syntax":
        var parser = newSourceParser("double = func(value) do { return value * 2 }")
        let function = AssignmentExpr(parser.parse().statements[0]).value
        check function of FunctionExpr
        check FunctionExpr(function).name.len == 0
        check FunctionExpr(function).parameters.len == 1
        var oldSyntax = newSourceParser("double = lambda value: value * 2")
        expect NoStackError:
            discard oldSyntax.parse()
