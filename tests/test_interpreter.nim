import std/unittest
import ../src/interpreter/interp
import std/os
import ../src/modules/builtins as backendRegistry

backendRegistry.registerBuiltinModule("backend_demo")
backendRegistry.registerBuiltinValue("backend_demo", "answer", intValue(42))
backendRegistry.registerBuiltinFunction("backend_demo", "double",
    proc(api: RootRef, arguments: seq[Value],
         keywords: seq[tuple[name: string, value: Value]]): Value =
        if arguments.len != 1 or keywords.len != 0:
            raise newException(ValueError, "double() takes one positional argument")
        intValue(arguments[0].intValue * 2))
backendRegistry.registerBuiltinModule("backend_demo.math")
backendRegistry.registerBuiltinValue("backend_demo.math", "constant", intValue(3))
backendRegistry.registerBuiltinValue("BACKEND_CONSTANT", intValue(5))
backendRegistry.registerBuildinFunction("backend_add",
    proc(api: RootRef, arguments: seq[Value],
         keywords: seq[tuple[name: string, value: Value]]): Value =
        if arguments.len != 2 or keywords.len != 0:
            raise newException(ValueError, "backend_add() takes two arguments")
        intValue(arguments[0].intValue + arguments[1].intValue))

suite "Interpreter":
    test "generators resume in their owning interpreter":
        let first = newInterpreter("first.thm")
        let second = newInterpreter("second.thm")
        discard first.interpretSource("""
counter = 1
func generate() do {
    global counter
    yield counter
    counter = counter + 1
    yield counter
}
generator = generate()
""", "first.thm")
        discard second.interpretSource("""
counter = 100
func generate() do {
    global counter
    yield counter
    counter = counter + 1
    yield counter
}
generator = generate()
""", "second.thm")
        second.globals.define("first_generator",
            first.globals.lookup("generator").value)

        check second.interpretSource("next(generator)\n", "second.thm")[^1].intValue == 100
        check second.interpretSource("next(generator)\n", "second.thm")[^1].intValue == 101
        check second.interpretSource("next(first_generator)\n", "second.thm")[^1].intValue == 1
        check first.interpretSource("next(generator)\n", "first.thm")[^1].intValue == 2
        check first.globals.lookup("counter").value.intValue == 2
        check second.globals.lookup("counter").value.intValue == 101

        first.shutdown()
        expect CatchableError:
            discard second.interpretSource("next(first_generator)\n", "second.thm")
        second.shutdown()

    test "arithmetic and variables":
        let results = runSource("""
x = 10
y = x + 5 * 2
y
""")
        check results[^1].intValue == 20

    test "bytes construction, indexing, slicing, iteration and type checks":
        let results = runSource("""
data = bytes([0, 65, 255])
[len(data), data[1], data[::-1], bytes("é"), isinstance(data, bytes),
 data + bytes([1]), data * 2, 255 in data, list(data)]
""")
        let values = results[^1].listValue
        check values[0].intValue == 3
        check values[1].intValue == 65
        check values[2].bytesValue == "\xffA\0"
        check values[3].bytesValue == "é"
        check values[4].boolValue
        check values[5].bytesValue == "\0A\xff\1"
        check values[6].bytesValue == "\0A\xff\0A\xff"
        check values[7].boolValue
        check values[8].listValue[0].intValue == 0
        check values[8].listValue[1].intValue == 65
        check values[8].listValue[2].intValue == 255
        check runSource("bytes(2)")[^1].bytesValue == "\0\0"
        let keyed = runSource("values = {bytes([65]): 7}\nvalues[bytes([65])]")
        check keyed[^1].intValue == 7
        check runSource("repr(bytes([0, 65, 255]))")[^1].stringValue ==
            "b'\\x00A\\xff'"
        expect CatchableError:
            discard runSource("bytes([256])")

    test "dictionary unpacking merges mappings at runtime":
        let results = runSource("base = {\"a\": 1}\nmerged = {**base, \"b\": 2}\nmerged[\"a\"] + merged[\"b\"]")
        check results[^1].intValue == 3

    test "list slice assignment supports resizing and extended slices":
        let results = runSource("items = [0, 1, 2, 3]\nitems[1:3] = [8, 9, 10]\n" &
                                "items[::2] = [5, 6, 7]\nitems")
        check results[^1].listValue.len == 5
        check results[^1].listValue[0].intValue == 5
        check results[^1].listValue[1].intValue == 8
        check results[^1].listValue[2].intValue == 6
        check results[^1].listValue[3].intValue == 10
        check results[^1].listValue[4].intValue == 7
        expect CatchableError:
            discard runSource("items = [0, 1, 2]\nitems[::2] = [8]")

    test "Nim backend can register global and module built-ins":
        let results = runSource("""
import backend_demo as demo
import backend_demo.math
from backend_demo import answer as imported
demo.double(imported) + backend_demo.math.constant + BACKEND_CONSTANT + backend_add(1, 2)
""")
        check results[^1].intValue == 95

    test "the built-in sys module is installed by interpreter startup":
        let results = runSource("import sys\nsys.version")
        check results[^1].stringValue == "0.1.0"

    test "sys.argv contains the script path and only script arguments":
        let results = runSource("import sys\nsys.argv", "app.thm", [], ["hello", "123"])
        check results[^1].listValue.len == 3
        check results[^1].listValue[0].stringValue == "app.thm"
        check results[^1].listValue[1].stringValue == "hello"
        check results[^1].listValue[2].stringValue == "123"

    test "runSource validates before executing":
        expect CatchableError:
            discard runSource("x = 1\nreturn 2")

    test "runFile validates before executing":
        let path = getTempDir() / "thm_runfile_test.thm"
        for source in ["return 1", "break", "continue", "await value"]:
            writeFile(path, source & "\n")
            expect CatchableError:
                discard runFile(path)
        removeFile(path)

    test "runFile executes a valid file":
        let path = getTempDir() / "thm_runfile_ok.thm"
        writeFile(path, "x = 3\nx * 2\n")
        let results = runFile(path)
        check results[^1].intValue == 6
        removeFile(path)

    test "not and ! are equivalent negation":
        check runSource("not false")[^1].boolValue == true
        check runSource("!false")[^1].boolValue == true
        check runSource("!true")[^1].boolValue == false

    test "dictionary dot read and write":
        let results = runSource("""
person = {"name": "Ada"}
person.name = "Grace"
person.name
""")
        check results[^1].stringValue == "Grace"

    test "dictionary methods precede same-named keys":
        let results = runSource("""
d = {"keys": 99, "name": "Ada"}
keys = d.keys
len(keys())
""")
        check results[^1].intValue == 2

    test "dictionary bracket access still works":
        let results = runSource("""
person = {"name": "Ada"}
person["name"] = "Lin"
person["name"]
""")
        check results[^1].stringValue == "Lin"

    test "missing dictionary key raises AttributeError":
        expect CatchableError:
            discard runSource("d = {}\nd.missing")

    test "tabs and CRLF do not break line reporting":
        let results = runSource("x = 1\r\ny = 2\r\nx + y\r\n")
        check results[^1].intValue == 3

    test "integer arithmetic overflow becomes OverflowError":
        let maximum = $high(int)
        for source in [maximum & " + 1", maximum & " - (-1)",
                       maximum & " * 2", "2 ** 1000",
                       "-((0 - " & maximum & ") - 1)"]:
            var caught = false
            try:
                discard runSource(source)
            except ThmError as error:
                caught = true
                check error.exceptionName == "OverflowError"
            check caught

    test "built-in integer conversions and reductions report numeric edge errors":
        let maximum = $high(int)
        let minimumExpr = "(0 - " & maximum & ") - 1"
        for (source, expected) in [
                ("sum([" & maximum & ", 1])", "OverflowError"),
                ("abs(" & minimumExpr & ")", "OverflowError"),
                ("int(float(\"nan\"))", "ValueError"),
                ("int(float(\"inf\"))", "OverflowError")]:
            var caught = false
            try:
                discard runSource(source)
            except ThmError as error:
                caught = true
                check error.exceptionName == expected
            check caught

    test "integer floor division and modulo use floor signs":
        check runSource("-7 // 3")[^1].intValue == -3
        check runSource("-7 % 3")[^1].intValue == 2
        check runSource("7 // -3")[^1].intValue == -3
        check runSource("7 % -3")[^1].intValue == -2

    test "large integer comparisons keep integer precision":
        check runSource("9007199254740993 == 9007199254740992.0")[^1].boolValue == false
        check runSource("9007199254740993 > 9007199254740992.0")[^1].boolValue == true

    test "collection methods validate arity and mutation results":
        check runSource("items = [3, 1]\nitems.sort(true)")[^1].kind == vkNone
        check runSource("items = []\nitems.clear()")[^1].kind == vkNone
        check runSource("d = {}\nd.update({\"x\": 2})")[^1].kind == vkNone
        for source in ["items = []\nitems.sort(true, false)",
                       "items = []\nitems.clear(1)",
                       "text = \"text\"\ntext.startswith()",
                       "text = \"text\"\ntext.lower(1)",
                       "sorted([2, 1], key=none)"]:
            var caughtTypeError = false
            try:
                discard runSource(source)
            except ThmError as error:
                caughtTypeError = error.exceptionName == "TypeError"
            check caughtTypeError

    test "augmented indexed assignment evaluates its target once":
        let results = runSource("""
count = 0
items = [1]
func receiver() do {
    global count
    count = count + 1
    return items
}
func position() do {
    global count
    count = count + 10
    return 0
}
receiver()[position()] += 2
count * 10 + items[0]
""")
        check results[^1].intValue == 113

    test "id handles empty mutable containers":
        check runSource("items = []\nid(items) == id(items)")[^1].boolValue

    test "recursive containers compare without unbounded recursion":
        let results = runSource("""
left = []
left.append(left)
right = []
right.append(right)
left == right
""")
        check results[^1].boolValue

    test "global and nonlocal declarations mutate their intended scopes":
        let results = runSource("""
value = 1
func changeGlobal() do {
    global value
    value = 5
}
func outer() do {
    local = 2
    func changeLocal() do {
        nonlocal local
        local = 7
    }
    changeLocal()
    return local
}
changeGlobal()
value * 10 + outer()
""")
        check results[^1].intValue == 57

    test "generators suspend, resume, and send values lazily":
        let results = runSource("""
func values() do {
    received = yield 3
    yield received
}
g = values()
first = next(g)
second = g.send(9)
first * 10 + second
""")
        check results[^1].intValue == 39

    test "generator close runs finally and returns none":
        let results = runSource("""
closed = 0
func values() do {
    global closed
    try do {
        yield 1
        yield 2
    } finally do {
        closed = 7
    }
}
g = values()
next(g)
closeResult = g.close()
closed
""")
        check results[^1].intValue == 7
        check results[^2].kind == vkNone

    test "comprehensions filter values and isolate their target scope":
        let results = runSource("""
values = [n * n for n in [1, 2, 3] if n > 1]
values[0] + values[1]
""")
        check results[^1].intValue == 13

    test "normal assignment creates a function-local binding":
        let results = runSource("""
x = 1
func f() do {
    x = 2
}
f()
x
""")
        check results[^1].intValue == 1

    test "global declarations affect reads and writes":
        let results = runSource("""
x = "global"
func outer() do {
    x = "outer"
    func inner() do {
        global x
        return x
    }
    return inner()
}
outer()
""")
        check results[^1].stringValue == "global"

    test "unicode case and dict copy preserve original values":
        let results = runSource("""
lowered = "É".lower()
uppered = "é".upper()
d = {(1, 2): "v"}
c = d.copy()
[lowered, uppered, c[(1, 2)]]
""")
        check results[^1].listValue[0].stringValue == "é"
        check results[^1].listValue[1].stringValue == "É"
        check results[^1].listValue[2].stringValue == "v"

    test "replace count semantics and shift overflow are explicit":
        let results = runSource("""
[ "aXa".replace("X", "Y", -1), "aaaa".replace("a", "b", 2)]
""")
        check results[^1].listValue[0].stringValue == "aYa"
        check results[^1].listValue[1].stringValue == "bbaa"
        let caught = runSource("""
caught = false
try do {
    1 << 63
} except OverflowError do {
    caught = true
}
caught
""")
        check caught[^1].boolValue
