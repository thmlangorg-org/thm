# Thm Syntax

Thm is its own language with selected Python-inspired features and its own
`do { ... }` block syntax (Bangla `কর { ... }`). It is **not** Python:
`with`, `with open(...)`, `open()`, and a standard library are **not** part of
the language.

## Expressions

```thm
1 + 2 * 3
12.5 / 2
(1 + 2) * 3
not false
!false
a != b
```

Both `not x` and `!x` are logical negation; `!=` is the inequality operator.

English digits (`0`–`9`) and Bangla digits (`০`–`৯`) are both accepted in
integer and decimal literals. A numeric literal uses one digit set, and an
expression cannot mix the two sets: `১ + ৩` and `1 + 2` are valid, while
`1 + ৩` is a syntax error. The digit set resets at a statement boundary.

## Variables and types

```thm
x = 10
name:string = "Thm"
items = [1, 2, 3]
payload = bytes([0, 65, 255])
person = {"name": "Sobuj", নাম: "সবুজ"}
person.name
person["নাম"]
person.name = "Grace"
```

## Identifier characters

Identifiers use either the ASCII identifier rules or the Bengali identifier
rules; a single identifier cannot mix ASCII letters with Bengali letters.

- English identifiers start with an ASCII letter or `_` and may continue with
  ASCII letters, digits, or `_`.
- Bengali identifiers may use Bengali letters, Bengali combining marks after
  a letter, Bengali digits, ASCII digits, and `_`. A Bengali combining mark
  cannot start an identifier.
- Bengali identifiers do not accept ZWJ/U+200D, ZWNJ/U+200C, Arabic or
  Chinese characters, emoji, punctuation, or non-Bengali combining marks.
- Bengali identifiers cannot mix ASCII letters with Bengali characters.
  ASCII digits and `_` remain allowed in a Bengali identifier.

Dictionary entries may be accessed with brackets or with dot notation.
`d.name` first checks real dictionary methods (`get`, `keys`, ...) and then
falls back to the dictionary key `"name"`; a missing key raises `AttributeError`.
`d["name"]` behaves as before.

`bytes()` creates immutable binary data. It accepts a non-negative length
(filled with zero bytes), a string (encoded as UTF-8), bytes, or an iterable
of integers from 0 through 255. Bytes are indexed and iterated as integers;
slicing, concatenation, and repetition return bytes.

## Type aliases (`typedef`)

```thm
typedef colors = "red" | "green" | "blue"
typedef u = {name:str, age:int, lang:["python", "javascript"], fav_color:"red" | "green"}
typedef users = list[u]
typedef mylist = list[int] | list[float]
typedef ls = ["sobuj", "masum", "juyel"]
typedef intCallBack = func():int do{}
typedef mystr = str

func pick(c: colors) -> colors do { return c }
```

A `typedef` name can be used in parameter and variable annotations. The right
hand side is any type expression:

