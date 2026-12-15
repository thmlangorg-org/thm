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
The server provides live parser and semantic diagnostics, completions, hover,
go to definition, references, and document symbols.

## Run a program

```sh
thm examples/production_demo.thm
thm -I /path/to/modules program.thm
```

Additional syntax and status notes are in [about.txt](about.txt) and
[docs/syntax.md](docs/syntax.md).
