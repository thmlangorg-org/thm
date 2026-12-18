import std/unittest
import std/os
import std/osproc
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

    test "from imports accept parenthesized and plain name lists":
        let root = freshRoot("import_name_lists")
        writeFile(root / "source.thm", "first = 20\nsecond = 22\n")
        let main = root / "main.thm"
        writeFile(main, """
from source import first, second
from source import (first as left, second as right)
left + right
""")
        check runFile(main)[^1].intValue == 42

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

    test "relative imports cannot escape the top-level package":
        let root = freshRoot("relative_escape")
        createDir(root / "pkg")
        writeFile(root / "pkg" / "__init__.thm", "")
        writeFile(root / "pkg" / "mod.thm", "from .. import outside\n")
        let main = root / "main.thm"
        writeFile(main, "import pkg.mod\n")
        expect CatchableError:
            discard runFile(main)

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


    test "namespace packages resolve child modules without an initializer":
        let root = freshRoot("namespace_package")
        createDir(root / "nout")
        writeFile(root / "nout" / "fs.thm", "value = 42\n")
        let main = root / "main.thm"
        writeFile(main, "from nout import fs\nfs.value\n")
        check runFile(main)[^1].intValue == 42


    test "repeated imports return the same initialized module":
        let root = freshRoot("cache")
        writeFile(root / "counter.thm", "global count\ncount = count + 1\nvalue = 1\n")
        let main = root / "main.thm"
        writeFile(main, """
count = 0
import counter as first
import counter as second
first.value = 8
second.value + count
""")
        check runFile(main)[^1].intValue == 9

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

    test "failed initialization can be retried and restores caller context":
        let root = freshRoot("retry_module")
        let main = root / "main.thm"
        let broken = root / "broken.thm"
        writeFile(broken, "raise ValueError(\"first try\")\n")
        var interpreter = newInterpreter(main)
        expect CatchableError:
            discard interpreter.interpretSource("import broken\n", main)
        check interpreter.filePath == main
        writeFile(broken, "answer = 42\n")
        let values = interpreter.interpretSource("import broken\nbroken.answer\n", main)
        check values[^1].intValue == 42

    test "native shared libraries load as cached Thm modules":
        when defined(linux):
            let compiler = findExe("cc")
            if compiler.len > 0:
                let root = freshRoot("native_import")
                let library = root / "native_demo.so"
                let cSource = root / "native_demo.c"
                writeFile(cSource, "const char *thm_init(void) { return " &
                    "\"func answer() { return 42 }\\n\"; }\n")
                let buildCommand = quoteShell(compiler) & " -shared -fPIC -o " &
                    quoteShell(library) & " " & quoteShell(cSource)
                check execShellCmd(buildCommand) == 0
                let main = root / "main.thm"
                writeFile(main, "import native_demo\nnative_demo.answer()\n")
                # Native modules are disabled unless explicitly allowed.
                expect CatchableError:
                    discard runFile(main)
                check runFile(main, allowNative = true)[^1].intValue == 42

    test "built-in fs module is not available":
        expect CatchableError:
            discard runSource("import fs\nfs.read_file(\"/etc/hostname\")\n")
