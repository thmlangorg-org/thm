# Language feature status

This table is the canonical summary of implemented language and editor
features. Syntax details and executable examples are in [syntax.md](syntax.md).

| Area | Status |
| --- | --- |
| English and Bangla keywords, expressions, collections, functions, classes, exceptions, imports, switch, and generators | Implemented; see syntax documentation and tests |
| Type annotations | Parsed and checked at runtime; no static type inference |
| `async` / `await` | Parsed, then rejected by semantic validation |
| `with`, `open()`, file I/O module | Not implemented and intentionally not exposed |
| LSP diagnostics | Lexer, parser, and semantic validation diagnostics |
| LSP completion, hover, signature help, navigation, references, symbols | AST-based semantic analysis; common local and imported symbols are resolved |
| LSP type inference | Basic inference from annotations, literals, function signatures, and member access; not full static type checking |
| LSP flow-sensitive narrowing | Not implemented |
| VS Code extension | Syntax support and a client for the separately built `thmlsp` server |

Thm is an independent language with selected Python-inspired syntax. It does
not claim Python compatibility.
