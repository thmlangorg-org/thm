import std/unittest
import ../src/interpreter/interp

suite "Classes and inheritance":
    test "inherited initializer and methods use the derived instance":
        let results = runSource("""
class Base do {
    func __init__(self, value) do {
        self.value = value
    }
    func get(self) do {
        return self.value
    }
}
class Child(Base) do {}
Child(17).get()
""")
        check results[^1].intValue == 17

    test "super follows the complete diamond method resolution order":
        let results = runSource("""
class A do {
    func trace(self) do { return "A" }
}
class B(A) do {
    func trace(self) do { return "B" + super().trace() }
}
class C(A) do {
    func trace(self) do { return "C" + super().trace() }
}
class D(B, C) do {}
D().trace()
""")
        check results[^1].stringValue == "BCA"

    test "inconsistent multiple inheritance order is rejected":
        expect CatchableError:
            discard runSource("""
class O do {}
class X(O) do {}
class Y(O) do {}
class XY(X, Y) do {}
class YX(Y, X) do {}
class Impossible(XY, YX) do {}
""")
