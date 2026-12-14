# Thm Syntax

## Expressions

```thm
1 + 2 * 3
12.5 / 2
(1 + 2) * 3
!false
```

## Variables and types

```thm
x = 10
name:string = "Thm"
items = [1, 2, 3]
person = {"name": "Sobuj", নাম: "সবুজ"}
person.name
person["নাম"]
```

## Functions

```thm
func add(a:int, b:int):int do {
    return a + b
}

ফাংশন যোগ(ক:int, খ:int):int কর {
    ফেরত ক + খ
}
```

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

## Imports and exceptions

```thm
import file.y
from some import x as y

try do {
    raise ValueError("hahaha")
} except ValueError as e do {
    write(e)
} finally do {
    pass
}
```
