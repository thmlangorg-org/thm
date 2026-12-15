# Nim backend built-in registration

Import the built-in registry and value definitions from the Nim backend, then
register exports before constructing an interpreter. Registration affects
interpreters created after the call.

```nim
import modules/builtins
import parser/ast

registerBuiltinModule("sys")
registerBuiltinValue("sys", "platform", stringValue("thm"))
registerBuiltinValue("APP_VERSION", stringValue("1.0"))

registerBuiltinFunction("sys", "answer",
  proc(api: RootRef, arguments: seq[Value],
       keywords: seq[tuple[name: string, value: Value]]): Value =
    intValue(42))
```

THM code can then use `import sys`, `from sys import platform`,
`sys.answer()`, and the global `APP_VERSION` value. Module-scoped function and
value registration automatically creates the named module, so the explicit
`registerBuiltinModule` call is optional in that case. Dotted module names such
as `sys.path` create their parent module namespace too.

The API is:

- `registerBuiltinModule(name)` declares an empty module.
- `registerBuiltinModule(name, exports)` declares a module with an existing
  `Table[string, Value]` of exports.
- `registerBuiltinFunction(name, fn)` registers a global function;
  `registerBuiltinFunction(moduleName, name, fn)` exports it from a module.
- `registerBuiltinValue(name, value)` registers a global value;
  `registerBuiltinValue(moduleName, name, value)` exports it from a module.

Registering an existing name replaces its previous value or function. The
historical `registerBuildin*` spellings are also available; new backend code
should use the correctly spelled `registerBuiltin*` names.
