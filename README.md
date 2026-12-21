# Thm

Thm is an interpreted, dynamically typed language with English and Bangla
syntax. Blocks use `do { ... }` or Bangla `কর { ... }`.

## Build and test

```sh
nimble test -y
nimble release -y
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

The VS Code client and syntax support are in [`vscode-thm/`](vscode-thm/README.md).
Install the language server above, install the extension from its generated
VSIX, then open a `.thm` file. By default the extension launches `thmlsp` from
`PATH`; set `thm.languageServer.path` to an absolute executable path if needed.
The server provides parser and semantic validation diagnostics. Completion,
hover, go to definition, references, signature help, and document symbols use
the AST-based semantic analyzer. It resolves common local and imported
symbols and infers types from annotations, literals, and function signatures;
inference remains limited and is not Python-compatible static checking.

## Run a program

```sh
thm examples/production_demo.thm
thm -I /path/to/modules program.thm
thm -I /path/to/modules program.thm hello 123
```

## Architecture and runtime

The runtime pipeline is lexer → parser and AST → semantic validation →
interpreter. The interpreter uses nested environments for scopes and a shared
value model for built-ins, classes, exceptions, collections, generators, and
modules. The loader resolves source modules and packages, caches initialized
modules. Native modules in configured standard-library and site-package roots
load by default; native modules from scripts or user paths require
`--allow-native` in the CLI (or `allowNative = true` through the interpreter
API). Native extensions execute code in the interpreter process and should
only be loaded from trusted sources. The public `runFile` and `runSource` APIs
leave native modules loaded until the process owner calls `shutdownRuntime()`.

The implementation is organized under `src/parser/`, `src/semantic/`,
`src/interpreter/`, `src/environment/`, `src/runtime/`, `src/loader/`, and
`src/modules/`. `src/thm.nim` provides the command line interface;
`src/thmlsp.nim` provides the language server. The public native extension
header is [`src/ABI/thm.h`](src/ABI/thm.h); ABI and module lifecycle details are in
[`create.native.extension.md`](create.native.extension.md).

Type annotations are enforced at runtime and also inform basic editor
inference. There is no static type checker. Async/await, file I/O, `with`, and
`open()` are not implemented. See [feature status](docs/features.md) and
[syntax](docs/syntax.md) for the supported language details.

## Testing and release builds

`nimble test -y` runs the Nim unit/regression suites, native ABI tests,
interpreter CLI smoke checks, both LSP protocol/feature suites, the VS Code
client lifecycle tests, and release metadata validation. `nimble release -y`
builds optimized `build/thm` and `build/thmlsp` executables. Run the examples
with `./build/thm examples/hello.thm` after a release build.

The module loader keeps search paths categorized as standard library,
site-package, or user paths. Modules are searched in the importing file's
directory first, then in the standard-library directories `stdlib/` and `lib/`
next to the `thm` executable and `nout/` beside the executable's directory,
site packages in `~/.thm/site-packages` and the legacy `~/.thm/lib` directory,
explicit `-I` paths, and finally `lib/` beside the source script. The bundled
standard-library wrappers are `os`, `fs`, `socket` and `tls`; build their native
backends with `nimble native` (`nout/_os.so`, `nout/_fs.so`,
`nout/_socket.so`, `nout/_tls.so`).
Additional directories given with `-I` are user paths;
repeat `-I` to add more than one:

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

## Native module and TLS support

THM supports Linux, Windows and macOS native builds. Release CI verifies the
platform's unit and release builds; native artifacts use `.so`, `.dll`, or
`.dylib` according to the target OS. Native modules execute with the
interpreter process's native privileges and must be treated as trusted code.

An unversioned ABI 1 module is rejected by default. Rebuild it against
`src/ABI/thm.h` and ABI 2.1, or explicitly opt in with `--allow-legacy-abi`
or `THM_ALLOW_LEGACY_ABI=1`. ABI version checks reject incompatible modules
but are not a sandbox.

The TLS module uses system OpenSSL 1.1/3 libraries. On Windows it looks for
documented OpenSSL 3 x64 library pairs such as `libssl-3-x64.dll` and
`libcrypto-3-x64.dll`, plus legacy distribution names. Install OpenSSL outside
the current working directory and provide its `bin` directory on `PATH`.
Certificate verification uses the host trust store and validates hostnames;
missing libraries or symbols return explicit THM TLS errors.
