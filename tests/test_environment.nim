import std/unittest
import ../src/environment/environment
import ../src/parser/value

suite "Environment":
    test "define lookup and parent chain":
        let root = newEnvironment()
        let child = newEnvironment(root)
        root.define("a", intValue(1))
        child.define("b", intValue(2))
        check child.lookup("a").found
        check child.lookup("a").value.intValue == 1
        check child.lookup("b").value.intValue == 2
        check not root.lookup("b").found

    test "assign mutates nearest enclosing binding":
        let root = newEnvironment()
        let child = newEnvironment(root)
        root.define("a", intValue(1))
        check child.assign("a", intValue(5))
        check root.lookup("a").value.intValue == 5

    test "setLocal shadows in the current scope":
        let root = newEnvironment()
        let child = newEnvironment(root)
        root.define("a", intValue(1))
        child.setLocal("a", intValue(9))
        check root.lookup("a").value.intValue == 1
        check child.lookup("a").value.intValue == 9

    test "assignGlobal writes into the root":
        let root = newEnvironment()
        let child = newEnvironment(root)
        child.assignGlobal("g", intValue(3))
        check root.lookup("g").value.intValue == 3

    test "assignNonlocal skips the root and mutates enclosing function":
        let root = newEnvironment()
        let outer = newEnvironment(root)
        let inner = newEnvironment(outer)
        outer.define("y", intValue(1))
        check inner.assignNonlocal("y", intValue(8))
        check outer.lookup("y").value.intValue == 8
        root.define("z", intValue(0))
        check not inner.assignNonlocal("z", intValue(2))
