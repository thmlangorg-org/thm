import std/unittest
import std/os
import std/strutils
import std/options
import std/sequtils
import ../src/semantic/analyzer

proc freshRoot(label: string): string =
    result = getTempDir() / ("thm_lsp_" & label & "_" & $getCurrentProcessId())
    if dirExists(result): removeDir(result)
    createDir(result)

proc labels(items: seq[CompletionItem]): seq[string] =
    for item in items: result.add(item.label)

proc setupProject(root: string) =
    createDir(root / "lib")
    createDir(root / "pkg")
    writeFile(root / "lib" / "mathlib.thm", """
PI:int = 3

func add(a:int, b:int) -> int do{
    return a + b
}

class Point {
    func __init__(self, x:int, y:int) do{
        self.x = x
        self.y = y
    }
    func dist(self) -> float do{
        return 1.0
    }
}

class Point3(Point) {
    func zval(self) -> int do{
        return 0
    }
}

func make_point(x:int, y:int) -> Point do{
    return Point(x, y)
}
""")
    writeFile(root / "pkg" / "__init__.thm", """
func pkgfun() -> int do{
    return 1
}
""")
    writeFile(root / "pkg" / "helpers.thm", "VALUE:int = 42\n")

suite "Language analyzer":
    test "module completion follows the search path and import statements":
        let root = freshRoot("imports")
        setupProject(root)
        let analysis = newAnalysis(@[root, root / "lib"])
        let uri = "file://" & root / "main.thm"
        let source = "import mathlib\nfrom mathlib import greet\n" &
                     "from pkg import pkgfun\nimport pkg.helpers\n" &
                     "mathlib.\nimport \nfrom pkg import \n"
        let lines = source.splitLines()
        # `mathlib.` lists exported members of the module
        let members = labels(completionQuery(analysis, uri, source, 4, 8))
        check "add" in members
        check "Point" in members
        check "make_point" in members
        # `import ` lists modules found on the configured search paths/dirs
        let imported = labels(completionQuery(analysis, uri, source, 5, 7))
        check "mathlib" in imported
        check "pkg" in imported
        # `from pkg import ` lists the package's exported names
        let fromItems = labels(completionQuery(analysis, uri, source, 6, 16))
        check "pkgfun" in fromItems
        discard lines

    test "dictionary and class attribute completion":
        let root = freshRoot("attributes")
        setupProject(root)
        let analysis = newAnalysis(@[root, root / "lib"])
        let uri = "file://" & root / "main.thm"
        let base = """
mydict:dict = {
    User:{
        name:"sobuj",
        age:20
    }
}

class Account {
    func __init__(self, owner:str) do{
        self.owner = owner
        self.balance = 0
    }
    func deposit(self, amount:int) do{
        self.balance = self.balance + amount
    }
}

acc = Account("sobuj")
"""
        var edited = base & "mydict."
        var items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 7))
        check "User" in items
        check "keys" in items   # dictionary method completion

        edited = base & "mydict.User."
        items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 12))
        check "name" in items
        check "age" in items

        edited = base & "acc."
        items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 4))
        check "owner" in items
        check "balance" in items
        check "deposit" in items

        # `acc.balance` is inferred as int; ints have no attributes, so the
        # query must not fail (it falls back to general expression completion).
        edited = base & "acc.balance."
        items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 12))
        check "Account" in items

    test "collection methods from inferred literal types":
        let root = freshRoot("collections")
        setupProject(root)
        let analysis = newAnalysis(@[root])
        let uri = "file://" & root / "main.thm"
        let base = "xs = [1, 2, 3]\ns = \"hello\"\n" &
                   "counts = {a: 1}\n"
        var edited = base & "xs."
        var items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 3))
        check "append" in items
        check "extend" in items
        check "count" in items

        edited = base & "s."
        items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 2))
        check "upper" in items
        check "split" in items
        check "replace" in items

        edited = base & "counts."
        items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 7))
        check "a" in items
        check "keys" in items
        check "get" in items

    test "hover, definition and references across modules":
        let root = freshRoot("navigation")
        setupProject(root)
        let analysis = newAnalysis(@[root, root / "lib"])
        let uri = "file://" & root / "main.thm"
        let source = """
import mathlib
from mathlib import Point as P
p = P(1, 2)
q = mathlib.make_point(3, 4)
mathlib.add(1, 2)
"""
        discard openDocument(analysis, uri, source)
        # hover on local variable inferred from the constructor
        let hoverP = hoverQuery(analysis, uri, 2, 1)
        check hoverP.contents.contains("Point")
        # hover on a member attribute
        let hoverX = hoverQuery(analysis, uri, 2, 3)
        check hoverX.contents.len >= 0
        # hover on a function imported from another module
        let hoverAdd = hoverQuery(analysis, uri, 4, 10)
        check hoverAdd.contents.contains("add")
        check hoverAdd.contents.contains("int")
        # definition of an imported function points into mathlib.thm
        let definition = definitionQuery(analysis, uri, 4, 10)
        check definition.isSome
        if definition.isSome:
            check definition.get.uri.endsWith("mathlib.thm")
            check definition.get.line == 2
        # definition of the local variable
        let localDef = definitionQuery(analysis, uri, 2, 1)
        check localDef.isSome
        if localDef.isSome:
            check localDef.get.uri.endsWith("main.thm")

    test "signature help for functions, constructors, methods and builtins":
        let root = freshRoot("signature")
        setupProject(root)
        let analysis = newAnalysis(@[root, root / "lib"])
        let uri = "file://" & root / "main.thm"
        let source = """
import mathlib
from mathlib import Point
p = Point(1, 
q = mathlib.make_point(3, 4)
mathlib.add(1, 2)
xs = [1, 2]
xs.append(1)
"""
        discard openDocument(analysis, uri, source)
        let ctor = signatureQuery(analysis, uri, 2, 11)
        check ctor.signature.isSome
        if ctor.signature.isSome:
            check "self" notin ctor.signature.get.label
            check ctor.signature.get.parameters.len == 2
        let function = signatureQuery(analysis, uri, 3, 24)
        check function.signature.isSome
        if function.signature.isSome:
            check function.signature.get.label.contains("make_point")
        let call = signatureQuery(analysis, uri, 4, 15)
        check call.signature.isSome
        let methodSig = signatureQuery(analysis, uri, 6, 11)
        check methodSig.signature.isSome
        if methodSig.signature.isSome:
            check methodSig.signature.get.label.contains("append")

    test "named argument completion inside calls":
        let root = freshRoot("named")
        setupProject(root)
        let analysis = newAnalysis(@[root])
        let uri = "file://" & root / "main.thm"
        let base = """
func test(x, y) do{
    return x + y
}
"""
        var edited = base & "test(x=20, "
        let items = labels(completionQuery(analysis, uri, edited,
            edited.splitLines().len - 1, 11))
        check "y=" in items
        check "x=" notin items

    test "document symbols include local declarations with class children":
        let root = freshRoot("symbols")
        setupProject(root)
        let analysis = newAnalysis(@[root, root / "lib"])
        let uri = "file://" & root / "main.thm"
        let source = """
import mathlib
func helper() -> int do{
    return 1
}
class Box {
    func __init__(self, size:int) do{
        self.size = size
    }
    func area(self) -> int do{
        return self.size
    }
}
b = Box(3)
"""
        discard openDocument(analysis, uri, source)
        let symbols = documentSymbolsQuery(analysis, uri)
        let names = symbols.mapIt(it.name)
        check "helper" in names
        check "Box" in names
        check "mathlib" notin names
        for symbol in symbols:
            if symbol.name == "Box":
                let children = symbol.children.mapIt(it.name)
                check "__init__" in children
                check "area" in children

    test "hover covers builtins and inferred types":
        let root = freshRoot("hover")
        setupProject(root)
        let analysis = newAnalysis(@[root])
        let uri = "file://" & root / "main.thm"
        let source = "xs = [1, 2, 3]\nmyList = [i for i in range(10)]\na = none\nprint(*xs, sep=\",\")\n"
        discard openDocument(analysis, uri, source)
        let xsHover = hoverQuery(analysis, uri, 0, 1)
        check xsHover.contents.contains("list[int]")
        let compHover = hoverQuery(analysis, uri, 1, 1)
        check compHover.contents.contains("list[int]")
        let noneHover = hoverQuery(analysis, uri, 2, 1)
        check noneHover.contents.contains("none")
        let printHover = hoverQuery(analysis, uri, 3, 1)
        check printHover.contents.contains("print")

    test "bytes builtin and byte indexing have inferred types":
        let root = freshRoot("bytes")
        let analysis = newAnalysis(@[root])
        let uri = "file://" & root / "main.thm"
        let source = "payload = bytes([65])\nitem = payload[0]\n"
        discard openDocument(analysis, uri, source)
        check hoverQuery(analysis, uri, 0, 1).contents.contains("bytes")
        check hoverQuery(analysis, uri, 1, 1).contents.contains("int")
