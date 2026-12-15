# Thm for Visual Studio Code

This extension provides Thm syntax highlighting and diagnostics from the
parser and semantic validator. Completion, hover, go to definition, references,
signature help, and document symbols are basic lexical heuristics; shadowing,
imports, and class members can produce inaccurate results. There is no type
inference or Python-compatible static checking.

Syntax highlighting and keyword completion include Bangla digits and the
Bangla switch aliases (`নির্বাচন`/`সুইচ`, `ক্ষেত্র`/`কেস`, and
`ডিফল্ট`/`পূর্বনির্ধারিত`). The language server reports mixed Bangla and English
digits in one expression as a syntax error.

## Build and install the server

Install Nim 2.0.16 or later and run this from the Thm repository:

```sh
nimble install
```

This installs both `thm` and `thmlsp`. Ensure Nimble's binary directory is on
your `PATH`, then reload VS Code.

If you build `src/thmlsp` yourself and an existing language server is running,
do not copy over `~/.local/bin/thmlsp` directly. Install through a temporary
file and rename it into place so the running server can keep using its current
executable:

```sh
install -m 755 src/thmlsp ~/.local/bin/thmlsp.new
mv -f ~/.local/bin/thmlsp.new ~/.local/bin/thmlsp
```

To run the server from a local checkout instead, build it from the repository
root with `nim c -d:release src/thmlsp.nim`. If your terminal is in this
`vscode/` directory, use `nim c -d:release ../src/thmlsp.nim`. Set
`thm.languageServer.path` to the resulting executable path (for example,
`../src/thmlsp` when VS Code opens the repository root).

## Install the extension from source

Install Node.js, then in this directory run:

```sh
npm ci
npm run package
```

Install the generated `.vsix` file in VS Code with **Extensions: Install from
VSIX...**. The language server is a separate executable and must be available
on `PATH` or configured with `thm.languageServer.path`.

## Settings

- `thm.languageServer.path`: server executable; defaults to `thmlsp`.
- `thm.languageServer.args`: additional server command-line arguments.
