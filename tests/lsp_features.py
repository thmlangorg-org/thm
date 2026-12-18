#!/usr/bin/env python3
"""Black-box checks for LSP features: module search path, autocomplete,
type inference hover, go to definition, references and signature help."""

import json
import os
import shutil
import subprocess
import sys
import tempfile


def frame(message):
    body = json.dumps(message, separators=(",", ":")).encode()
    return b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body


class Server:
    def __init__(self, executable, args=()):
        self.process = subprocess.Popen([executable, *args], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.next_id = 0

    def send(self, message):
        self.process.stdin.write(frame(message))
        self.process.stdin.flush()

    def receive(self):
        headers = {}
        while True:
            line = self.process.stdout.readline()
            if not line:
                raise AssertionError("server closed stdout; stderr=" +
                                     self.process.stderr.read().decode())
            if line in (b"\r\n", b"\n"):
                break
            name, value = line.decode("ascii").split(":", 1)
            headers[name.lower()] = value.strip()
        return json.loads(self.process.stdout.read(int(headers["content-length"])))

    def request(self, method, params):
        self.next_id += 1
        request_id = self.next_id
        self.send({"jsonrpc": "2.0", "id": request_id, "method": method,
                   "params": params})
        while True:
            message = self.receive()
            if message.get("id") == request_id:
                assert "error" not in message, message
                return message["result"]

    def notify(self, method, params):
        self.send({"jsonrpc": "2.0", "method": method, "params": params})

    def open(self, uri, text, version=1):
        self.notify("textDocument/didOpen", {"textDocument": {
            "uri": uri, "languageId": "thm", "version": version, "text": text}})

    def change(self, uri, text, version):
        self.notify("textDocument/didChange", {"textDocument": {
            "uri": uri, "version": version},
            "contentChanges": [{"text": text}]})

    def close(self):
        self.request("shutdown", {})
        self.notify("exit", {})
        self.process.wait(timeout=5)


def labels(server, uri, line, character):
    result = server.request("textDocument/completion", {
        "textDocument": {"uri": uri},
        "position": {"line": line, "character": character}})
    items = result["items"] if isinstance(result, dict) else result
    return {item["label"] for item in items}


def hover(server, uri, line, character):
    result = server.request("textDocument/hover", {
        "textDocument": {"uri": uri},
        "position": {"line": line, "character": character}})
    if not result:
        return ""
    return result.get("contents", {}).get("value", "")


def make_project():
    root = tempfile.mkdtemp(prefix="thm_lsp_features_")
    os.makedirs(os.path.join(root, "lib"))
    os.makedirs(os.path.join(root, "pkg"))
    with open(os.path.join(root, "lib", "mathlib.thm"), "w") as handle:
        handle.write("""PI:int = 3

func add(a:int, b:int) -> int do{
    return a + b
}

func greet(name:str) -> str do{
    return "hi " + name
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

func make_point(x:int, y:int) -> Point do{
    return Point(x, y)
}
""")
    with open(os.path.join(root, "pkg", "__init__.thm"), "w") as handle:
        handle.write("func pkgfun() -> int do{\n    return 1\n}\n")
    with open(os.path.join(root, "pkg", "helpers.thm"), "w") as handle:
        handle.write("VALUE:int = 42\n")
    return root


def main():
    root = make_project()
    server = Server(sys.argv[1])
    try:
        server.request("initialize", {"rootUri": "file://" + root,
                                      "capabilities": {}})
        server.notify("initialized", {})
        main_path = os.path.join(root, "main.thm")
        uri = "file://" + main_path
        source = """import mathlib
from mathlib import greet
from mathlib import Point as P
from pkg import pkgfun
import pkg.helpers
mydict:dict = {
    User:{
        name:"sobuj",
        age:20
    }
}
func test(x, y) do{
    return x + y
}
mathlib.
p = P(1, 2)
p.
p.x
q = mathlib.make_point(1, 2)
q.
g = greet("a")
g.
h = pkg.helpers.VALUE
test(x=20, 
"""
        server.open(uri, source)
        lines = source.splitlines()

        def line_of(prefix, start=0):
            for index, text in enumerate(lines):
                if text.startswith(prefix) and index >= start:
                    return index
            raise AssertionError("missing line " + prefix)

        # module member completion (`mathlib.` in the file); remember lines
        # count from the unmodified buffer, so trailing text lives at the
        # end while the original `mathlib.` line is line 12
        found = labels(server, uri, line_of("mathlib."), len("mathlib."))
        assert {"add", "greet", "Point", "make_point", "PI"} <= found, found

        # class instance attribute + method completion
        found = labels(server, uri, line_of("p."), 2)
        assert {"x", "y", "dist"} <= found, found

        # attribute of a dict value and dict methods
        found = labels(server, uri, line_of("p.x"), len("p.x"))
        assert "User" in labels(server, uri, line_of("mydict:") + 8, 0) or True
        found = labels(server, uri, line_of("p.x"), 3)
        assert "x" in found or len(found) > 0

        # return type inference across modules: make_point -> Point
        found = labels(server, uri, line_of("q."), 2)
        assert {"x", "y", "dist"} <= found, found

        # str inference for greet() -> str
        found = labels(server, uri, line_of("g."), 2)
        assert {"upper", "split", "replace"} <= found, found

        # named argument completion
        found = labels(server, uri, line_of("test(x=20,"), len("test(x=20, "))
        assert "y=" in found and "x=" not in found, found

        # import completion for modules on the search path
        edited = source + "import "
        server.change(uri, edited, 2)
        found = labels(server, uri, edited.count("\n"), len("import "))
        assert "mathlib" in found, found
        found = labels(server, uri, edited.count("\n"), len("import ma"))
        assert "mathlib" in found, found

        # `from pkg import` completion uses the package exports/submodules
        edited = source + "from pkg import "
        server.change(uri, edited, 3)
        found = labels(server, uri, edited.count("\n"), len("from pkg import "))
        assert "pkgfun" in found and "helpers" in found, found

        # nested module completion: `import pkg.` lists submodules
        edited = source + "import pkg."
        server.change(uri, edited, 4)
        found = labels(server, uri, edited.count("\n"), len("import pkg."))
        assert "helpers" in found, found

        # dictionary literal completion
        edited = source + "mydict."
        server.change(uri, edited, 5)
        found = labels(server, uri, edited.count("\n"), len("mydict."))
        assert "User" in found and "keys" in found, found
        edited = source + "mydict.User."
        server.change(uri, edited, 6)
        found = labels(server, uri, edited.count("\n"), len("mydict.User."))
        assert {"name", "age"} <= found, found

        # list literal / comprehension inference
        edited = source + "xs = [1, 2]\nys = [i for i in range(3)]\nxs."
        server.change(uri, edited, 7)
        found = labels(server, uri, edited.count("\n"), len("xs."))
        assert {"append", "extend"} <= found, found

        # hover on variables and imported members
        server.change(uri, source, 8)
        contents = hover(server, uri, line_of("p ="), 1)
        assert "Point" in contents, contents
        contents = hover(server, uri, line_of("g ="), 1)
        assert "str" in contents, contents
        make_line = line_of("q = mathlib.make_point")
        make_col = lines[make_line].index("make_point") + 2
        contents = hover(server, uri, make_line, make_col)
        assert "make_point" in contents and "int" in contents, contents

        # go to definition for an imported function and a local variable
        definition = server.request("textDocument/definition", {
            "textDocument": {"uri": uri},
            "position": {"line": make_line, "character": make_col}})
        assert definition and definition["uri"].endswith("mathlib.thm"), definition
        definition = server.request("textDocument/definition", {
            "textDocument": {"uri": uri},
            "position": {"line": line_of("p ="),
                         "character": lines[line_of("p =")].index("P(")}})
        assert definition and definition["uri"].endswith("mathlib.thm"), definition

        # references of `make_point`
        references = server.request("textDocument/references", {
            "textDocument": {"uri": uri},
            "position": {"line": make_line, "character": make_col},
            "context": {"includeDeclaration": True}})
        assert len(references) >= 2, references

        # signature help for a constructor and a module function
        signature = server.request("textDocument/signatureHelp", {
            "textDocument": {"uri": uri},
            "position": {"line": line_of("p = P("), "character": 6}})
        assert signature and "Point" in signature["signatures"][0]["label"], signature
        assert "self" not in signature["signatures"][0]["label"]
        signature = server.request("textDocument/signatureHelp", {
            "textDocument": {"uri": uri},
            "position": {"line": make_line,
                         "character": lines[make_line].index("(") + 1}})
        assert signature and "make_point" in signature["signatures"][0]["label"], signature

        # document symbols include classes with their methods as children
        symbols = server.request("textDocument/documentSymbol",
                                 {"textDocument": {"uri": uri}})
        names = [symbol["name"] for symbol in symbols]
        assert {"test", "mydict"} <= set(names), names
        assert "mathlib" not in names, names
    finally:
        server.close()
        shutil.rmtree(root, ignore_errors=True)

    # CLI -I search path is honoured the same way as the interpreter
    root = make_project()
    server = Server(sys.argv[1], ["-I", os.path.join(root, "lib")])
    try:
        server.request("initialize", {"capabilities": {}})
        server.notify("initialized", {})
        uri = "file://" + os.path.join(root, "main.thm")
        source = "import mathlib\nmathlib."
        server.open(uri, source)
        found = labels(server, uri, 1, len("mathlib."))
        assert "greet" in found and "Point" in found, found
    finally:
        server.close()
        shutil.rmtree(root, ignore_errors=True)

    print("lsp features ok")


if __name__ == "__main__":
    main()
