import std/unittest
import std/os
import std/times
import ../src/interpreter/interp

proc freshRoot(label: string): string =
    result = getTempDir() / ("thm_" & label & "_" & $int(epochTime() * 1_000_000))
    createDir(result)

suite "Imports":
    test "dotted imports, aliases, and star imports":
        let root = freshRoot("imports")
        createDir(root / "alpha")
        writeFile(root / "alpha" / "__init__.thm", "")
        writeFile(root / "alpha" / "beta.thm", "value = 23\nother = 5\n")
        let main = root / "main.thm"
        writeFile(main, """
import alpha.beta as mod
from alpha.beta import value as renamed
from alpha.beta import *
mod.value + renamed + other
""")
        check runFile(main)[^1].intValue == 51

    test "package initializer can import a sibling relatively":
        let root = freshRoot("relative")
        createDir(root / "pkg")
        writeFile(root / "pkg" / "__init__.thm", "from . import helper\n")
        writeFile(root / "pkg" / "helper.thm", "answer = 42\n")
        let main = root / "main.thm"
        writeFile(main, "import pkg\npkg.helper.answer\n")
        check runFile(main)[^1].intValue == 42

    test "nested packages resolve parent relative imports":
        let root = freshRoot("nested_relative")
        createDir(root / "pkg" / "sub")
        writeFile(root / "pkg" / "__init__.thm", "base = 40\n")
        writeFile(root / "pkg" / "sub" / "__init__.thm",
                  "from .. import base\nanswer = base + 2\n")
        let main = root / "main.thm"
        writeFile(main, "import pkg.sub\npkg.sub.answer\n")
        check runFile(main)[^1].intValue == 42

    test "search paths resolve imports and missing modules fail":
        let root = freshRoot("search_path")
        let dependency = root / "dependencies"
        createDir(dependency)
        writeFile(dependency / "external.thm", "value = 6\n")
        let main = root / "main.thm"
        writeFile(main, "import external\nexternal.value\n")
        check runFile(main, [dependency])[^1].intValue == 6

        writeFile(main, "import missing_module\n")
        expect CatchableError:
            discard runFile(main, [dependency])

    test "repeated imports return the same initialized module":
        let root = freshRoot("cache")
        writeFile(root / "counter.thm", "value = 1\n")
        let main = root / "main.thm"
        writeFile(main, """
import counter as first
import counter as second
first.value = 8
second.value
""")
        check runFile(main)[^1].intValue == 8

    test "direct and indirect import cycles fail explicitly":
        let direct = freshRoot("direct_cycle")
        writeFile(direct / "a.thm", "import a\n")
        writeFile(direct / "main.thm", "import a\n")
        expect CatchableError:
            discard runFile(direct / "main.thm")

        let indirect = freshRoot("indirect_cycle")
        writeFile(indirect / "a.thm", "import b\n")
        writeFile(indirect / "b.thm", "import a\n")
        writeFile(indirect / "main.thm", "import a\n")
        expect CatchableError:
            discard runFile(indirect / "main.thm")

    test "failed module initialization propagates its error":
        let root = freshRoot("failed_module")
        writeFile(root / "broken.thm", "raise ValueError(\"broken\")\n")
        writeFile(root / "main.thm", "import broken\n")
        expect CatchableError:
            discard runFile(root / "main.thm")
