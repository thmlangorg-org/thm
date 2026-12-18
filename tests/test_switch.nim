import std/unittest
import ../src/interpreter/interp

suite "Switch and regressions":
    test "switch matches and breaks":
        let results = runSource("""
x = 2
switch (x) {
    case 1:
        y = "one"
        break
    case 2:
        y = "two"
        break
    default:
        y = "other"
}
y
""")
        check results.len > 0
        check results[^1].kind == vkString
        check results[^1].stringValue == "two"

    test "switch defaults and falls through":
        let results = runSource("""
x = 9
switch (x) {
    case 1:
        y = 1
    case 2:
        y = 2
    default:
        y = 3
}
y
""")
        check results[^1].intValue == 3

    test "Bangla switch accepts do and direct case bodies":
        let results = runSource("""
নির্বাচন (১০) do {
    ক্ষেত্র ৫:
        value = 5
        break
    ডিফল্ট: do {
        value = 0
    }
}
value
""")
        check results[^1].intValue == 0

    test "matching case falls through until break":
        let results = runSource("""
value = 0
switch (2) {
    case 1:
        value = value + 1
    case 2:
        value = value + 2
    case 3:
        value = value + 4
        break
    default:
        value = value + 8
}
value
""")
        check results[^1].intValue == 6

    test "break exits the nearest loop or switch":
        let results = runSource("""
value = 0
for item in [1, 2] do {
    switch (item) {
        case 1:
            for inner in [1, 2] do {
                break
            }
            value = value + 1
            break
        case 2:
            value = value + 10
            break
    }
}
value
""")
        check results[^1].intValue == 11

    test "logical bang and dictionary dot access":
        let results = runSource("""
person = {"name": "Ada"}
person.name = "Grace"
bang = !false
name = person.name
name
""")
        check results[^1].stringValue == "Grace"

    test "invalid constructs are rejected by runSource":
        expect CatchableError:
            discard runSource("return 1")
        expect CatchableError:
            discard runSource("break")
        expect CatchableError:
            discard runSource("""
switch (1) {
    default:
        pass
    default:
        pass
}
""")
