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
    test "arithmetic and variables":
        let results = runSource("""
x = 10
y = x + 5 * 2
y
""")
        check results[^1].intValue == 20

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

    test "comprehensions filter values and isolate their target scope":
        let results = runSource("""
values = [n * n for n in [1, 2, 3] if n > 1]
values[0] + values[1]
""")
        check results[^1].intValue == 13
