# Thm for Visual Studio Code

This extension provides Thm syntax highlighting and diagnostics from the
parser and semantic validator. Completion, hover, go to definition, references,
signature help, and document symbols use the AST-based semantic analyzer.
Common local and imported symbols are resolved, with basic type inference from
annotations, literals, and function signatures. This is not full static type
checking or Python compatibility.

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
`vscode-thm/` directory, use `nim c -d:release ../src/thmlsp.nim`. Set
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

The extension contributes the THM logo as the VS Code extension icon and as
the file icon for `.thm` files.

## Settings

- `thm.languageServer.path`: server executable; defaults to `thmlsp`.
- `thm.languageServer.args`: additional server command-line arguments.