- built-in and user types: `int`, `str`, `list[int]`, `dict[str, int]`, `User`
- unions: `int | str | none`
- literal values: `"red" | "green"`, `1 | 2 | 3`, `true | false`
- literal lists: `["sobuj", "masum"]` (a value must be one of the listed
  values; a list value's elements must all be listed)
- object types: `{name:str, age:int}` (a dict containing these keys with
  matching value types)
- function types: `func(a:int):int do{}` (any callable matches)

## Functions

```thm
func add(a:int, b:int):int do {
    return a + b
}

ফাংশন যোগ(ক:int, খ:int):int কর {
    ফেরত ক + খ
}

double = func(value) do {
    return value * 2
}
double(4)
```

Anonymous functions use the same block body and parameter rules as named
functions. They can be assigned, returned, or passed as arguments. The old
`lambda x: expression` form is not part of Thm.

Parameter forms: positional parameters with optional defaults, `*args`
(variadic positional), a bare `*` (keyword-only separator), keyword-only
parameters with optional defaults, and `**kwargs`. Positional-only parameters
(`/`) are not part of Thm and are rejected with a syntax error. `**kwargs`
must be unique and last.

```thm
func f(a, b=2, *rest, *, key=1, **kw) do {
    return a
}
f(1, *[2, 3], 4, key=5)
f(x=1, **{"b": 2})
```

Call arguments may be positional, `name=value`, `*iterable` and `**mapping`.
`*iterable` is expanded in source order (so `f(*xs, 10)` is valid); a plain
positional argument may not follow a keyword argument or `**mapping`.
Duplicate keyword names (including ones introduced by `**mapping`) are a
`TypeError`.

## Classes

```thm
class A do {
    func __init__(self) do {
        pass
    }
}

শ্রেণি গ(B) কর {
    ফাংশন __init__(নিজ) কর {
        সুপার().__init__()
    }
}
```

A class body is not a function: `return` directly inside a class body is a
semantic error, while `return` inside a method is fine.

## Control flow

```thm
if x > 10 do {
    pass
} else do {
    pass
}

যদি ক > 10 কর {
    প্রচলিত
} অন্যথায় কর {
    প্রচলিত
}
```

`break` exits the nearest loop or switch; `continue` applies only to loops.
A function declared inside a loop/switch does not inherit the outer loop or
switch context.

## Switch / case

JavaScript-style switch with parentheses around the controlling expression,
`case value:` labels and an optional `default:` (at most once). The switch
body may use either `{ ... }` or `do { ... }`. After a `case:` or `default:`
label, write statements directly or use a `do { ... }` block.
`case` and `default` are reserved words and cannot be used as bare identifiers.
Bangla spellings are also accepted: `নির্বাচন` or `সুইচ`, `ক্ষেত্র` or `কেস`,
and `ডিফল্ট` or `পূর্বনির্ধারিত`.

```thm
switch (status) {
    case 200:
        print("OK")
        break
    case 404:
        print("Not found")
        break
    default:
        print("Unknown")
}
```

The controlling expression is evaluated once. Case expressions are evaluated
in source order until one matches using Thm equality. Execution then falls
through clause by clause (JavaScript semantics) until `break` or the end of
the switch. If no case matches, the `default` clause runs (if present).
`case`/`default` labels must be direct children of the switch body; empty
clause bodies are allowed.

## Loops

```thm
while x > 0 do {
    x = x - 1
}

for item in [1, 2, 3] do {
    print(item)
}
```

`for` over a generator pulls one item per iteration (lazy).

## Generators

```thm
func counter(n) do {
    i = 0
    while i < n do {
        yield i
        i = i + 1
    }
}

g = counter(3)
next(g)        # 0
g.send(10)     # resumes; the sent value becomes the result of `yield`
g.close()      # runs pending finally blocks and returns none
for value in g do {
    print(value)
}
```

`yield value` and `yield from iterable` are only valid inside a function.
A generator function returns a suspended generator without running its body;
`next()`/`g.send(v)`/`g.close()` and `for` drive it lazily. Sending a non-none
value before the first yield raises `TypeError`. `close()` runs pending
`finally` blocks. Generator `throw()` is not implemented. A `return` inside a
generator finishes it (the value is available as the `yield from` result).

## Comprehensions

```thm
squares = [x * x for x in [1, 2, 3] if x > 1]
unique = {x for x in [1, 1, 2]}
table = {k: k * k for k in [1, 2, 3]}
lazy = (x + 1 for x in [1, 2, 3])
```

List, set and dict comprehensions plus generator expressions are supported,
with multiple `for` clauses and `if` filters. The comprehension variable lives
in the comprehension's own scope and does not leak.

## Global and nonlocal

```thm
x = 1
func change() do {
    global x
    x = 42
}

func outer() do {
    y = 1
    func inner() do {
        nonlocal y
        y = 7
    }
    inner()
    return y
}
```

`global` writes into the module scope; `nonlocal` mutates the nearest
enclosing function scope. `nonlocal` at module scope is a semantic error.

## Imports and exceptions

```thm
import file.y
from some import x as y
from . import sibling
from .sub import name
from ..pkg import name
from pkg import *
```

An importable package directory containing `__init__.thm` executes that file
as the package module. A directory without an initializer is also importable
as an empty namespace package, allowing its child modules to be imported.
Relative imports use the current module's directory for `.` and walk to a
parent package for each additional dot. Every parent must contain
`__init__.thm`, so a relative import cannot climb above the package root.
`-I` adds roots for absolute imports and does not change a module's relative
package.

Imports are cached by resolved absolute file path and execute once; a circular
import is a deterministic `ImportError`; a module that fails during
initialization is not left in the cache.

```thm
try do {
    raise ValueError("hahaha")
} except ValueError as e do {
    write(e)
} finally do {
    pass
}
```

## Diagnostics

Source locations use 1-based line and column numbers. Columns count UTF-8
bytes, so a multi-byte identifier occupies multiple column positions. CRLF and
LF source files report the same line numbers.

## Not part of Thm

- No Python `with` statement, no `with open(...)`, no `open()` built-in, and
  no file-I/O standard library modules.
- `async` / `await` are parsed but not enabled; async functions and async
  `for` are rejected by the semantic validator.
- `match`/`case` pattern matching is not implemented (`case` belongs to
  switch).
