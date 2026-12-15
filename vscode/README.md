# Thm for Visual Studio Code

This extension provides Thm syntax highlighting, bracket/comment support, and
language-server features: live syntax and semantic diagnostics, completion,
hover documentation, go to definition, references, and document symbols.

## Build and install the server

Install Nim 2.0.16 or later and run this from the Thm repository:

```sh
nimble install
```

This installs both `thm` and `thmlsp`. Ensure Nimble's binary directory is on
your `PATH`, then reload VS Code.

To run the server from a local checkout instead, build it with
`nim c -d:release src/thmlsp.nim` and set `thm.languageServer.path` to the
resulting absolute executable path.

## Install the extension from source

Install Node.js, then in this directory run:

```sh
npm install
npm run package
```

Install the generated `.vsix` file in VS Code with **Extensions: Install from
VSIX...**. The language server is a separate executable and must be available
on `PATH` or configured with `thm.languageServer.path`.

## Settings

- `thm.languageServer.path`: server executable; defaults to `thmlsp`.
- `thm.languageServer.args`: additional server command-line arguments.
