import std/unittest
import ../src/interpreter/interp

suite "Functions":
    test "defaults and keywords":
        let results = runSource("""
func f(a, b=2) do {
    return a + b
}
f(1) * 10 + f(1, b=5)
""")
        check results[^1].intValue == 36

    test "multiline function parameters":
        let results = runSource("""
func f(
    a: int,
    b: int = 2,
) -> int do {
    return a + b
}
f(3)
""")
        check results[^1].intValue == 5

    test "*args and **kwargs":
        let results = runSource("""
func f(a, *rest, **kw) do {
    return [a, rest, kw]
}
r = f(1, 2, 3, k=4)
r[1][1]
""")
        check results[^1].intValue == 3

    test "starred positional arguments":
        check runSource("""
func f(a, b, c) do {
    return a * 100 + b * 10 + c
}
f(*[2, 3], 10)
""")[^1].intValue == 240

    test "keyword unpacking and collisions":
        check runSource("""
func g(x, y) do {
    return x - y
}
g(x=1, **{"y": 2})
""")[^1].intValue == -1
        expect CatchableError:
            discard runSource("""
func g(x, y) do {
    return x
}
g(**{"x": 1}, **{"x": 2})
""")

    test "duplicate keyword rejected at parse time":
        expect CatchableError:
            discard runSource("func f(a) do {\n    return a\n}\nf(a=1, a=2)")

    test "non-default parameter after a default is rejected":
        expect CatchableError:
            discard runSource("func f(a=1, b) do {\n    return a\n}")

    test "positional-only separator is rejected":
        expect CatchableError:
            discard runSource("func f(a, /, b) do {\n    return a\n}")

    test "keyword-only separator":
        let results = runSource("""
func f(a, *, b=2) do {
    return a + b
}
f(1) * 10 + f(1, b=10)
""")
        check results[^1].intValue == 41
        expect CatchableError:
            discard runSource("""
func f(*, x) do {
    return x
}
f(7)
""")

    test "zero-parameter function and trailing comma":
        check runSource("func f() do {\n    return 5\n}\nf()")[^1].intValue == 5
        check runSource("func f(a,) do {\n    return a\n}\nf(4)")[^1].intValue == 4

    test "anonymous func expressions can be passed and called":
        let results = runSource("apply = func(callback, value) do {\n" &
            "    return callback(value)\n}\n" &
            "apply(func(item) do { return item * 2 }, 6)")
        check results[^1].intValue == 12

    test "parameters must be unique across forms":
        expect CatchableError:
            discard runSource("func f(a, *a) do {\n    return a\n}")
        expect CatchableError:
            discard runSource("func f(a, **a) do {\n    return a\n}")

    test "default and return annotations are enforced":
        expect CatchableError:
            discard runSource("func f(x:int = \"bad\") do { return x }\nf()")
        expect CatchableError:
            discard runSource("func f() -> int do { return \"bad\" }\nf()")
