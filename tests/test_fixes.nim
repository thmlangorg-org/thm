## Regression tests for the bugs reported in thm_fix.txt (S1-S8, B1-B13).
import std/unittest
import std/strutils
import ../src/interpreter/interp

suite "Bug fixes":
    test "B1: dict iteration yields the original key values":
        let results = runSource("""
d = {1: "a", "x": "b", true: "c"}
out = []
for k in d do {
    out.append(k)
    out.append(d[k])
}
out
""")
        check results[^1].listValue.len == 6
        check results[^1].listValue[0].kind == vkInt
        check results[^1].listValue[0].intValue == 1
        check results[^1].listValue[1].stringValue == "a"
        check results[^1].listValue[2].kind == vkString
        check results[^1].listValue[3].stringValue == "b"

    test "B2: strings are indexed and measured by Unicode code point":
        let results = runSource("""
s = "আম"
x = [s, len(s), s[0], s[1], s[0:1], list(s), s.find("ম"), s[::-1]]
x
""")
        let items = results[^1].listValue
        check items[0].stringValue == "আম"
        check items[1].intValue == 2
        check items[2].stringValue == "আ"
        check items[3].stringValue == "ম"
        check items[4].stringValue == "আ"
        check items[5].listValue.len == 2
        check items[5].listValue[1].stringValue == "ম"
        check items[6].intValue == 1
        check items[7].stringValue == "মআ"

    test "B3: next(gen, default) does not swallow generator errors":
        expect CatchableError:
            discard runSource("""
func g() do {
    yield 1
    raise ValueError("boom")
}
x = g()
next(x)
next(x, 5)
""")
        let results = runSource("""
func empty() do {
    if false do { yield 1 }
}
next(empty(), 5)
""")
        check results[^1].intValue == 5

    test "B4: getattr/hasattr only handle AttributeError":
        let results = runSource("""
class A do {
}
a = A()
x = [getattr(a, "missing", 7), hasattr(a, "missing")]
x
""")
        check results[^1].listValue[0].intValue == 7
        check results[^1].listValue[1].boolValue == false

    test "B7: yielding in finally during close raises RuntimeError":
        let results = runSource("""
func g() do {
    try do {
        yield 1
    } finally do {
        yield 2
    }
}
x = g()
next(x)
caught = false
try do {
    x.close()
} except RuntimeError do {
    caught = true
}
caught
""")
        check results[^1].boolValue

    test "B8: indexing with the smallest int raises IndexError":
        expect CatchableError:
            discard runSource("a = [1]\nprint(a[-9223372036854775807-1])")
        let results = runSource("""
a = [1]
caught = false
try do {
    a[-9223372036854775807-1]
} except IndexError do {
    caught = true
}
caught
""")
        check results[^1].boolValue

    test "B9: round with extreme ndigits is well defined":
        let results = runSource("""
x = [round(5, -400), round(1.5, 400), round(2.5), round(1234, -2)]
x
""")
        let items = results[^1].listValue
        check items[0].intValue == 0
        check items[1].floatValue == 1.5
        check items[2].floatValue == 3.0
        check items[3].intValue == 1200

    test "B10: sorted rejects mixed incomparable types":
        expect CatchableError:
            discard runSource("sorted([3, \"a\", 1])")
        let results = runSource("sorted([3, 1, 2])")
        check results[^1].listValue[0].intValue == 1

    test "B11: a leading UTF-8 BOM is ignored":
        let results = runSource("\xEF\xBB\xBFprint(42)")
        check results.len >= 0

    test "B12: out-of-range int literal reports OverflowError":
        let results = runSource("""
caught = false
try do {
    int("99999999999999999999")
} except OverflowError do {
    caught = true
}
caught
""")
        check results[^1].boolValue
        expect CatchableError:
            discard runSource("int(\"not a number\")")

    test "S3: sequence repetition checks size before allocating":
        expect CatchableError:
            discard runSource("print(\"a\" * 9223372036854775807)")
        expect CatchableError:
            discard runSource("print(\"ab\" * 4611686018427387904)")
        let results = runSource("\"ab\" * 3")
        check results[^1].stringValue == "ababab"

    test "S4: calling next() inside its own generator does not crash":
        expect CatchableError:
            discard runSource("""
func g() do {
    next(it)
    yield 1
}
it = g()
next(it)
""")

    test "S5: runaway recursion raises a catchable RecursionError":
        # built with -d:nimCallDepthLimit=10000 (see thm.nimble)
        let results = runSource("""
func f(n) do {
    return f(n + 1)
}
caught = false
try do {
    f(0)
} except RecursionError do {
    caught = true
}
func fact(n) do {
    if n <= 1 do { return 1 }
    return n * fact(n - 1)
}
x = [caught, fact(10)]
x
""")
        check results[^1].listValue[0].boolValue
        check results[^1].listValue[1].intValue == 3628800

    test "S5: deeply nested expressions are rejected by the parser":
        let source = "(".repeat(2000) & "1" & ")".repeat(2000)
        expect CatchableError:
            discard runSource(source)

    test "S6: range refuses absurd sizes":
        expect CatchableError:
            discard runSource("range(1000000000000)")
        let results = runSource("len(range(5))")
        check results[^1].intValue == 5
    test "typedef accepts object, literal-list, literal-union and function types":
        let results = runSource("""
typedef u = {name:str, age:int, lang:["python","javascript"], fav_color:"red" | "green"}
typedef users = list[u]
typedef mylist = list[int] | list[float]
typedef ls = ["sobuj","masum","juyel"]
typedef colors = "red" | "green" | "blue" | "black"
typedef intCallBack = func():int do{}
typedef mystr = str

func pick(c: colors) -> colors do { return c }
func older(us: users) -> int do { return us[0]["age"] }
func count(x: mylist) -> int do { return len(x) }
func who(v: ls) -> str do { return v }
func run(cb: intCallBack) -> int do { return cb() }
func ident(s: mystr) -> mystr do { return s }

x = [
    pick("red"),
    older([{name:"A", age:3, lang:["python"], fav_color:"green"}]),
    count([1, 2]),
    count([1.5]),
    who("masum"),
    run(func():int do { return 7 }),
    ident("hi")
]
x
""")
        let items = results[^1].listValue
        check items.len == 7
        check items[0].stringValue == "red"
        check items[1].intValue == 3
        check items[2].intValue == 2
        check items[3].intValue == 1
        check items[4].stringValue == "masum"
        check items[5].intValue == 7
        check items[6].stringValue == "hi"

    test "typedef literal and object types reject mismatches":
        expect CatchableError:
            discard runSource("""
typedef colors = "red" | "green"
func pick(c: colors) do { return c }
pick("purple")
""")
        expect CatchableError:
            discard runSource("""
typedef u = {name:str, age:int}
func f(x: u) do { return x }
f({name:"A", age:"old"})
""")
        expect CatchableError:
            discard runSource("""
typedef u = {name:str, age:int}
func f(x: u) do { return x }
f({name:"A"})
""")
        expect CatchableError:
            discard runSource("""
typedef ls = ["a", "b"]
func f(x: ls) do { return x }
f("c")
""")
        expect CatchableError:
            discard runSource("""
typedef cb = func():int do{}
func run(f: cb) do { return f() }
run(1)
""")
