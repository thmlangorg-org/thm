# Thm

Thm is an interpreted, dynamically typed language with English and Bangla
syntax. Blocks use `do { ... }` or Bangla `কর { ... }`.

## Build and test

```sh
nimble test -y
nim c -r src/thm.nim examples/production_demo.thm
```

Install the interpreter and language server with:

```sh
nimble install
```

This installs both `thm` and `thmlsp` (Nim 2.0.16 or later). The LSP server
communicates over stdin/stdout using the Language Server Protocol and is
intended to be launched by an editor rather than run interactively.

## Visual Studio Code

The VS Code client and syntax support are in [`vscode/`](vscode/README.md).
Install the language server above, install the extension from its generated
VSIX, then open a `.thm` file. By default the extension launches `thmlsp` from
`PATH`; set `thm.languageServer.path` to an absolute executable path if needed.
The server provides parser and semantic validation diagnostics. Completion,
hover, go to definition, references, signature help, and document symbols are
basic lexical heuristics; shadowing, imports, and class members can produce
inaccurate results. It does not provide type inference or Python-compatible
static checking.

## Run a program

```sh
thm examples/production_demo.thm
thm -I /path/to/modules program.thm
thm -I /path/to/modules program.thm hello 123
```

Modules are searched in the importing file's directory, then in the shared
library directories `~/.thm/lib` and `lib/` next to the `thm` executable.
Additional directories given with `-I` are added after those defaults; repeat
`-I` to add more than one:

```sh
thm -I /path/to/extra/modules -I ./vendor program.thm
```

Interpreter options come before the source file. Arguments after the source
file are passed to the program; `--` stops option parsing when the source path
or an argument begins with `-`. In a program, `sys.argv[0]` is the source path
and later entries are the script arguments.

Additional syntax and status notes are in [docs/syntax.md](docs/syntax.md),
the canonical [feature status table](docs/features.md), [about.txt](about.txt),
and [the changelog](CHANGELOG.md).
