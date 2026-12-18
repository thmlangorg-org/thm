# Nim backend built-in registration

## THM built-ins and collection methods

The global built-ins currently have these argument forms:

| Built-in | THM call form | Keyword behavior |
| --- | --- | --- |
| `print`, `write`, `দেখাও` | Any number of values | `sep`/`end`, or Bangla `বিভাজক`/`শেষ` for `দেখাও` |
| `len`, `repr`, `type`, `abs`, `id`, `callable`, `hash`, `iter`, `any`, `all`, `reversed` | One positional argument | Rejected |
| `str`, `float`, `bool`, `list`, `tuple`, `set`, `bytes` | Zero or one positional argument | Rejected |
| `int` | Zero to two positional arguments: `value[, base]` | Rejected |
| `isinstance` | Two positional arguments | Rejected |
| `round` | One or two positional arguments: `value[, digits]` | Rejected |
| `min`, `max` | One iterable or multiple values | Rejected |
| `sum` | `iterable[, start]` | Rejected |
| `sorted` | One iterable | `reverse` is supported; other keywords, including `key`, raise `TypeError` |
| `enumerate` | `iterable[, start]` | Rejected |
| `zip` | Any number of iterables | Rejected |
| `range` | `stop`, `start, stop`, or `start, stop, step` | Rejected |
| `next` | `iterator[, default]` | Rejected |
| `getattr` | `object, name[, default]` | Rejected |
| `hasattr` | `object, name` | Rejected |
| `setattr` | `object, name, value` | Rejected |

All other global calls are listed in the backend registry API below or are
provided by THM code. `int(float)` rejects NaN and infinity with `ValueError`
and `OverflowError`, respectively. Integer arithmetic and integer summation
raise `OverflowError` when the result is outside the platform integer range.

Built-in collection methods accept positional arguments only. Their signatures
and return behavior are:

| Receiver | Methods |
| --- | --- |
| list | `append(value)`, `extend(iterable)`, `insert(index, value)`, `remove(value)`, `pop([index])`, `clear()`, `copy()`, `sort([reverse: bool])`, `reverse()`, `index(value[, start[, stop]])`, `count(value)` |
| dict | `keys()`, `values()`, `items()`, `get(key[, default])`, `setdefault(key[, default])`, `update(dict)`, `pop(key[, default])`, `clear()`, `copy()` |
| str | `lower()`, `upper()`, `strip([chars])`, `lstrip([chars])`, `rstrip([chars])`, `replace(old, new[, count])`, `split([separator])`, `join(list_or_tuple)`, `find(sub[, start])`, `startswith(prefix)`, `endswith(suffix)`, `count(sub)` |
| tuple | `count(value)`, `index(value)` |
| set | `add(value)`, `remove(value)`, `discard(value)`, `clear()`, `copy()`, `union(*sets)`, `intersection(*sets)`, `difference(*sets)` |

Mutating methods return `none`, except `list.pop`, `dict.pop`, and
`dict.setdefault`, which return the removed or stored value. `copy()` returns a
shallow copy. String case conversion uses ASCII case rules. `list.sort` takes
one optional positional boolean; it does not accept a `key` callback. Method
keyword arguments raise `TypeError`.

## Nim backend built-in registration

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
