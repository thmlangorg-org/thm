#
# Lexical scopes for Thm.
#
# A scope is a GC-managed chain of environments: every function call, class
# body, module and block that introduces its own namespace gets a fresh
# Environment whose `parent` points at the enclosing one. Because the chain is
# made of `ref` objects, a closure that captures an environment keeps it alive
# for as long as the function value exists - no raw pointers, no manual
# lifetime management.
#
# Lookup/assignment walk the chain towards the module (root) environment.
# `setLocal` only touches the current namespace and is used for parameters and
# loop variables (lexical shadowing).
#

import std/tables
from ../parser/value import Value, share

type
    Environment* = ref object of RootObj
        values*: OrderedTable[string, Value]
        parent*: Environment
        ## root (module) scope, kept explicit for `global`
        isRoot*: bool
        globalNames*: Table[string, bool]
        nonlocalNames*: Table[string, bool]

proc newEnvironment*(parent: Environment): Environment =
    Environment(values: initOrderedTable[string, Value](), parent: parent,
                isRoot: parent == nil, globalNames: initTable[string, bool](),
                nonlocalNames: initTable[string, bool]())

proc newEnvironment*(): Environment =
    Environment(values: initOrderedTable[string, Value](), parent: nil,
                isRoot: true, globalNames: initTable[string, bool](),
                nonlocalNames: initTable[string, bool]())

proc root*(environment: Environment): Environment =
    var current: Environment = environment
    while current.parent != nil:
        current = current.parent
    current

proc define*(environment: Environment, name: string, value: Value) =
    ## Binds `name` in this scope, replacing a previous binding.
    environment.values[name] = share(value)

proc setLocal*(environment: Environment, name: string, value: Value) =
    environment.define(name, value)

proc lookup*(environment: Environment, name: string): tuple[found: bool,
        value: Value] =
    var current: Environment = environment
    while current != nil:
        if name in current.values:
            return (true, share(current.values[name]))
        current = current.parent
    (false, default(Value))

proc `[]`*(environment: Environment, name: string): Value =
    ## Compatibility lookup used by embedders and tests.
    let found = environment.lookup(name)
    if not found.found:
        raise newException(KeyError, "name '" & name & "' is not defined")
    found.value

proc contains*(environment: Environment, name: string): bool =
    environment.lookup(name).found

proc assign*(environment: Environment, name: string, value: Value): bool =
    ## Assigns to an existing binding in the nearest enclosing scope.
    var current: Environment = environment
    while current != nil:
        if name in current.values:
            current.values[name] = share(value)
            return true
        current = current.parent
    false

proc assignGlobal*(environment: Environment, name: string, value: Value) =
    environment.root().define(name, value)

proc declareGlobal*(environment: Environment, name: string) =
    environment.globalNames[name] = true

proc declareNonlocal*(environment: Environment, name: string) =
    environment.nonlocalNames[name] = true

proc assignNonlocal*(environment: Environment, name: string, value: Value): bool =
    var current = environment.parent
    while current != nil and not current.isRoot:
        if name in current.values:
            current.values[name] = share(value)
            return true
        current = current.parent
    false

proc parentOf*(environment: Environment): Environment =
    environment.parent
