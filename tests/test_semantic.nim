import std/unittest
import ../src/interpreter/interp

suite "Semantic validation":
    test "return outside function is rejected by runSource":
        expect CatchableError:
            discard runSource("return 1")

    test "break outside loop is rejected by runSource":
        expect CatchableError:
            discard runSource("break")

    test "continue outside loop is rejected by runSource":
        expect CatchableError:
            discard runSource("continue")

    test "return directly in a class body is rejected":
        expect CatchableError:
            discard runSource("""
class A do {
    return 1
}
""")

    test "return inside a method is accepted":
        let results = runSource("""
class A do {
    func f(self) do {
        return 7
    }
}
A().f()
""")
        check results[^1].intValue == 7

    test "break inside a method does not inherit the outer loop":
        expect CatchableError:
            discard runSource("""
for i in [1] do {
    class A do {
        func f(self) do {
            break
        }
    }
}
""")

    test "nonlocal at module scope is rejected":
        expect CatchableError:
            discard runSource("nonlocal x")

    test "duplicate global declaration is rejected":
        expect CatchableError:
            discard runSource("func f() do {\n    global x, x\n}")

    test "await outside async is rejected":
        expect CatchableError:
            discard runSource("func f() do {\n    await g()\n}")

    test "yield outside function is rejected":
        expect CatchableError:
            discard runSource("yield 1")

    test "async functions are rejected until implemented":
        expect CatchableError:
            discard runSource("async func f() do {\n    return 1\n}")
