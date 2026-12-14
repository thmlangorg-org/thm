import std/tables
from ../parser/ast import Value

type
    Environment* = object
        values*: Table[string, Value]
        parent*: ptr Environment

proc newEnvironment*(parent: ptr Environment = nil): Environment =
    Environment(values: initTable[string, Value](), parent: parent)

proc define*(environment: var Environment, name: string, value: Value) =
    environment.values[name] = value

proc lookup*(environment: Environment, name: string): tuple[found: bool, value: Value] =
    var current = addr environment
    while not current.isNil:
        if name in current[].values:
            return (true, current[].values[name])
        current = current[].parent
    (false, default(Value))

proc assign*(environment: var Environment, name: string, value: Value): bool =
    var current = addr environment
    while not current.isNil:
        if name in current[].values:
            current[].values[name] = value
            return true
        current = current[].parent
    false
