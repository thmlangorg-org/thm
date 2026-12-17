#
# Whole-program static analysis for Thm, shared by the language server.
#
# The analyzer walks the AST produced by the parser, follows imports with the
# same resolution rules as the interpreter, infers types from literals,
# annotations, class members, function signatures and collection methods, and
# records every symbol definition and usage. It never executes user code and
# never raises on malformed programs: incomplete or invalid modules simply
# yield less precise information.
#
import std/[tables, sets, strutils, os, options, sequtils, algorithm]
import ../parser/[ast, lexer, parser, token]
import ../loader/loader as thmLoader

type
    TypeKind* = enum
        tkUnknown, tkNone, tkInt, tkFloat, tkStr, tkBool, tkList, tkDict,
        tkTuple, tkSet, tkFunction, tkClass, tkInstance, tkModule, tkType,
        tkGenerator, tkUnion, tkAny

    TypeRef* = ref object
        kind*: TypeKind
        name*: string
        ## element type for list/set/generator; key type for dict
        elementType*: TypeRef
        ## value type for dict
        valueType*: TypeRef
        ## positional element types for tuple
        elementTypes*: seq[TypeRef]
        ## known literal dict keys, in insertion order
        keys*: seq[string]
        keyTypes*: seq[TypeRef]
        valueTypes*: seq[TypeRef]
        ## union alternatives
        members*: seq[TypeRef]
        ## function signature
        parameters*: seq[Parameter]
        returnType*: TypeRef
        ## module identity for module types
        modulePath*: string

    SymbolKind* = enum
        skVariable, skFunction, skClass, skParameter, skModule, skTypeAlias,
        skImport, skLoopVar, skBuiltin, skMethod, skField

    Symbol* = ref object
        name*: string
        kind*: SymbolKind
        typeRef*: TypeRef
        annotation*: string
        returnAnnotation*: string
        originUri*: string
        originPath*: string
        originScope*: Scope
        line*: int
        column*: int
        endLine*: int
        endColumn*: int
        ## function signature
        parameters*: seq[Parameter]
        returnType*: TypeRef
        ## class members (methods, properties, instance attributes)
        members*: OrderedTable[string, Symbol]
        bases*: seq[string]
        baseSymbols*: seq[Symbol]
        ## module identity
        modulePath*: string
        moduleName*: string
        moduleExports*: OrderedTable[string, Symbol]
        ## import alias target
        aliasOf*: Symbol
        isMethod*: bool
        isMethodSelf*: bool
        isStatic*: bool
        isClassMethod*: bool
        isProperty*: bool
        isGenerator*: bool
        documentation*: string

    ScopeKind* = enum
        scModule, scClass, scFunction, scBlock

    Scope* = ref object
        parent*: Scope
        symbols*: Table[string, Symbol]
        kind*: ScopeKind
        startLine*: int
        startColumn*: int
        endLine*: int
        endColumn*: int

    ModuleInfo* = ref object
        uri*: string
        path*: string
        name*: string
        source*: string
        tokens*: seq[Token]
        moduleScope*: Scope
        exports*: OrderedTable[string, Symbol]
        statements*: seq[Expr]
        scopes*: seq[Scope]
        globalsDeclared*: HashSet[string]

    UseRecord* = object
        uri*: string
        name*: string
        line*, column*, endLine*, endColumn*: int
        symbol*: Symbol
        isDefinition*: bool

    Analysis* = ref object
        modules*: Table[string, ModuleInfo]
        byPath*: Table[string, ModuleInfo]
        byName*: Table[string, ModuleInfo]
        loader*: ModuleLoader
        builtins*: Table[string, Symbol]
        uses*: seq[UseRecord]
        loading*: HashSet[string]
        ## every class defined in any analyzed module, by name
        classes*: Table[string, Symbol]

    CompletionItem* = object
        label*: string
        kind*: int
        detail*: string
        documentation*: string

    SignatureInfo* = object
        label*: string
        parameters*: seq[string]

    DocumentSymbolInfo* = object
        name*: string
        kind*: int
        line*: int
        column*: int
        endLine*: int
        endColumn*: int
        children*: seq[DocumentSymbolInfo]

    QueryResult* = object
        completions*: seq[CompletionItem]
        hover*: string
        hasHoverRange*: bool
        hoverLine*, hoverColumn*, hoverEndLine*, hoverEndColumn*: int
        definition*: Option[tuple[uri: string, line, column, endLine, endColumn: int]]
        references*: seq[tuple[uri: string, line, column, endLine, endColumn: int]]
        signature*: Option[SignatureInfo]
        activeParameter*: int
        symbols*: seq[DocumentSymbolInfo]

const keywordWords* = [
    "and", "as", "async", "await", "break", "case", "class", "continue",
    "default", "do", "elif", "else", "except", "false", "finally", "for",
    "from", "func", "global", "if", "import", "in", "is", "none",
    "nonlocal", "not", "or", "pass", "raise", "return", "static", "staticfunc", "super",
    "switch", "true", "try", "typedef", "while", "yield",
    "এবং", "অন্যথায়", "অবশেষ", "আনয়ন", "উত্থাপন", "কর", "করো",
    "চালিয়ে", "চালিয়ে_যাও", "চলো", "চেষ্টা", "জন্য", "যদি", "যেমন",
    "যতক্ষণ", "যখন", "ক্লাস", "শ্রেণি", "শ্রেনি", "শূন্য", "শুন্য", "সত্য", "সুপার",
    "ধরন", "ধরা", "না", "নহলে", "প্রয়োগ", "প্রচলিত", "ফাংশন", "ফেরত",
    "ফিরত", "বৈশ্বিক", "ভাঙ", "ভাঙা", "মধ্যে", "মধ্যেনয়", "মিথ্যা",
    "হয়", "হয়না", "অপেক্ষা", "অপেক্ষিত", "সমকালীন",
    "টাইপ", "স্থির", "সুইচ", "নির্বাচন", "কেস", "ক্ষেত্র", "ডিফল্ট",
    "পূর্বনির্ধারিত"
]

const builtinFunctionNames* = [
    "print", "write", "দেখাও", "len", "str", "repr", "int", "float", "bool",
    "type", "isinstance", "abs", "round", "min", "max", "sum", "sorted",
    "enumerate", "zip", "any", "all", "reversed", "list", "tuple", "set",
    "range", "id", "callable", "hash", "next", "iter", "getattr", "hasattr",
    "setattr"
]

const exceptionNames* = [
    "Exception", "ValueError", "TypeError", "NameError", "AttributeError",
    "IndexError", "KeyError", "RuntimeError", "ZeroDivisionError", "ImportError",
    "StopIteration", "SyntaxError", "IndentationError"
]

# ---- type constructors and helpers -----------------------------------------

proc unknownType*(): TypeRef = TypeRef(kind: tkUnknown)
proc noneType*(): TypeRef = TypeRef(kind: tkNone)
proc anyType*(): TypeRef = TypeRef(kind: tkAny)
proc intType*(): TypeRef = TypeRef(kind: tkInt)
proc floatType*(): TypeRef = TypeRef(kind: tkFloat)
proc strType*(): TypeRef = TypeRef(kind: tkStr)
proc boolType*(): TypeRef = TypeRef(kind: tkBool)
proc listType*(element: TypeRef = nil): TypeRef =
    TypeRef(kind: tkList, elementType: if element.isNil: unknownType() else: element)
proc dictType*(key: TypeRef = nil, value: TypeRef = nil): TypeRef =
    TypeRef(kind: tkDict,
            elementType: if key.isNil: unknownType() else: key,
            valueType: if value.isNil: unknownType() else: value)
proc tupleType*(elements: seq[TypeRef]): TypeRef =
    TypeRef(kind: tkTuple, elementTypes: elements)
proc setType*(element: TypeRef = nil): TypeRef =
    TypeRef(kind: tkSet, elementType: if element.isNil: unknownType() else: element)
proc functionType*(parameters: seq[Parameter] = @[],
                   returnType: TypeRef = nil): TypeRef =
    TypeRef(kind: tkFunction, parameters: parameters,
            returnType: if returnType.isNil: unknownType() else: returnType)
proc classType*(name: string): TypeRef =
    TypeRef(kind: tkClass, name: name)
proc instanceType*(name: string): TypeRef =
    TypeRef(kind: tkInstance, name: name)
proc moduleType*(name, path: string): TypeRef =
    TypeRef(kind: tkModule, name: name, modulePath: path)
proc typeType*(target: TypeRef): TypeRef =
    TypeRef(kind: tkType, name: target.name, elementType: target,
            returnType: target)
proc generatorType*(element: TypeRef = nil): TypeRef =
    TypeRef(kind: tkGenerator, elementType: if element.isNil: unknownType() else: element)

proc unionType*(members: seq[TypeRef]): TypeRef =
    var flat: seq[TypeRef] = @[]
    for member in members:
        if member.isNil or member.kind in {tkUnknown, tkAny}: continue
        if member.kind == tkUnion:
            for inner in member.members:
                if not flat.contains(inner): flat.add(inner)
        elif not flat.contains(member):
            flat.add(member)
    if flat.len == 0: return unknownType()
    if flat.len == 1: return flat[0]
    TypeRef(kind: tkUnion, members: flat)

proc coalesce(a, b: TypeRef): TypeRef =
    if a.isNil or a.kind == tkUnknown: return b
    if b.isNil or b.kind == tkUnknown: return a
    if a.kind == tkAny or b.kind == tkAny: return anyType()
    if a.kind == b.kind and a.name == b.name:
        case a.kind
        of tkInt, tkFloat, tkStr, tkBool, tkNone:
            return a
        of tkList, tkSet, tkGenerator:
            return TypeRef(kind: a.kind, elementType: coalesce(a.elementType, b.elementType))
        of tkDict:
            var merged = dictType(coalesce(a.elementType, b.elementType),
                                  coalesce(a.valueType, b.valueType))
            merged.keys = a.keys
            merged.keyTypes = a.keyTypes
            merged.valueTypes = a.valueTypes
            if b.keys.len > 0:
                for index, key in b.keys:
                    let existing = merged.keys.find(key)
                    if existing >= 0:
                        merged.keyTypes[existing] = coalesce(merged.keyTypes[existing],
                                                             b.keyTypes[index])
                        merged.valueTypes[existing] = coalesce(merged.valueTypes[existing],
                                                               b.valueTypes[index])
                    else:
                        merged.keys.add(key)
                        merged.keyTypes.add(b.keyTypes[index])
                        merged.valueTypes.add(b.valueTypes[index])
            elif merged.keys.len == 0:
                return merged
            # If either side has no per-key information the other side's value
            # type is not combined into every key; only the overall type is.
            return merged
        of tkTuple:
            if a.elementTypes.len == b.elementTypes.len:
                var elements: seq[TypeRef] = @[]
                for index in 0 ..< a.elementTypes.len:
                    elements.add(coalesce(a.elementTypes[index], b.elementTypes[index]))
                return tupleType(elements)
            return a
        of tkClass, tkInstance, tkModule, tkType, tkFunction:
            return a
        else:
            discard
    if a.kind in {tkInt, tkFloat} and b.kind in {tkInt, tkFloat}:
        return unionType(@[a, b])
    if a.kind == tkUnion:
        return unionType(a.members & @[b])
    if b.kind == tkUnion:
        return unionType(@[a] & b.members)
    unionType(@[a, b])

proc displayName*(t: TypeRef): string =
    if t.isNil: return "unknown"
    case t.kind
    of tkUnknown: "unknown"
    of tkAny: "any"
    of tkNone: "none"
    of tkInt: "int"
    of tkFloat: "float"
    of tkStr: "str"
    of tkBool: "bool"
    of tkList:
        if t.elementType.isNil or t.elementType.kind in {tkUnknown, tkAny}: "list"
        else: "list[" & displayName(t.elementType) & "]"
    of tkDict:
        if t.keys.len > 0:
            var parts: seq[string] = @[]
            for key in t.keys:
                if key notin parts: parts.add(key)
            return "dict{" & parts.join(", ") & "}"
        if t.elementType.isNil or t.elementType.kind in {tkUnknown, tkAny}:
            if t.valueType.isNil or t.valueType.kind in {tkUnknown, tkAny}: "dict"
            else: "dict[str, " & displayName(t.valueType) & "]"
        elif t.valueType.isNil or t.valueType.kind in {tkUnknown, tkAny}:
            "dict[" & displayName(t.elementType) & ", any]"
        else: "dict[" & displayName(t.elementType) & ", " & displayName(t.valueType) & "]"
    of tkTuple:
        if t.elementTypes.len == 0: "tuple"
        else: "tuple[" & t.elementTypes.mapIt(displayName(it)).join(", ") & "]"
    of tkSet:
        if t.elementType.isNil or t.elementType.kind in {tkUnknown, tkAny}: "set"
        else: "set[" & displayName(t.elementType) & "]"
    of tkFunction: "function"
    of tkClass: t.name
    of tkInstance: t.name
    of tkModule: "module " & t.name
    of tkType:
        if t.name.len == 0: "type" else: "type[" & t.name & "]"
    of tkGenerator: "generator"
    of tkUnion:
        if t.members.len == 0: return "unknown"
        var parts: seq[string] = @[]
        for member in t.members:
            let text = displayName(member)
            if text notin parts: parts.add(text)
        parts.join(" | ")

proc annotationType(text: string): TypeRef =
    ## Converts a type annotation string (`list[int | str]`, `dict[str, User]`)
    ## into a TypeRef. Class names remain unresolved class references until the
    ## analyzer resolves them against a scope.
    let source = text.strip
    if source.len == 0: return unknownType()

    proc splitTop(expression: string, delimiter: char): seq[string] =
        var depth = 0
        var inString = false
        var escaped = false
        var current = ""
        for ch in expression:
            if inString:
                current.add(ch)
                if escaped: escaped = false
                elif ch == '\\': escaped = true
                elif ch == '"': inString = false
                continue
            if ch == '"':
                inString = true
                current.add(ch)
                continue
            if ch in {'[', '(', '{'}: inc depth
            elif ch in {']', ')', '}'}: dec depth
            if ch == delimiter and depth == 0:
                result.add(current)
                current = ""
            else:
                current.add(ch)
        result.add(current)

    let unionParts = splitTop(source, '|')
    if unionParts.len > 1:
        var members: seq[TypeRef] = @[]
        for part in unionParts: members.add(annotationType(part))
        return unionType(members)
    let atom = source.strip
    if atom.len >= 2 and atom[0] == '(' and atom[^1] == ')':
        return annotationType(atom[1 .. ^2])
    if atom.len >= 2 and atom[0] == '{' and atom[^1] == '}':
        ## Object type `{name:str, age:int}`: described as a typed dict.
        var result = dictType(strType(), unknownType())
        for field in splitTop(atom[1 .. ^2], ','):
            let colon = field.find(':')
            if colon <= 0: continue
            var fieldName = field[0 ..< colon].strip()
            if fieldName.len >= 2 and fieldName[0] == '"' and fieldName[^1] == '"':
                fieldName = fieldName[1 .. ^2]
            result.keys.add(fieldName)
            result.keyTypes.add(strType())
            result.valueTypes.add(annotationType(field[colon + 1 .. ^1]))
        if result.keys.len > 0:
            return result
        return TypeRef(kind: tkDict)
    if atom.len >= 2 and atom[0] == '[' and atom[^1] == ']':
        ## Literal list type `["a", "b"]`: a list of the listed values.
        return TypeRef(kind: tkList, elementType: unknownType())
    if atom.startsWith("func("):
        return TypeRef(kind: tkFunction)
    if atom.len >= 2 and atom[0] == '"' and atom[^1] == '"':
        return strType()
    if atom in ["true", "false"]:
        return boolType()
    let bracket = atom.find('[')
    if bracket > 0 and atom[^1] == ']':
        let base = atom[0 ..< bracket].strip
        let inner = atom[bracket + 1 .. ^2]
        var args: seq[TypeRef] = @[]
        for part in splitTop(inner, ','):
            if part.strip.len > 0: args.add(annotationType(part))
        case base
        of "list", "List":
            return listType(if args.len > 0: args[0] else: unknownType())
        of "dict", "Dict":
            return dictType(if args.len > 0: args[0] else: unknownType(),
                            if args.len > 1: args[1] else: unknownType())
        of "set", "Set":
            return setType(if args.len > 0: args[0] else: unknownType())
        of "tuple", "Tuple":
            return tupleType(args)
        of "type", "Type":
            if args.len > 0: return typeType(args[0])
            return TypeRef(kind: tkType)
        of "Optional":
            if args.len > 0: return unionType(@[args[0], noneType()])
            return unknownType()
        of "Union":
            return unionType(args)
        else:
            let classRef = classType(base)
            classRef.members = args
            return classRef
    case atom
    of "int": intType()
    of "float": floatType()
    of "str": strType()
    of "bool": boolType()
    of "none", "None": noneType()
    of "list", "List": TypeRef(kind: tkList)
    of "dict", "Dict": TypeRef(kind: tkDict)
    of "tuple", "Tuple": TypeRef(kind: tkTuple)
    of "set", "Set": TypeRef(kind: tkSet)
    of "function", "callable", "Callable": TypeRef(kind: tkFunction)
    of "type", "Type": TypeRef(kind: tkType)
    of "any", "Any", "object": anyType()
    else: classType(atom)

proc dictLookupType(t: TypeRef, key: string): TypeRef =
    if t.isNil or t.kind != tkDict: return unknownType()
    for index, existing in t.keys:
        if existing == key:
            if index < t.valueTypes.len: return t.valueTypes[index]
    if t.valueType.isNil or t.valueType.kind == tkUnknown:
        return unknownType()
    t.valueType

proc dictKeyTypeFor(t: TypeRef, key: string): TypeRef =
    if t.isNil or t.kind != tkDict: return strType()
    for index, existing in t.keys:
        if existing == key:
            if index < t.keyTypes.len: return t.keyTypes[index]
    if t.elementType.isNil or t.elementType.kind == tkUnknown: strType()
    else: t.elementType

proc withDictEntry(t: TypeRef, key: string, valueType: TypeRef): TypeRef =
    var base = t
    if base.isNil or base.kind != tkDict:
        base = dictType(strType(), unknownType())
    result = dictType(base.elementType, base.valueType)
    result.keys = base.keys
    result.keyTypes = base.keyTypes
    result.valueTypes = base.valueTypes
    let existing = result.keys.find(key)
    if existing >= 0:
        result.valueTypes[existing] = coalesce(result.valueTypes[existing], valueType)
    else:
        result.keys.add(key)
        result.keyTypes.add(strType())
        result.valueTypes.add(valueType)

proc elementTypeOf(t: TypeRef): TypeRef =
    if t.isNil: return unknownType()
    case t.kind
    of tkList, tkSet, tkGenerator: t.elementType
    of tkDict: t.elementType
    of tkTuple:
        if t.elementTypes.len > 0: t.elementTypes[0] else: unknownType()
    of tkStr: strType()
    else: unknownType()

proc indexResultType(t: TypeRef, indexType: TypeRef): TypeRef =
    if t.isNil: return unknownType()
    case t.kind
    of tkList:
        if indexType.kind == tkInt: t.elementType
        elif indexType.kind == tkUnion and indexType.members.anyIt(it.kind == tkInt):
            t.elementType
        else: unknownType()
    of tkDict:
        if indexType.kind == tkStr and t.valueTypes.len > 0:
            t.valueType
        else:
            t.valueType
    of tkStr: strType()
    of tkTuple:
        if indexType.kind == tkInt: unknownType()
        else: unknownType()
    else: unknownType()

# ---- builtin methods ---------------------------------------------------------

type
    MethodInfo = object
        name: string
        params: seq[string]
        documentation: string

const
    listMethods = [
        MethodInfo(name: "append", params: @["item"], documentation: "Append an item to the end of the list."),
        MethodInfo(name: "extend", params: @["iterable"], documentation: "Extend the list with all items from an iterable."),
        MethodInfo(name: "insert", params: @["index", "item"], documentation: "Insert an item before the given index."),
        MethodInfo(name: "remove", params: @["item"], documentation: "Remove the first item equal to the argument."),
        MethodInfo(name: "pop", params: @["index"], documentation: "Remove and return the item at an index (default last)."),
        MethodInfo(name: "clear", params: @[], documentation: "Remove all items from the list."),
        MethodInfo(name: "copy", params: @[], documentation: "Return a shallow copy of the list."),
        MethodInfo(name: "sort", params: @["reverse"], documentation: "Sort the list in place; optional reverse flag."),
        MethodInfo(name: "reverse", params: @[], documentation: "Reverse the list in place."),
        MethodInfo(name: "index", params: @["value", "start", "stop"], documentation: "Return the index of the first occurrence."),
        MethodInfo(name: "count", params: @["value"], documentation: "Count occurrences of a value.")
    ]
    dictMethods = [
        MethodInfo(name: "keys", params: @[], documentation: "Return a list of the dictionary keys."),
        MethodInfo(name: "values", params: @[], documentation: "Return a list of the dictionary values."),
        MethodInfo(name: "items", params: @[], documentation: "Return a list of (key, value) pairs."),
        MethodInfo(name: "get", params: @["key", "default"], documentation: "Return the value for a key or a default."),
        MethodInfo(name: "setdefault", params: @["key", "default"], documentation: "Return the value for a key, inserting a default."),
        MethodInfo(name: "update", params: @["other"], documentation: "Update with entries from another dictionary."),
        MethodInfo(name: "pop", params: @["key", "default"], documentation: "Remove and return the value for a key."),
        MethodInfo(name: "clear", params: @[], documentation: "Remove all entries from the dictionary."),
        MethodInfo(name: "copy", params: @[], documentation: "Return a shallow copy of the dictionary.")
    ]
    strMethods = [
        MethodInfo(name: "lower", params: @[], documentation: "Return a lowercase copy of the string."),
        MethodInfo(name: "upper", params: @[], documentation: "Return an uppercase copy of the string."),
        MethodInfo(name: "strip", params: @["characters"], documentation: "Remove leading and trailing characters."),
        MethodInfo(name: "lstrip", params: @["characters"], documentation: "Remove leading characters."),
        MethodInfo(name: "rstrip", params: @["characters"], documentation: "Remove trailing characters."),
        MethodInfo(name: "replace", params: @["old", "new", "count"], documentation: "Replace occurrences of old with new."),
        MethodInfo(name: "split", params: @["separator"], documentation: "Split the string into a list of strings."),
        MethodInfo(name: "join", params: @["iterable"], documentation: "Join an iterable of strings using this separator."),
        MethodInfo(name: "find", params: @["sub", "start"], documentation: "Return the lowest index of a substring, or -1."),
        MethodInfo(name: "startswith", params: @["prefix"], documentation: "Check whether the string starts with a prefix."),
        MethodInfo(name: "endswith", params: @["suffix"], documentation: "Check whether the string ends with a suffix."),
        MethodInfo(name: "count", params: @["sub"], documentation: "Count non-overlapping occurrences of a substring.")
    ]
    tupleMethods = [
        MethodInfo(name: "count", params: @["value"], documentation: "Count occurrences of a value."),
        MethodInfo(name: "index", params: @["value"], documentation: "Return the index of the first occurrence.")
    ]
    setMethods = [
        MethodInfo(name: "add", params: @["item"], documentation: "Add an item to the set."),
        MethodInfo(name: "remove", params: @["item"], documentation: "Remove an item; raise KeyError when missing."),
        MethodInfo(name: "discard", params: @["item"], documentation: "Remove an item when present."),
        MethodInfo(name: "clear", params: @[], documentation: "Remove all items from the set."),
        MethodInfo(name: "copy", params: @[], documentation: "Return a shallow copy of the set."),
        MethodInfo(name: "union", params: @["other"], documentation: "Return the union with another set."),
        MethodInfo(name: "intersection", params: @["other"], documentation: "Return the intersection with another set."),
        MethodInfo(name: "difference", params: @["other"], documentation: "Return the difference with another set.")
    ]
    generatorMethods = [
        MethodInfo(name: "send", params: @["value"], documentation: "Resume the generator, sending a value into the yield."),
        MethodInfo(name: "close", params: @[], documentation: "Stop the generator and run pending finally blocks.")
    ]

proc builtinMethodsFor(kind: TypeKind): seq[MethodInfo] =
    case kind
    of tkList: @listMethods
    of tkDict: @dictMethods
    of tkStr: @strMethods
    of tkTuple: @tupleMethods
    of tkSet: @setMethods
    of tkGenerator: @generatorMethods
    else: @[]

proc builtinMethodReturn(t: TypeRef, name: string): TypeRef =
    case t.kind
    of tkList:
        case name
        of "pop": t.elementType
        of "copy": t
        of "index", "count": intType()
        of "append", "extend", "insert", "remove", "clear", "sort", "reverse": noneType()
        else: unknownType()
    of tkDict:
        case name
        of "keys": listType(strType())
        of "values": listType(t.valueType)
        of "items": listType(tupleType(@[strType(), t.valueType]))
        of "get", "setdefault", "pop": t.valueType
        of "update", "clear": noneType()
        of "copy": t
        else: unknownType()
    of tkStr:
        case name
        of "lower", "upper", "strip", "lstrip", "rstrip", "replace", "join": strType()
        of "split": listType(strType())
        of "find", "count": intType()
        of "startswith", "endswith": boolType()
        else: unknownType()
    of tkTuple:
        if name in ["count", "index"]: intType() else: unknownType()
    of tkSet:
        case name
        of "add", "remove", "discard", "clear": noneType()
        of "copy", "union", "intersection", "difference": t
        else: unknownType()
    of tkGenerator:
        if name == "send": t.elementType
        elif name == "close": noneType()
        else: unknownType()
    else: unknownType()

proc builtinMemberSymbol(t: TypeRef, name: string): Symbol =
    for entry in builtinMethodsFor(t.kind):
        if entry.name == name:
            var parameters: seq[Parameter] = @[]
            for parameter in entry.params:
                parameters.add(Parameter(name: parameter, typeName: "any"))
            return Symbol(name: name, kind: skMethod,
                          parameters: parameters,
                          typeRef: functionType(parameters, builtinMethodReturn(t, name)),
                          returnType: builtinMethodReturn(t, name),
                          isMethod: true, documentation: entry.documentation)
    nil

# ---- builtin globals -----------------------------------------------------------

proc makeParam(name: string, typeName = ""): Parameter =
    Parameter(name: name, typeName: typeName)

proc builtinSignature(name: string): tuple[params: seq[Parameter],
        returnType: TypeRef, documentation: string] =
    case name
    of "print":
        (@[makeParam("values"), makeParam("sep"), makeParam("end")], noneType(),
         "Print values to standard output.")
    of "write":
        (@[makeParam("values")], noneType(), "Write values to standard output without separators.")
    of "দেখাও":
        (@[makeParam("values")], noneType(), "Print values (Bangla alias of print).")
    of "len":
        (@[makeParam("object")], intType(), "Return the number of items in a container.")
    of "str":
        (@[makeParam("object")], strType(), "Return the string representation of a value.")
    of "repr":
        (@[makeParam("object")], strType(), "Return the quoted representation of a value.")
    of "int":
        (@[makeParam("value"), makeParam("base")], intType(), "Convert a value to int.")
    of "float":
        (@[makeParam("value")], floatType(), "Convert a value to float.")
    of "bool":
        (@[makeParam("value")], boolType(), "Convert a value to bool.")
    of "type":
        (@[makeParam("object")], TypeRef(kind: tkType), "Return the type name of a value as a string.")
    of "isinstance":
        (@[makeParam("object"), makeParam("classinfo")], boolType(),
         "Return true when the object is an instance of the class.")
    of "abs":
        (@[makeParam("value")], unknownType(), "Return the absolute value of a number.")
    of "round":
        (@[makeParam("value"), makeParam("ndigits")], unknownType(), "Round a number.")
    of "min", "max":
        (@[makeParam("values")], unknownType(), "Return the smallest/largest item.")
    of "sum":
        (@[makeParam("iterable"), makeParam("start")], unknownType(), "Sum the items of an iterable.")
    of "sorted":
        (@[makeParam("iterable"), makeParam("reverse")], listType(), "Return a sorted list.")
    of "enumerate":
        (@[makeParam("iterable"), makeParam("start")], listType(tupleType(@[intType(), unknownType()])),
         "Return (index, value) pairs.")
    of "zip":
        (@[makeParam("iterables")], listType(tupleType(@[])), "Zip iterables together.")
    of "any", "all":
        (@[makeParam("iterable")], boolType(), "Test truthiness of items.")
    of "reversed":
        (@[makeParam("sequence")], listType(), "Return a reversed list.")
    of "list":
        (@[makeParam("iterable")], listType(), "Create a list.")
    of "tuple":
        (@[makeParam("iterable")], TypeRef(kind: tkTuple), "Create a tuple.")
    of "set":
        (@[makeParam("iterable")], setType(), "Create a set.")
    of "range":
        (@[makeParam("start"), makeParam("stop"), makeParam("step")], listType(intType()),
         "Return a range of integers.")
    of "id":
        (@[makeParam("object")], intType(), "Return the identity of an object.")
    of "callable":
        (@[makeParam("object")], boolType(), "Return true when the object is callable.")
    of "hash":
        (@[makeParam("object")], intType(), "Return the hash of a value.")
    of "next":
        (@[makeParam("iterator"), makeParam("default")], unknownType(), "Return the next item of an iterator.")
    of "iter":
        (@[makeParam("iterable")], unknownType(), "Return an iterator for the iterable.")
    of "getattr":
        (@[makeParam("object"), makeParam("name"), makeParam("default")], unknownType(),
         "Return the value of an attribute.")
    of "hasattr":
        (@[makeParam("object"), makeParam("name")], boolType(), "Check whether an attribute exists.")
    of "setattr":
        (@[makeParam("object"), makeParam("name"), makeParam("value")], noneType(),
         "Set the value of an attribute.")
    else:
        (@[], unknownType(), "")

proc builtinReturnType(name: string): TypeRef =
    case name
    of "int": intType()
    of "float": floatType()
    of "str", "repr": strType()
    of "bool": boolType()
    of "len": intType()
    of "list", "sorted", "reversed", "range": listType()
    of "tuple": TypeRef(kind: tkTuple)
    of "set": setType()
    of "type": TypeRef(kind: tkType)
    else: unknownType()

proc createBuiltins(): Table[string, Symbol] =
    result = initTable[string, Symbol]()
    for name in builtinFunctionNames:
        let signature = builtinSignature(name)
        var typeRef = functionType(signature.params, signature.returnType)
        case name
        of "list": typeRef = listType()
        of "dict": typeRef = dictType()
        of "tuple": typeRef = TypeRef(kind: tkTuple)
        of "set": typeRef = setType()
        of "int", "float", "str", "bool":
            typeRef = instanceType(name)
        else: discard
        result[name] = Symbol(name: name, kind: skBuiltin, typeRef: typeRef,
                              parameters: signature.params,
                              returnType: signature.returnType,
                              documentation: signature.documentation,
                              originUri: "builtin://thm")
    for name in exceptionNames:
        var symbol = Symbol(name: name, kind: skClass,
                            typeRef: classType(name),
                            documentation: "Built-in exception class.")
        symbol.members = initOrderedTable[string, Symbol]()
        symbol.members["message"] = Symbol(name: "message", kind: skField,
                                           typeRef: strType())
        result[name] = symbol



# ---- analyzer -----------------------------------------------------------------

type
    Analyzer = object
        analysis: Analysis
        module: ModuleInfo
        ## current class whose body is being analyzed
        currentClass: Symbol
        currentFunction: Symbol
        ## instance attribute type table for the class (self.x = ...)
        instanceFields: Table[string, TypeRef]
        loopTypes: seq[TypeRef]

proc newScope(parent: Scope, kind: ScopeKind): Scope =
    Scope(parent: parent, symbols: initTable[string, Symbol](), kind: kind)

proc makeSymbol(analyzer: Analyzer, name: string, kind: SymbolKind,
                line, column, endLine, endColumn: int): Symbol =
    Symbol(name: name, kind: kind, originUri: analyzer.module.uri,
           originPath: analyzer.module.path, line: line, column: column,
           endLine: endLine, endColumn: endColumn,
           members: initOrderedTable[string, Symbol]())
proc makeSymbol(analyzer: Analyzer, name: string, kind: SymbolKind,
                typeRef: TypeRef, line, column, endLine, endColumn: int): Symbol =
    result = analyzer.makeSymbol(name, kind, line, column, endLine, endColumn)
    result.typeRef = typeRef

proc braceSpan(module: ModuleInfo, fromLine, fromColumn: int):
        tuple[found: bool, startLine, startColumn, endLine, endColumn: int] =
    ## Finds the first `{` at/after the position and returns the span up to
    ## the matching `}`. Used to give function/class/block scopes a range.
    var index = -1
    for i, token in module.tokens:
        if token.line > fromLine or (token.line == fromLine and token.column >= fromColumn):
            if token.kind == LBrace:
                index = i
                break
            if token.kind in {Func, Class, Newline, Semicolon, Eof} and
               (token.line > fromLine or token.kind in {Func, Class} and token.column > fromColumn):
                # stop scanning at the next declaration on a later line
                if token.line > fromLine: break
    if index < 0: return (false, 0, 0, 0, 0)
    var depth = 0
    for i in index ..< module.tokens.len:
        if module.tokens[i].kind == LBrace: inc depth
        elif module.tokens[i].kind == RBrace:
            dec depth
            if depth == 0:
                let openToken = module.tokens[index]
                let closeToken = module.tokens[i]
                return (true, openToken.line, openToken.column,
                        closeToken.endLine, closeToken.endCol)
    (false, 0, 0, 0, 0)

proc registerScope(analyzer: Analyzer, scope: Scope) =
    scope.startLine = 1
    scope.startColumn = 1
    if analyzer.module.tokens.len > 0:
        scope.endLine = analyzer.module.tokens[^1].endLine
        scope.endColumn = analyzer.module.tokens[^1].endCol
    else:
        scope.endLine = 1
        scope.endColumn = 1
    analyzer.module.scopes.add(scope)

proc setScopeSpan(analyzer: Analyzer, scope: Scope, line, column: int) =
    let span = braceSpan(analyzer.module, line, column)
    if span.found:
        scope.startLine = line
        scope.startColumn = column
        scope.endLine = span.endLine
        scope.endColumn = span.endColumn
    else:
        scope.startLine = line
        scope.startColumn = column
        scope.endLine = line
        scope.endColumn = 100000
    analyzer.module.scopes.add(scope)

proc define(scope: Scope, symbol: Symbol) =
    scope.symbols[symbol.name] = symbol

proc recordUse(analyzer: Analyzer, name: string, symbol: Symbol,
               line, column, endLine, endColumn: int, isDefinition = false) =
    if symbol.isNil: return
    analyzer.analysis.uses.add(UseRecord(uri: analyzer.module.uri, name: name,
                                         line: line, column: column,
                                         endLine: endLine, endColumn: endColumn,
                                         symbol: symbol, isDefinition: isDefinition))

proc resolveAliases(symbol: Symbol): Symbol =
    result = symbol
    var guard = 0
    while result != nil and result.aliasOf != nil and guard < 32:
        result = result.aliasOf
        inc guard

proc lookupScoped(analyzer: Analyzer, scope: Scope, name: string): Symbol =
    var cursor = scope
    while cursor != nil:
        if name in cursor.symbols: return cursor.symbols[name]
        cursor = cursor.parent
    if name in analyzer.module.moduleScope.symbols:
        return analyzer.module.moduleScope.symbols[name]
    if name in analyzer.analysis.builtins:
        return analyzer.analysis.builtins[name]
    nil

proc mergeInferred(declared, inferred: TypeRef): TypeRef =
    ## Combines a declared annotation with the inferred type of its initializer.
    ## The annotation wins where it is concrete; inferred structure (dict keys,
    ## element types) fills in what the annotation leaves open.
    if declared.isNil or declared.kind == tkUnknown: return inferred
    if inferred.isNil or inferred.kind == tkUnknown: return declared
    if declared.kind == tkDict and inferred.kind == tkDict:
        result = dictType(
            if declared.elementType.isNil or declared.elementType.kind in {tkUnknown, tkAny}:
                inferred.elementType else: declared.elementType,
            if declared.valueType.isNil or declared.valueType.kind in {tkUnknown, tkAny}:
                inferred.valueType else: declared.valueType)
        if inferred.keys.len > 0 and declared.valueTypes.len == 0:
            result.keys = inferred.keys
            result.keyTypes = inferred.keyTypes
            result.valueTypes = inferred.valueTypes
        else:
            result.keys = declared.keys
            result.keyTypes = declared.keyTypes
            result.valueTypes = declared.valueTypes
        return
    if declared.kind == tkList and inferred.kind == tkList:
        if declared.elementType.isNil or declared.elementType.kind in {tkUnknown, tkAny}:
            return listType(inferred.elementType)
        return declared
    if declared.kind == tkSet and inferred.kind == tkSet:
        if declared.elementType.isNil or declared.elementType.kind in {tkUnknown, tkAny}:
            return setType(inferred.elementType)
        return declared
    if declared.kind == tkTuple and inferred.kind == tkTuple and
       declared.elementTypes.len == 0:
        return inferred
    declared

proc resolveType(analyzer: var Analyzer, scope: Scope, t: TypeRef): TypeRef =
    if t.isNil: return unknownType()
    case t.kind
    of tkClass:
        let symbol = analyzer.lookupScoped(scope, t.name)
        if symbol != nil and symbol.kind == skClass:
            result = instanceType(t.name)
            result.members = t.members.mapIt(analyzer.resolveType(scope, it))
            return
        result = t
    of tkList, tkSet, tkGenerator:
        result = TypeRef(kind: t.kind, elementType: analyzer.resolveType(scope, t.elementType))
    of tkDict:
        result = dictType(analyzer.resolveType(scope, t.elementType),
                          analyzer.resolveType(scope, t.valueType))
        result.keys = t.keys
        result.keyTypes = t.keyTypes.mapIt(analyzer.resolveType(scope, it))
        result.valueTypes = t.valueTypes.mapIt(analyzer.resolveType(scope, it))
    of tkTuple:
        result = tupleType(t.elementTypes.mapIt(analyzer.resolveType(scope, it)))
    of tkUnion:
        result = unionType(t.members.mapIt(analyzer.resolveType(scope, it)))
    of tkType:
        if t.elementType != nil and t.elementType.kind notin {tkUnknown, tkNone}:
            result = typeType(analyzer.resolveType(scope, t.elementType))
        else:
            result = t
    else:
        result = t

proc classSymbolFor(analyzer: Analyzer, t: TypeRef, scope: Scope): Symbol =
    if t.isNil: return nil
    var target = t
    if target.kind == tkType and target.elementType != nil:
        target = target.elementType
    if target.kind == tkType: return nil
    if target.kind in {tkInstance, tkClass}:
        let symbol = analyzer.lookupScoped(scope, target.name)
        if symbol != nil and symbol.kind == skClass:
            return resolveAliases(symbol)
        if target.name in analyzer.analysis.classes:
            return resolveAliases(analyzer.analysis.classes[target.name])
        if target.name in analyzer.analysis.builtins:
            let builtin = analyzer.analysis.builtins[target.name]
            if builtin.kind == skClass: return builtin
    nil


proc walkMembers(candidate: Symbol, collected: var seq[Symbol],
                 visited: var HashSet[string]) =
    if candidate.isNil or candidate.kind != skClass or candidate.name in visited:
        return
    visited.incl(candidate.name)
    for member in candidate.members.values:
        collected.add(member)
    for base in candidate.baseSymbols:
        walkMembers(base, collected, visited)

proc classMembersList(klass: Symbol): seq[Symbol] =
    result = @[]
    if klass.isNil or klass.kind != skClass: return
    var visited = initHashSet[string]()
    walkMembers(klass, result, visited)

proc walkMemberByName(candidate: Symbol, name: string,
                      visited: var HashSet[string]): Symbol =
    if candidate.isNil or candidate.kind != skClass or candidate.name in visited:
        return nil
    visited.incl(candidate.name)
    if name in candidate.members:
        return candidate.members[name]
    for base in candidate.baseSymbols:
        let found = walkMemberByName(base, name, visited)
        if found != nil: return found
    nil

proc findMemberInClass(klass: Symbol, name: string): Symbol =
    if klass.isNil or klass.kind != skClass: return nil
    var visited = initHashSet[string]()
    walkMemberByName(klass, name, visited)

proc discoverSubmodules(analysis: Analysis, path, moduleName: string):
        seq[tuple[name, path: string]]

proc moduleFor(analyzer: Analyzer, t: TypeRef): ModuleInfo =
    if t.isNil or t.kind != tkModule: return nil
    if t.modulePath.len > 0:
        let found = analyzer.analysis.byPath.getOrDefault(t.modulePath)
        if found != nil: return found
    if t.name.len > 0 and t.name in analyzer.analysis.byName:
        return analyzer.analysis.byName[t.name]
    nil

proc memberSymbols(analyzer: Analyzer, t: TypeRef, scope: Scope): seq[Symbol] =
    result = @[]
    if t.isNil: return
    case t.kind
    of tkInstance, tkClass:
        let klass = analyzer.classSymbolFor(t, scope)
        if klass != nil:
            return classMembersList(klass)
        discard
    of tkType:
        if t.elementType != nil:
            let inner = t.elementType
            if inner.kind in {tkInstance, tkClass}:
                for symbol in analyzer.memberSymbols(inner, scope):
                    if symbol.kind in {skMethod, skClass}:
                        result.add(symbol)
    of tkModule:
        let foundModule = analyzer.moduleFor(t)
        if foundModule != nil:
            for entry in discoverSubmodules(analyzer.analysis, foundModule.path,
                                            foundModule.name):
                result.add(Symbol(name: entry.name, kind: skModule,
                    moduleName: foundModule.name & "." & entry.name,
                    modulePath: entry.path,
                    typeRef: moduleType(foundModule.name & "." & entry.name, entry.path)))
            for name in foundModule.exports.keys:
                result.add(foundModule.exports[name])
    of tkUnion:
        for member in t.members:
            for symbol in analyzer.memberSymbols(member, scope):
                if not result.anyIt(it.name == symbol.name):
                    result.add(symbol)
    of tkTuple:
        for index in 0 ..< t.elementTypes.len:
            result.add(Symbol(name: $index, kind: skField,
                              typeRef: t.elementTypes[index]))
        for entry in builtinMethodsFor(t.kind):
            result.add(builtinMemberSymbol(t, entry.name))
    of tkDict:
        for index, key in t.keys:
            let valueType = if index < t.valueTypes.len: t.valueTypes[index]
                            else: unknownType()
            result.add(Symbol(name: key, kind: skField, typeRef: valueType,
                              documentation: "dictionary key"))
        for entry in builtinMethodsFor(t.kind):
            result.add(builtinMemberSymbol(t, entry.name))
    of tkList, tkStr, tkSet, tkGenerator:
        for entry in builtinMethodsFor(t.kind):
            result.add(builtinMemberSymbol(t, entry.name))
    else:
        discard

proc memberSymbol(analyzer: Analyzer, t: TypeRef, name: string, scope: Scope): Symbol =
    if t.isNil: return nil
    case t.kind
    of tkInstance, tkClass:
        let klass = analyzer.classSymbolFor(t, scope)
        if klass != nil:
            return findMemberInClass(klass, name)
    of tkModule:
        let foundModule = analyzer.moduleFor(t)
        if foundModule != nil:
            if name in foundModule.exports:
                return foundModule.exports[name]
            for entry in discoverSubmodules(analyzer.analysis, foundModule.path,
                                            foundModule.name):
                if entry.name == name:
                    return Symbol(name: name, kind: skModule,
                        moduleName: foundModule.name & "." & name,
                        modulePath: entry.path,
                        typeRef: moduleType(foundModule.name & "." & name, entry.path),
                        members: initOrderedTable[string, Symbol]())
        return nil
    of tkUnion:
        for member in t.members:
            let found = analyzer.memberSymbol(member, name, scope)
            if found != nil: return found
        return nil
    of tkType:
        if t.elementType != nil:
            let inner = t.elementType
            if inner.kind in {tkInstance, tkClass}:
                return analyzer.memberSymbol(inner, name, scope)
            let builtin = analyzer.analysis.builtins.getOrDefault(inner.displayName)
            if builtin != nil and builtin.kind == skClass and name in builtin.members:
                return builtin.members[name]
        return nil
    of tkDict:
        for index, key in t.keys:
            if key == name:
                let valueType = if index < t.valueTypes.len: t.valueTypes[index]
                                else: unknownType()
                return Symbol(name: key, kind: skField, typeRef: valueType)
        return builtinMemberSymbol(t, name)
    of tkList, tkStr, tkTuple, tkSet, tkGenerator:
        return builtinMemberSymbol(t, name)
    else:
        discard
    nil

proc resolveImportPath(analysis: Analysis, moduleName: string, level: int,
                       importer: ModuleInfo): string =
    if moduleName.len > 0 and level == 0 and moduleName in analysis.byName:
        return analysis.byName[moduleName].path
    var directory = ""
    if importer != nil and importer.path.len > 0:
        directory = parentDir(importer.path)
    elif importer != nil and importer.uri.startsWith("file://"):
        directory = parentDir(importer.uri[7 .. ^1])
    if level > 0:
        var packageDir = directory
        if importer != nil and importer.path.len > 0 and
           splitFile(importer.path).name != "__init__":
            if not fileExists(directory / "__init__.thm"):
                return ""
        for ignored in 1 ..< level:
            packageDir = parentDir(packageDir)
        return analysis.loader.resolveRelative(moduleName, packageDir)
    analysis.loader.resolve(moduleName, directory)


proc uriToPath(uri: string): string =
    if uri.startsWith("file://"): uri[7 .. ^1] else: ""

proc analyzeModule*(analysis: Analysis, module: ModuleInfo)
proc parseSource(result: ModuleInfo, source: string) =
    ## Lexes and parses `source` into the module record, recovering the longest
    ## valid prefix so incomplete documents still yield helpful statements.
    result.source = source
    var tokens: seq[Token] = @[]
    try:
        var lexer = newLexer(source, result.path)
        tokens = lexer.tokenize()
    except CatchableError:
        tokens = @[]
    result.tokens = tokens
    var programs = Programs(statements: @[])
    var parser = newParser(tokens, result.path)
    var hadErrors = false
    try:
        let recovered = parser.parseRecovering()
        programs = recovered.programs
        hadErrors = recovered.errors.len > 0
    except CatchableError:
        programs = Programs(statements: @[])
        hadErrors = true
    if hadErrors and tokens.len > 0:
        # Editors send incomplete documents all the time (`test(x=20, ` is not
        # a valid statement yet). Recover statement by statement: split the
        # token stream into top-level chunks (newline at bracket depth 0) and
        # parse each chunk on its own, skipping only the chunks that fail.
        var chunk: seq[Token] = @[]
        var depth = 0
        var statements: seq[Expr] = @[]
        proc flushChunk() =
            if chunk.len == 0: return
            var piece = chunk
            let last = chunk[^1]
            piece.add(Token(kind: Eof, value: "", line: last.endLine,
                            column: last.endCol, endLine: last.endLine,
                            endCol: last.endCol))
            try:
                var parser = newParser(piece, result.path)
                let parsed = parser.parse()
                for statement in parsed.statements: statements.add(statement)
            except CatchableError:
                discard
            chunk = @[]
        for token in tokens:
            if token.kind == Eof: break
            # Only `{}` blocks span lines; a stray unclosed `(` at the cursor
            # must not swallow the rest of the document.
            case token.kind
            of LBrace: inc depth
            of RBrace:
                if depth > 0: dec depth
            else: discard
            if token.kind == Newline and depth == 0:
                flushChunk()
            else:
                chunk.add(token)
        flushChunk()
        if statements.len > programs.statements.len:
            programs = Programs(statements: statements)
    if programs.statements.len == 0 and tokens.len > 0:
        for cut in countdown(min(tokens.len - 1, 5000), 1):
            var partial = tokens[0 ..< cut]
            partial.add(Token(kind: Eof, value: "", line: tokens[cut - 1].endLine,
                              column: tokens[cut - 1].endCol,
                              endLine: tokens[cut - 1].endLine,
                              endCol: tokens[cut - 1].endCol))
            try:
                var prefixParser = newParser(partial, result.path)
                let parsed = prefixParser.parse()
                if parsed.statements.len > 0:
                    programs = parsed
                    break
            except CatchableError:
                discard
    result.statements = programs.statements

proc ensureModule(analysis: Analysis, uri, path: string, moduleName = ""): ModuleInfo =
    let key = if uri.len > 0: uri else: "file://" & path
    if key in analysis.modules:
        let existing = analysis.modules[key]
        if existing.exports.len == 0 and existing.path.len > 0 and
           fileExists(existing.path) and existing.statements.len == 0:
            parseSource(existing, readFile(existing.path))
            analyzeModule(analysis, existing)
        return existing
    if path.len > 0 and path in analysis.byPath:
        return analysis.byPath[path]
    result = ModuleInfo(uri: key, path: path, name: moduleName,
                        exports: initOrderedTable[string, Symbol](),
                        moduleScope: newScope(nil, scModule))
    analysis.modules[key] = result
    if path.len > 0: analysis.byPath[path] = result
    if moduleName.len > 0 and moduleName notin analysis.byName:
        analysis.byName[moduleName] = result
    if path.len > 0 and fileExists(path):
        var source = ""
        try:
            source = readFile(path)
        except CatchableError:
            source = ""
        if source.len > 0:
            parseSource(result, source)
            analyzeModule(analysis, result)

proc updateModule(analysis: Analysis, uri, source: string): ModuleInfo =
    ## Re-parses an open/edited document and refreshes its module record.
    if uri in analysis.modules:
        let existing = analysis.modules[uri]
        existing.exports.clear()
        existing.moduleScope = newScope(nil, scModule)
        existing.scopes = @[]
        existing.statements = @[]
        existing.tokens = @[]
        existing.source = source
        result = existing
    else:
        result = ModuleInfo(uri: uri, path: uriToPath(uri),
                            exports: initOrderedTable[string, Symbol](),
                            moduleScope: newScope(nil, scModule))
        analysis.modules[uri] = result
    if result.path.len > 0: analysis.byPath[result.path] = result
    parseSource(result, source)

# ---- AST analysis ---------------------------------------------------------------

proc inferReturnType(analyzer: var Analyzer, outerScope, functionScope: Scope,
                     expr: FunctionExpr): TypeRef

proc analyzeExpr(analyzer: var Analyzer, scope: Scope, expr: Expr): TypeRef
proc bindLoopTarget(analyzer: var Analyzer, scope: Scope, target: Expr,
                    targetType: TypeRef)

proc sourcePos(token: Token): tuple[line, column, endLine, endColumn: int] =
    (token.line, token.column, token.endLine, token.endCol)

proc analyzeBlock(analyzer: var Analyzer, scope: Scope, statements: seq[Expr],
                  classScope: Symbol = nil): TypeRef =
    result = unknownType()
    for statement in statements:
        let t = analyzer.analyzeExpr(scope, statement)
        if t.kind != tkUnknown: result = t


proc findAttributeToken(module: ModuleInfo, name: string, afterLine, afterColumn: int): Token =
    ## Finds the identifier token `name` that follows a `.` on the expression
    ## starting at `afterLine`/`afterColumn`.
    var seenDot = false
    for token in module.tokens:
        if token.line < afterLine: continue
        if token.line == afterLine and token.column < afterColumn: continue
        if token.kind == Dot:
            seenDot = true
            continue
        if token.kind == Identifier and token.value == name and
           (seenDot or token.line == afterLine):
            if token.line == afterLine and token.column >= afterColumn:
                return token
            if token.line > afterLine: return token
        if token.kind in {Newline, Semicolon, Eof}: 
            if token.line > afterLine: break
            seenDot = false
    Token(kind: Identifier, value: name, line: afterLine, column: afterColumn,
          endLine: afterLine, endCol: afterColumn + name.len)

proc findNameToken(module: ModuleInfo, line, columnFrom, columnTo: int,
                   name: string): Token =
    for token in module.tokens:
        if token.kind == Identifier and token.value == name and token.line == line and
           token.column >= columnFrom and token.column <= columnTo:
            return token
    Token(kind: Identifier, value: name, line: line, column: columnFrom,
          endLine: line, endCol: columnFrom + name.len)

proc hasReturn(statements: seq[Expr]): bool =
    for statement in statements:
        if statement of ReturnExpr: return true
        if statement of IfExpr:
            let conditional = IfExpr(statement)
            if hasReturn(conditional.thenBranch) or hasReturn(conditional.elseBranch): return true
            for branch in conditional.elifBranches:
                if hasReturn(branch.body): return true
        elif statement of WhileExpr:
            if hasReturn(WhileExpr(statement).body): return true
        elif statement of ForExpr:
            if hasReturn(ForExpr(statement).body): return true
        elif statement of TryExpr:
            let tried = TryExpr(statement)
            if hasReturn(tried.tryBody) or hasReturn(tried.elseBody) or hasReturn(tried.finallyBody): return true
            for clause in tried.exceptClauses:
                if hasReturn(clause.body): return true
        elif statement of SwitchExpr:
            for clause in SwitchExpr(statement).clauses:
                if hasReturn(clause.body): return true
        elif statement of BlockExpr:
            if hasReturn(BlockExpr(statement).statements): return true
    false

proc analyzeFunction(analyzer: var Analyzer, scope: Scope, expr: FunctionExpr,
                     klass: Symbol = nil): Symbol =
    var kind = if klass != nil: skMethod else: skFunction
    var symbol = analyzer.makeSymbol(expr.name, kind, expr.sourceLoc.line,
        expr.sourceLoc.column, expr.sourceLoc.line,
        expr.sourceLoc.column + max(expr.name.len, 1))
    if expr.name.len > 0:
        let nameToken = findNameToken(analyzer.module, expr.sourceLoc.line,
                                      expr.sourceLoc.column,
                                      expr.sourceLoc.column + 20, expr.name)
        symbol.line = nameToken.line
        symbol.column = nameToken.column
        symbol.endLine = nameToken.endLine
        symbol.endColumn = nameToken.endCol
        let predeclared = scope.symbols.getOrDefault(expr.name)
        if predeclared != nil and predeclared.kind == kind and
           predeclared.line == symbol.line:
            symbol = predeclared
    symbol.parameters = expr.parameters
    symbol.returnAnnotation = expr.returnType
    symbol.originUri = analyzer.module.uri
    symbol.originPath = analyzer.module.path
    symbol.originScope = scope
    if symbol.returnType == nil: symbol.returnType = unknownType()
    if klass != nil:
        symbol.isMethod = true
        if expr.parameters.len > 0:
            symbol.isMethodSelf = expr.parameters[0].name == "self"
    analyzer.recordUse(expr.name, symbol, symbol.line, symbol.column,
                       symbol.endLine, symbol.endColumn, true)

    # Analyze the body in a fresh function scope.
    var functionScope = newScope(scope, scFunction)
    analyzer.setScopeSpan(functionScope, expr.sourceLoc.line, expr.sourceLoc.column)
    if klass != nil and symbol.isMethodSelf and expr.parameters.len > 0:
        let selfParam = expr.parameters[0]
        var selfSymbol = analyzer.makeSymbol(selfParam.name, skParameter,
            symbol.line, symbol.column, symbol.line,
            symbol.column + selfParam.name.len)
        selfSymbol.typeRef = instanceType(klass.name)
        define(functionScope, selfSymbol)
        analyzer.recordUse(selfParam.name, selfSymbol, symbol.line,
                           symbol.column, symbol.line,
                           symbol.column + selfParam.name.len, true)
    for index in 0 ..< expr.parameters.len:
        let parameter = expr.parameters[index]
        if klass != nil and index == 0 and symbol.isMethodSelf: continue
        var paramSymbol = analyzer.makeSymbol(parameter.name, skParameter,
            symbol.line, symbol.column, symbol.line,
            symbol.column + parameter.name.len)
        paramSymbol.typeRef = analyzer.resolveType(scope, annotationType(parameter.typeName))
        paramSymbol.annotation = parameter.typeName
        define(functionScope, paramSymbol)
    for decorator in expr.decorators:
        discard analyzer.analyzeExpr(scope, decorator)
    analyzer.currentClass = klass
    analyzer.currentFunction = symbol
    for statement in expr.body:
        if statement of ReturnExpr:
            let returned = analyzer.analyzeExpr(functionScope, statement)
            if returned.kind != tkUnknown:
                symbol.returnType = coalesce(symbol.returnType, returned)
        else:
            discard analyzer.analyzeExpr(functionScope, statement)
    analyzer.currentClass = nil
    analyzer.currentFunction = nil

    var returnType = analyzer.resolveType(scope, annotationType(expr.returnType))
    if returnType.kind != tkUnknown:
        symbol.returnType = returnType
    elif not hasReturn(expr.body) and symbol.returnType.kind == tkUnknown:
        symbol.returnType = noneType()
    if symbol.returnType == nil: symbol.returnType = unknownType()
    if symbol.isGenerator:
        symbol.typeRef = generatorType(symbol.returnType)
    else:
        if symbol.returnType.kind == tkUnknown:
            symbol.returnType = unknownType()
        symbol.typeRef = functionType(expr.parameters, symbol.returnType)
    symbol.returnAnnotation = expr.returnType
    symbol.parameters = expr.parameters
    if scope == analyzer.module.moduleScope and symbol.name.len > 0:
        analyzer.module.exports[symbol.name] = symbol
    symbol

proc inferReturnType(analyzer: var Analyzer, outerScope, functionScope: Scope,
                     expr: FunctionExpr): TypeRef =
    ## Best-effort inference of the return type from `return` statements.
    var collected: seq[TypeRef] = @[]
    proc collect(scope: Scope, statements: seq[Expr]) =
        for statement in statements:
            if statement.isNil: continue
            if statement of ReturnExpr:
                let returned = analyzer.analyzeExpr(scope, ReturnExpr(statement).value)
                if returned.kind != tkUnknown: collected.add(returned)
            elif statement of IfExpr:
                let branch = IfExpr(statement)
                collect(scope, branch.thenBranch)
                for elifBranch in branch.elifBranches: collect(scope, elifBranch.body)
                collect(scope, branch.elseBranch)
            elif statement of WhileExpr:
                collect(scope, WhileExpr(statement).body)
                collect(scope, WhileExpr(statement).elseBody)
            elif statement of ForExpr:
                collect(scope, ForExpr(statement).body)
                collect(scope, ForExpr(statement).elseBody)
            elif statement of BlockExpr:
                collect(scope, BlockExpr(statement).statements)
            elif statement of TryExpr:
                let tried = TryExpr(statement)
                collect(scope, tried.tryBody)
                for clause in tried.exceptClauses: collect(scope, clause.body)
                collect(scope, tried.elseBody)
                collect(scope, tried.finallyBody)
            elif statement of SwitchExpr:
                for clause in SwitchExpr(statement).clauses: collect(scope, clause.body)
            elif statement of FunctionExpr:
                discard
    collect(functionScope, expr.body)
    for t in collected:
        result = if result.kind == tkUnknown: t else: coalesce(result, t)

proc analyzeClass(analyzer: var Analyzer, scope: Scope, expr: ClassExpr): Symbol =
    var classToken = Token(kind: Identifier, value: expr.name,
                           line: expr.sourceLoc.line, column: expr.sourceLoc.column,
                           endLine: expr.sourceLoc.line,
                           endCol: expr.sourceLoc.column + expr.name.len)
    # Search for the class name token on the declaration line
    for token in analyzer.module.tokens:
        if token.kind == Identifier and token.value == expr.name and
           token.line == expr.sourceLoc.line and token.column >= expr.sourceLoc.column:
            classToken = token
            break
    var symbol = analyzer.makeSymbol(expr.name, skClass, classToken.line,
                                     classToken.column, classToken.endLine,
                                     classToken.endCol)
    symbol.typeRef = classType(expr.name)
    symbol.originScope = scope
    let predeclared = scope.symbols.getOrDefault(expr.name)
    if predeclared != nil and predeclared.kind == skClass and predeclared.line == classToken.line:
        symbol = predeclared
    define(scope, symbol)
    symbol.originScope = scope
    analyzer.analysis.classes[expr.name] = symbol
    analyzer.recordUse(expr.name, symbol, classToken.line, classToken.column,
                       classToken.endLine, classToken.endCol, true)
    var classScope = newScope(scope, scClass)
    analyzer.setScopeSpan(classScope, classToken.line, classToken.column)
    classScope.symbols[expr.name] = symbol
    for baseExpr in expr.bases:
        discard analyzer.analyzeExpr(scope, baseExpr)
        if baseExpr of IdentifierExpr:
            symbol.bases.add(IdentifierExpr(baseExpr).name)
            let baseSymbol = analyzer.lookupScoped(scope, IdentifierExpr(baseExpr).name)
            if baseSymbol != nil and baseSymbol.kind == skClass:
                symbol.baseSymbols.add(resolveAliases(baseSymbol))
        elif baseExpr of AttributeExpr:
            let attr = AttributeExpr(baseExpr)
            symbol.bases.add(attr.attribute)
    for decorator in expr.decorators:
        discard analyzer.analyzeExpr(scope, decorator)
    for statement in expr.body:
        if statement of FunctionExpr:
            let function = FunctionExpr(statement)
            let methodSym = analyzer.analyzeFunction(classScope, function, symbol)
            for decorator in function.decorators:
                if decorator of IdentifierExpr:
                    case IdentifierExpr(decorator).name
                    of "staticmethod": methodSym.isStatic = true
                    of "classmethod": methodSym.isClassMethod = true
                    of "property": methodSym.isProperty = true
                    else: discard
            if methodSym.isProperty:
                methodSym.kind = skField
                methodSym.typeRef = methodSym.returnType
            symbol.members[methodSym.name] = methodSym
            classScope.symbols[methodSym.name] = methodSym
            # infer self attributes from __init__ and other methods
        elif statement of ClassExpr:
            let nested = analyzer.analyzeClass(classScope, ClassExpr(statement))
            if nested.name notin symbol.members: symbol.members[nested.name] = nested
            classScope.symbols[nested.name] = nested
        elif statement of AssignmentExpr:
            let assignment = AssignmentExpr(statement)
            # class-level attribute
            if assignment.name.len > 0:
                let declaredField = analyzer.resolveType(classScope, annotationType(assignment.typeName))
                let valueType = analyzer.analyzeExpr(classScope, assignment.value)
                let fieldType = if assignment.typeName.len > 0:
                    mergeInferred(declaredField, valueType) else: valueType
                let fieldToken = findNameToken(analyzer.module, assignment.sourceLoc.line,
                    assignment.sourceLoc.column, assignment.sourceLoc.column + 20,
                    assignment.name)
                var field = analyzer.makeSymbol(assignment.name, skField,
                    fieldToken.line, fieldToken.column, fieldToken.endLine,
                    fieldToken.endCol)
                field.typeRef = fieldType
                field.annotation = assignment.typeName
                symbol.members[assignment.name] = field
                classScope.symbols[assignment.name] = field
            else:
                discard analyzer.analyzeExpr(classScope, assignment)
        else:
            discard analyzer.analyzeExpr(classScope, statement)
    symbol

proc isCallTo(expr: Expr, name: string): bool =
    if expr of CallExpr:
        let callee = CallExpr(expr).callee
        if callee of IdentifierExpr:
            return IdentifierExpr(callee).name == name
    false

proc analyzeLambda(analyzer: var Analyzer, scope: Scope, expr: FunctionExpr): TypeRef =
    let symbol = analyzer.analyzeFunction(scope, expr)
    symbol.typeRef


proc relativeBase(analysis: Analysis, level: int, importer: ModuleInfo): string =
    var directory = ""
    if importer != nil and importer.path.len > 0: directory = parentDir(importer.path)
    elif importer != nil and importer.uri.startsWith("file://"):
        directory = parentDir(importer.uri[7 .. ^1])
    if directory.len == 0: return ""
    var packageDir = directory
    if importer != nil and importer.path.len > 0:
        if splitFile(importer.path).name == "__init__":
            packageDir = directory
        else:
            # only treat as a package if directory/__init__.thm exists
            if not fileExists(directory / "__init__.thm"): packageDir = directory
    for ignored in 1 ..< level:
        packageDir = parentDir(packageDir)
    packageDir

proc discoverSubmodules(analysis: Analysis, path, moduleName: string):
        seq[tuple[name, path: string]] =
    ## Modules that can be imported as `moduleName.name` from the file `path`.
    result = @[]
    let directory = parentDir(path)
    if not dirExists(directory): return
    let root = directory
    for kind, entry in walkDir(root):
        let name = extractFilename(entry)
        if kind == pcFile and name.endsWith(".thm") and name != "__init__.thm":
            let moduleStem = name[0 ..< name.len - 4]
            if moduleStem != moduleName.split('.')[^1]:
                result.add((moduleStem, absolutePath(entry)))
        elif kind == pcDir and name notin [".git", "node_modules", "nimcache", "src", "tests", "docs", "examples"]:
            if fileExists(entry / "__init__.thm"):
                result.add((name, absolutePath(entry / "__init__.thm")))
            elif fileExists(entry / (name & ".thm")):
                result.add((name, absolutePath(entry / (name & ".thm"))))
            elif fileExists(entry / "main.thm"):
                result.add((name, absolutePath(entry / "main.thm")))

proc findSubmodulePath(analysis: Analysis, parentPath, name: string): string =
    for entry in discoverSubmodules(analysis, parentPath, ""):
        if entry.name == name: return entry.path
    # fallback: direct probes relative to the package directory
    let directory = if splitFile(parentPath).name == "__init__": parentDir(parentPath)
                    else: parentDir(parentPath)
    for candidate in [directory / name & ".thm",
                      directory / name / "__init__.thm"]:
        if fileExists(candidate): return absolutePath(candidate)
    ""

proc analyzeImport(analyzer: var Analyzer, scope: Scope, expr: ImportExpr): TypeRef =
    let analysis = analyzer.analysis
    let importer = analyzer.module
    result = unknownType()
    if not expr.isFrom:
        var entries: seq[tuple[moduleName, alias: string]] = @[]
        entries.add((expr.moduleName, if expr.aliases.len > 0: expr.aliases[0] else: ""))
        for extra in expr.extraModules: entries.add(extra)
        for entry in entries:
            let path = resolveImportPath(analysis, entry.moduleName, 0, importer)
            let importedName = if entry.alias.len > 0: entry.alias
                               elif entry.moduleName.contains('.'): entry.moduleName.split('.')[0]
                               else: entry.moduleName
            var symbol = analyzer.makeSymbol(importedName, skModule,
                moduleType(entry.moduleName, path), expr.sourceLoc.line,
                expr.sourceLoc.column, expr.sourceLoc.line,
                expr.sourceLoc.column + importedName.len)
            symbol.moduleName = entry.moduleName
            if path.len > 0:
                let loadedMod = ensureModule(analysis, "file://" & path, path, entry.moduleName)
                symbol.modulePath = path
                if loadedMod != nil:
                    for name, member in loadedMod.exports: symbol.members[name] = member
                if entry.moduleName.len > 0:
                    for entry2 in discoverSubmodules(analysis, path, entry.moduleName):
                        if entry2.name notin symbol.members:
                            symbol.members[entry2.name] = Symbol(name: entry2.name,
                                kind: skModule, modulePath: entry2.path,
                                moduleName: entry.moduleName & "." & entry2.name,
                                typeRef: moduleType(entry.moduleName & "." & entry2.name,
                                                    entry2.path),
                                members: initOrderedTable[string, Symbol]())
            # for `import a.b`, a binds the package; expose b
            if entry.moduleName.contains('.') and entry.alias.len == 0:
                let parentName = entry.moduleName.rsplit('.', 1)[0]
                let parentPath = resolveImportPath(analysis, parentName, 0, importer)
                if parentPath.len > 0 and parentPath != path:
                    let parentMod = ensureModule(analysis, "file://" & parentPath,
                                                 parentPath, parentName)
                    symbol.modulePath = parentPath
                    if parentMod != nil:
                        for name, member in parentMod.exports: symbol.members[name] = member
                    symbol.members[entry.moduleName.split('.')[^1]] = Symbol(
                        name: entry.moduleName.split('.')[^1], kind: skModule,
                        modulePath: path, moduleName: entry.moduleName,
                        typeRef: moduleType(entry.moduleName, path),
                        members: initOrderedTable[string, Symbol]())
            define(scope, symbol)
            analyzer.recordUse(symbol.name, symbol, symbol.line, symbol.column,
                               symbol.endLine, symbol.endColumn, true)
    else:
        var path = ""
        if expr.level > 0:
            path = analysis.loader.resolveRelative(expr.moduleName,
                relativeBase(analysis, expr.level, importer))
        else:
            path = resolveImportPath(analysis, expr.moduleName, 0, importer)
        var loadedMod: ModuleInfo = nil
        if path.len > 0:
            loadedMod = ensureModule(analysis, "file://" & path, path, expr.moduleName)
        for index, name in expr.names:
            if name == "*":
                if loadedMod != nil:
                    for exportName, member in loadedMod.exports:
                        define(scope, member)
                        analyzer.module.exports[exportName] = member
                continue
            let alias = if index < expr.aliases.len and expr.aliases[index].len > 0:
                            expr.aliases[index] else: name
            var symbol: Symbol = nil
            if loadedMod != nil:
                if name in loadedMod.exports:
                    let original = loadedMod.exports[name]
                    symbol = analyzer.makeSymbol(alias, skImport, original.typeRef,
                        expr.sourceLoc.line, expr.sourceLoc.column, expr.sourceLoc.line,
                        expr.sourceLoc.column + alias.len)
                    symbol.aliasOf = original
                    symbol.returnType = original.returnType
                    symbol.parameters = original.parameters
                    symbol.members = original.members
                    symbol.documentation = original.documentation
                    symbol.originScope = original.originScope
                elif name.contains('.'):
                    let sub = findSubmodulePath(analysis, path, name.split('.')[0])
                    if sub.len > 0:
                        var subPath = sub
                        var subName = expr.moduleName & "." & name.split('.')[0]
                        for part in name.split('.')[1 .. ^1]:
                            let next = findSubmodulePath(analysis, subPath, part)
                            if next.len == 0: break
                            subPath = next
                            subName &= "." & part
                        let subMod = ensureModule(analysis, "file://" & subPath, subPath, subName)
                        symbol = analyzer.makeSymbol(alias, skModule,
                            moduleType(subName, subPath), expr.sourceLoc.line,
                            expr.sourceLoc.column, expr.sourceLoc.line,
                            expr.sourceLoc.column + alias.len)
                        symbol.modulePath = subPath
                        symbol.moduleName = subName
                        if subMod != nil:
                            for exportName, member in subMod.exports: symbol.members[exportName] = member
                else:
                    let subPath = findSubmodulePath(analysis, path, name)
                    if subPath.len > 0:
                        let subName = expr.moduleName & "." & name
                        let subMod = ensureModule(analysis, "file://" & subPath, subPath, subName)
                        symbol = analyzer.makeSymbol(alias, skModule,
                            moduleType(subName, subPath), expr.sourceLoc.line,
                            expr.sourceLoc.column, expr.sourceLoc.line,
                            expr.sourceLoc.column + alias.len)
                        symbol.modulePath = subPath
                        symbol.moduleName = subName
                        if subMod != nil:
                            for exportName, member in subMod.exports: symbol.members[exportName] = member
            if symbol == nil:
                symbol = analyzer.makeSymbol(alias, skImport, unknownType(),
                    expr.sourceLoc.line, expr.sourceLoc.column, expr.sourceLoc.line,
                    expr.sourceLoc.column + alias.len)
            define(scope, symbol)
            analyzer.recordUse(alias, symbol, symbol.line, symbol.column,
                               symbol.endLine, symbol.endColumn, true)

proc inferBinaryType(analyzer: var Analyzer, scope: Scope, expr: BinaryExpr): TypeRef =
    let left = analyzer.analyzeExpr(scope, expr.left)
    let right = analyzer.analyzeExpr(scope, expr.right)
    let op = expr.opr.kind
    if op == Add or op == AddAssign:
        if left.kind == tkStr or right.kind == tkStr: return strType()
        if left.kind == tkList or right.kind == tkList: return coalesce(left, right)
        if left.kind == tkFloat or right.kind == tkFloat: return floatType()
        if left.kind == tkInt and right.kind == tkInt: return intType()
        return unknownType()
    if op in {Sub, Mul, Div, FloorDiv, Mod}:
        if left.kind == tkStr or right.kind == tkStr:
            if op == Mul: return strType()
        if left.kind == tkFloat or right.kind == tkFloat: return floatType()
        if left.kind == tkInt and right.kind == tkInt: return intType()
        return unknownType()
    if op in {EqEq, Neq, Lt, Gt, LtEq, GtEq, In, NotIn, Is, IsNot}:
        return boolType()
    if op in {And, Or}:
        return coalesce(left, right)
    if op == Power:
        return floatType()
    unknownType()

proc inferCallType(analyzer: var Analyzer, scope: Scope, expr: CallExpr): TypeRef =
    let analysis = analyzer.analysis
    let calleeKind = expr.callee
    # Analyze arguments first so their symbols, types and usages are recorded.
    for argument in expr.argumentList:
        discard analyzer.analyzeExpr(scope, argument.value)
    if calleeKind of IdentifierExpr:
        let name = IdentifierExpr(calleeKind).name
        let symbol = analyzer.lookupScoped(scope, name)
        if symbol != nil:
            let resolved = resolveAliases(symbol)
            analyzer.recordUse(name, resolved, expr.sourceLoc.line, expr.sourceLoc.column,
                               expr.sourceLoc.line, expr.sourceLoc.column + name.len)
            if resolved.kind == skClass:
                return instanceType(resolved.name)
            if resolved.returnType != nil and resolved.returnType.kind != tkUnknown:
                return resolved.returnType
            if resolved.returnAnnotation.len > 0:
                return analyzer.resolveType(scope, annotationType(resolved.returnAnnotation))
            return unknownType()
        # Builtin special cases
        case name
        of "int": return intType()
        of "float": return floatType()
        of "str", "repr": return strType()
        of "bool": return boolType()
        of "len": return intType()
        of "list": return listType()
        of "dict": return dictType()
        of "set": return setType()
        of "tuple": return TypeRef(kind: tkTuple)
        of "type": return TypeRef(kind: tkType)
        of "range": return listType(intType())
        of "sorted", "reversed": return listType()
        of "enumerate": return listType(tupleType(@[intType(), unknownType()]))
        else: return unknownType()
    if calleeKind of AttributeExpr:
        let attr = AttributeExpr(calleeKind)
        let receiverType = analyzer.analyzeExpr(scope, attr.objectExpr)
        # Determine and record the attribute symbol for navigation/hover.
        let receiverAttrSymbol = analyzer.memberSymbol(receiverType, attr.attribute, scope)
        if receiverAttrSymbol != nil:
            let resolvedAttr = resolveAliases(receiverAttrSymbol)
            let attrToken = findAttributeToken(analyzer.module, attr.attribute,
                calleeKind.sourceLoc.line, calleeKind.sourceLoc.column)
            analyzer.recordUse(attr.attribute, resolvedAttr, attrToken.line,
                               attrToken.column, attrToken.endLine, attrToken.endCol)
        # Special-case methods returning values from collections
        if receiverType.kind == tkDict:
            case attr.attribute
            of "get", "pop":
                return receiverType.valueType
            of "keys": return listType(strType())
            of "values": return listType(receiverType.valueType)
            of "items": return listType(tupleType(@[strType(), receiverType.valueType]))
            of "copy": return receiverType
            of "update", "clear": return noneType()
            of "setdefault": return receiverType.valueType
            else: discard
        let member = analyzer.memberSymbol(receiverType, attr.attribute, scope)
        if member != nil:
            let resolved = resolveAliases(member)
            if resolved.kind == skClass:
                return instanceType(resolved.name)
            if resolved.returnType != nil and resolved.returnType.kind != tkUnknown and
               resolved.kind in {skFunction, skMethod}:
                return resolved.returnType
            if resolved.returnAnnotation.len > 0:
                return analyzer.resolveType(scope, annotationType(resolved.returnAnnotation))
            if resolved.kind in {skFunction, skMethod}:
                # builtin/other function with unknown return
                return builtinMethodReturn(receiverType, attr.attribute)
            return resolved.typeRef
        return builtinMethodReturn(receiverType, attr.attribute)
    if calleeKind of FunctionExpr:
        let lam = FunctionExpr(calleeKind)
        discard analyzer.analyzeExpr(scope, expr.callee)
        if lam.returnType.len > 0:
            return analyzer.resolveType(scope, annotationType(lam.returnType))
        return unknownType()
    let calleeType = analyzer.analyzeExpr(scope, expr.callee)
    if calleeType.kind == tkType and calleeType.elementType != nil:
        return calleeType.elementType
    if calleeType.kind == tkFunction and calleeType.returnType != nil:
        return calleeType.returnType
    unknownType()

proc analyzeExpr(analyzer: var Analyzer, scope: Scope, expr: Expr): TypeRef =
    if expr.isNil: return unknownType()
    case nodeKind(expr)
    of "StringExpr", "FStringExpr": strType()
    of "IntegerExpr": intType()
    of "FloatExpr": floatType()
    of "BoolExpr": boolType()
    of "NoneExpr": noneType()
    of "IdentifierExpr":
        let name = IdentifierExpr(expr).name
        let symbol = analyzer.lookupScoped(scope, name)
        if symbol != nil:
            let resolved = resolveAliases(symbol)
            analyzer.recordUse(name, resolved, expr.sourceLoc.line, expr.sourceLoc.column,
                               expr.sourceLoc.line, expr.sourceLoc.column + name.len)
            if resolved.kind == skClass: return typeType(instanceType(resolved.name))
            if resolved.kind == skModule: return moduleType(resolved.moduleName, resolved.modulePath)
            return resolved.typeRef
        if name in analyzer.analysis.builtins:
            let builtin = analyzer.analysis.builtins[name]
            if builtin.kind == skClass: return typeType(instanceType(name))
            return builtin.typeRef
        unknownType()
    of "BinaryExpr":
        analyzer.inferBinaryType(scope, BinaryExpr(expr))
    of "CompareExpr":
        for operand in CompareExpr(expr).operands:
            discard analyzer.analyzeExpr(scope, operand)
        boolType()
    of "UnaryExpr":
        let operand = analyzer.analyzeExpr(scope, UnaryExpr(expr).operand)
        let op = UnaryExpr(expr).opr.kind
        if op == Not: boolType() else: operand
    of "TernaryExpr":
        let ternary = TernaryExpr(expr)
        discard analyzer.analyzeExpr(scope, ternary.condition)
        let left = analyzer.analyzeExpr(scope, ternary.thenExpr)
        let right = analyzer.analyzeExpr(scope, ternary.elseExpr)
        coalesce(left, right)
    of "AssignmentExpr":
        let assignment = AssignmentExpr(expr)
        let valueType = analyzer.analyzeExpr(scope, assignment.value)
        let declaredType = analyzer.resolveType(scope, annotationType(assignment.typeName))
        let finalType = if assignment.typeName.len > 0:
            mergeInferred(declaredType, valueType) else: valueType
        if assignment.target of IdentifierExpr:
            let name = IdentifierExpr(assignment.target).name
            let globalNames = assignment.globalNames
            var symbol = analyzer.lookupScoped(scope, name)
            if symbol == nil or name in globalNames:
                symbol = analyzer.makeSymbol(name, skVariable, finalType,
                    assignment.sourceLoc.line, assignment.sourceLoc.column,
                    assignment.sourceLoc.line, assignment.sourceLoc.column + name.len)
                define(scope, symbol)
            else:
                symbol.typeRef = coalesce(finalType, symbol.typeRef)
                if assignment.typeName.len > 0: symbol.annotation = assignment.typeName
            analyzer.recordUse(name, symbol, symbol.line, symbol.column, symbol.endLine,
                               symbol.endColumn, true)
        elif assignment.target of AttributeExpr:
            let attr = AttributeExpr(assignment.target)
            let objectType = analyzer.analyzeExpr(scope, attr.objectExpr)
            # self.attr assignments on class instances
            if attr.objectExpr of IdentifierExpr and analyzer.currentClass != nil:
                let objectName = IdentifierExpr(attr.objectExpr).name
                let selfSymbol = analyzer.lookupScoped(scope, objectName)
                if selfSymbol != nil and selfSymbol.kind == skParameter and
                   selfSymbol.name == "self":
                    let fieldToken = findNameToken(analyzer.module,
                        attr.sourceLoc.line, attr.sourceLoc.column,
                        attr.sourceLoc.column + 20, attr.attribute)
                    var field = analyzer.makeSymbol(attr.attribute, skField,
                        fieldToken.line, fieldToken.column, fieldToken.endLine,
                        fieldToken.endCol)
                    field.typeRef = finalType
                    field.annotation = assignment.typeName
                    analyzer.currentClass.members[attr.attribute] = field
            else:
                let member = analyzer.memberSymbol(objectType, attr.attribute, scope)
                analyzer.recordUse(attr.attribute, member, assignment.sourceLoc.line,
                                   assignment.sourceLoc.column, assignment.sourceLoc.line,
                                   assignment.sourceLoc.column + attr.attribute.len)
        else:
            discard analyzer.analyzeExpr(scope, assignment.target)
        declaredType
    of "TargetExpr":
        for element in TargetExpr(expr).elements:
            discard analyzer.analyzeExpr(scope, element)
        discard analyzer.analyzeExpr(scope, TargetExpr(expr).rest)
        noneType()
    of "RestTargetExpr":
        discard analyzer.analyzeExpr(scope, RestTargetExpr(expr).target)
        unknownType()
    of "CallExpr":
        analyzer.inferCallType(scope, CallExpr(expr))
    of "ListExpr":
        let elements = ListExpr(expr).elements
        var elementType = unknownType()
        for element in elements:
            elementType = coalesce(elementType, analyzer.analyzeExpr(scope, element))
        listType(elementType)
    of "TupleExpr":
        var elements: seq[TypeRef] = @[]
        for element in TupleExpr(expr).elements:
            elements.add(analyzer.analyzeExpr(scope, element))
        tupleType(elements)
    of "SetExpr":
        var elementType = unknownType()
        for element in SetExpr(expr).elements:
            elementType = coalesce(elementType, analyzer.analyzeExpr(scope, element))
        setType(elementType)
    of "DictExpr":
        let dictionary = DictExpr(expr)
        var keyType = unknownType()
        var valueType = unknownType()
        var known = dictType()
        for index in 0 ..< dictionary.keys.len:
            let keyExpr = dictionary.keys[index]
            let valueExpr = if index < dictionary.values.len: dictionary.values[index] else: nil
            var key: string = ""
            var actualKeyType = unknownType()
            if keyExpr != nil:
                if keyExpr of StringExpr:
                    key = StringExpr(keyExpr).value
                    actualKeyType = strType()
                    discard analyzer.analyzeExpr(scope, keyExpr)
                elif keyExpr of IdentifierExpr:
                    let identifier = IdentifierExpr(keyExpr)
                    let symbol = analyzer.lookupScoped(scope, identifier.name)
                    if symbol != nil:
                        # identifier key that is not a known variable becomes
                        # a string shorthand key (like the runtime)
                        let resolved = resolveAliases(symbol)
                        analyzer.recordUse(identifier.name, resolved, keyExpr.sourceLoc.line,
                                           keyExpr.sourceLoc.column, keyExpr.sourceLoc.line,
                                           keyExpr.sourceLoc.column + identifier.name.len)
                        key = identifier.name
                        actualKeyType = strType()
                    else:
                        # bare identifier before ':' is a literal key name
                        key = identifier.name
                        actualKeyType = strType()
                elif keyExpr of IntegerExpr:
                    actualKeyType = intType()
                    discard analyzer.analyzeExpr(scope, keyExpr)
                elif keyExpr of FloatExpr:
                    actualKeyType = floatType()
                    discard analyzer.analyzeExpr(scope, keyExpr)
                else:
                    actualKeyType = analyzer.analyzeExpr(scope, keyExpr)
            let actualValueType = if valueExpr != nil:
                analyzer.analyzeExpr(scope, valueExpr) else: unknownType()
            keyType = coalesce(keyType, actualKeyType)
            valueType = coalesce(valueType, actualValueType)
            if key.len > 0:
                known = withDictEntry(known, key, actualValueType)
        if known.keys.len > 0:
            known.elementType = keyType
            known.valueType = valueType
            return known
        dictType(keyType, valueType)
    of "IndexExpr":
        let indexed = IndexExpr(expr)
        let targetType = analyzer.analyzeExpr(scope, indexed.objectExpr)
        let indexType = analyzer.analyzeExpr(scope, indexed.index)
        if indexed.index of StringExpr and targetType.kind == tkDict:
            return dictLookupType(targetType, StringExpr(indexed.index).value)
        indexResultType(targetType, indexType)
    of "SliceExpr":
        let slice = SliceExpr(expr)
        let targetType = analyzer.analyzeExpr(scope, slice.objectExpr)
        discard analyzer.analyzeExpr(scope, slice.start)
        discard analyzer.analyzeExpr(scope, slice.stop)
        discard analyzer.analyzeExpr(scope, slice.step)
        targetType
    of "AttributeExpr":
        let attr = AttributeExpr(expr)
        let objectType = analyzer.analyzeExpr(scope, attr.objectExpr)
        let member = analyzer.memberSymbol(objectType, attr.attribute, scope)
        if member != nil:
            let resolved = resolveAliases(member)
            let attrToken = findAttributeToken(analyzer.module, attr.attribute,
                expr.sourceLoc.line, expr.sourceLoc.column)
            if attrToken.line == expr.sourceLoc.line and
               attrToken.column == expr.sourceLoc.column:
                analyzer.recordUse(attr.attribute, resolved, expr.sourceLoc.line,
                                   expr.sourceLoc.column,
                                   expr.sourceLoc.line,
                                   expr.sourceLoc.column + attr.attribute.len)
            else:
                analyzer.recordUse(attr.attribute, resolved, attrToken.line,
                                   attrToken.column, attrToken.endLine,
                                   attrToken.endCol)
            if resolved.kind == skClass: return typeType(instanceType(resolved.name))
            if resolved.kind == skModule: return moduleType(resolved.moduleName, resolved.modulePath)
            if resolved.kind == skField and objectType.kind == tkDict:
                return dictLookupType(objectType, attr.attribute)
            return resolved.typeRef
        # Dictionary member access (mydict.User) returns the value type.
        if objectType.kind == tkDict:
            return dictLookupType(objectType, attr.attribute)
        if objectType.kind == tkTuple:
            try:
                let index = parseInt(attr.attribute)
                if index >= 0 and index < objectType.elementTypes.len:
                    return objectType.elementTypes[index]
            except ValueError:
                discard
        # instance fields discovered from self.attr = ...
        if objectType.kind in {tkInstance, tkClass}:
            let klass = analyzer.classSymbolFor(objectType, scope)
            if klass != nil:
                let found = findMemberInClass(klass, attr.attribute)
                if found != nil: return found.typeRef
        unknownType()
    of "BlockExpr":
        analyzer.analyzeBlock(scope, BlockExpr(expr).statements)
    of "FunctionExpr":
        analyzer.analyzeLambda(scope, FunctionExpr(expr))
    of "IfExpr":
        let conditional = IfExpr(expr)
        discard analyzer.analyzeExpr(scope, conditional.condition)
        var branchType = unknownType()
        for statement in conditional.thenBranch:
            let t = analyzer.analyzeExpr(scope, statement)
            if t.kind != tkUnknown: branchType = t
        for branch in conditional.elifBranches:
            discard analyzer.analyzeExpr(scope, branch.condition)
            for statement in branch.body:
                let t = analyzer.analyzeExpr(scope, statement)
                if t.kind != tkUnknown: branchType = coalesce(branchType, t)
        for statement in conditional.elseBranch:
            let t = analyzer.analyzeExpr(scope, statement)
            if t.kind != tkUnknown: branchType = coalesce(branchType, t)
        branchType
    of "WhileExpr":
        let loop = WhileExpr(expr)
        discard analyzer.analyzeExpr(scope, loop.condition)
        for statement in loop.body: discard analyzer.analyzeExpr(scope, statement)
        for statement in loop.elseBody: discard analyzer.analyzeExpr(scope, statement)
        noneType()
    of "ForExpr":
        let loop = ForExpr(expr)
        let iterableType = analyzer.analyzeExpr(scope, loop.iterable)
        var itemType = elementTypeOf(iterableType)
        var loopScope = newScope(scope, scBlock)
        if loop.target.len > 0:
            let symbol = analyzer.makeSymbol(loop.target, skLoopVar, itemType,
                expr.sourceLoc.line, expr.sourceLoc.column,
                expr.sourceLoc.line, expr.sourceLoc.column + loop.target.len)
            define(loopScope, symbol)
        elif loop.targetExpr != nil:
            analyzer.bindLoopTarget(loopScope, loop.targetExpr, iterableType)
        for statement in loop.body: discard analyzer.analyzeExpr(loopScope, statement)
        for statement in loop.elseBody: discard analyzer.analyzeExpr(scope, statement)
        noneType()
    of "ReturnExpr":
        analyzer.analyzeExpr(scope, ReturnExpr(expr).value)
    of "RaiseExpr":
        discard analyzer.analyzeExpr(scope, RaiseExpr(expr).argument)
        noneType()
    of "TryExpr":
        let tried = TryExpr(expr)
        for statement in tried.tryBody: discard analyzer.analyzeExpr(scope, statement)
        for clause in tried.exceptClauses:
            var exceptScope = newScope(scope, scBlock)
            if clause.alias.len > 0:
                define(exceptScope, analyzer.makeSymbol(clause.alias, skVariable,
                    unknownType(), expr.sourceLoc.line, expr.sourceLoc.column,
                    expr.sourceLoc.line, expr.sourceLoc.column + clause.alias.len))
            for statement in clause.body: discard analyzer.analyzeExpr(exceptScope, statement)
        for statement in tried.elseBody: discard analyzer.analyzeExpr(scope, statement)
        for statement in tried.finallyBody: discard analyzer.analyzeExpr(scope, statement)
        noneType()
    of "SwitchExpr":
        let switchExpr = SwitchExpr(expr)
        discard analyzer.analyzeExpr(scope, switchExpr.controllingExpr)
        for clause in switchExpr.clauses:
            discard analyzer.analyzeExpr(scope, clause.caseValue)
            for statement in clause.body: discard analyzer.analyzeExpr(scope, statement)
        noneType()
    of "ClassExpr":
        discard analyzer.analyzeClass(scope, ClassExpr(expr))
        noneType()
    of "TypeDefExpr":
        let typeDef = TypeDefExpr(expr)
        let typeRef = if typeDef.unionTypes.len > 0:
            annotationType(typeDef.unionTypes[0]) else: unknownType()
        let symbol = analyzer.makeSymbol(typeDef.name, skTypeAlias, typeRef,
            expr.sourceLoc.line, expr.sourceLoc.column, expr.sourceLoc.line,
            expr.sourceLoc.column + typeDef.name.len)
        define(scope, symbol)
        analyzer.recordUse(typeDef.name, symbol, symbol.line, symbol.column,
                           symbol.endLine, symbol.endColumn, true)
        typeType(typeRef)
    of "GlobalExpr":
        for name in GlobalExpr(expr).names:
            analyzer.module.globalsDeclared.incl(name)
        noneType()
    of "NonlocalExpr":
        noneType()
    of "ImportExpr":
        analyzer.analyzeImport(scope, ImportExpr(expr))
    of "AwaitExpr":
        let awaited = analyzer.analyzeExpr(scope, AwaitExpr(expr).value)
        if awaited.kind == tkGenerator: awaited.elementType else: awaited
    of "YieldExpr":
        let yielded = YieldExpr(expr)
        let valueType = if yielded.value != nil:
            analyzer.analyzeExpr(scope, yielded.value) else: noneType()
        if analyzer.currentFunction != nil:
            analyzer.currentFunction.isGenerator = true
            if yielded.isFrom and valueType.kind == tkGenerator:
                analyzer.currentFunction.returnType = valueType.elementType
            else:
                analyzer.currentFunction.returnType = coalesce(
                    analyzer.currentFunction.returnType, valueType)
        generatorType(valueType)
    of "ComprehensionExpr":
        let comprehension = ComprehensionExpr(expr)
        var innerScope = newScope(scope, scBlock)
        for clause in comprehension.clauses:
            let iterableType = analyzer.analyzeExpr(innerScope, clause.iterable)
            if clause.target.len > 0:
                define(innerScope, analyzer.makeSymbol(clause.target, skLoopVar,
                    elementTypeOf(iterableType), expr.sourceLoc.line, expr.sourceLoc.column,
                    expr.sourceLoc.line, expr.sourceLoc.column + clause.target.len))
            discard analyzer.analyzeExpr(innerScope, clause.condition)
        let elementType = analyzer.analyzeExpr(innerScope, comprehension.elementExpr)
        case comprehension.kind
        of ckList: listType(elementType)
        of ckSet: setType(elementType)
        of ckDict:
            let valueType = analyzer.analyzeExpr(innerScope, comprehension.valueExpr)
            dictType(elementType, valueType)
        of ckGenerator: generatorType(elementType)
    of "PassExpr", "BreakExpr", "ContinueExpr":
        noneType()
    else:
        unknownType()

proc bindLoopTarget(analyzer: var Analyzer, scope: Scope, target: Expr,
                    targetType: TypeRef) =
    if target of IdentifierExpr:
        let name = IdentifierExpr(target).name
        let symbol = analyzer.makeSymbol(name, skLoopVar, targetType,
            target.sourceLoc.line, target.sourceLoc.column,
            target.sourceLoc.line, target.sourceLoc.column + name.len)
        define(scope, symbol)
    elif target of TargetExpr:
        let pattern = TargetExpr(target)
        for index, element in pattern.elements:
            var elementType = elementTypeOf(targetType)
            if targetType.kind == tkTuple and index < targetType.elementTypes.len:
                elementType = targetType.elementTypes[index]
            analyzer.bindLoopTarget(scope, element, elementType)
        if pattern.rest != nil:
            analyzer.bindLoopTarget(scope, pattern.rest, listType(elementTypeOf(targetType)))
    elif target of RestTargetExpr:
        analyzer.bindLoopTarget(scope, RestTargetExpr(target).target, listType(targetType))
    elif target of AttributeExpr or target of IndexExpr:
        discard analyzer.analyzeExpr(scope, target)

# ---- top-level analysis --------------------------------------------------------

proc analyzeModule*(analysis: Analysis, module: ModuleInfo) =
    var analyzer = Analyzer(analysis: analysis, module: module,
                            currentClass: nil, loopTypes: @[])
    module.moduleScope = newScope(nil, scModule)
    module.exports.clear()
    # Remove uses from previous runs of this module
    var kept: seq[UseRecord] = @[]
    for use in analysis.uses:
        if use.uri != module.uri: kept.add(use)
    analysis.uses = kept
    if module.path.len > 0 and module.path in analysis.loading: return
    if module.path.len > 0: analysis.loading.incl(module.path)
    defer:
        if module.path.len > 0: analysis.loading.excl(module.path)
    # First pass: function/class declarations so mutually recursive references
    # and forward uses resolve.
    proc declare(scope: Scope, statements: seq[Expr]) =
        for statement in statements:
            if statement of FunctionExpr:
                let function = FunctionExpr(statement)
                if function.name.len > 0:
                    let symbol = analyzer.makeSymbol(function.name, skFunction,
                        functionType(function.parameters,
                            analyzer.resolveType(scope, annotationType(function.returnType))),
                        statement.sourceLoc.line, statement.sourceLoc.column,
                        statement.sourceLoc.line, statement.sourceLoc.column + function.name.len)
                    symbol.parameters = function.parameters
                    symbol.returnAnnotation = function.returnType
                    symbol.returnType = analyzer.resolveType(scope, annotationType(function.returnType))
                    define(scope, symbol)
            elif statement of ClassExpr:
                let classExpr = ClassExpr(statement)
                let symbol = analyzer.makeSymbol(classExpr.name, skClass,
                    classType(classExpr.name), statement.sourceLoc.line,
                    statement.sourceLoc.column, statement.sourceLoc.line,
                    statement.sourceLoc.column + classExpr.name.len)
                define(scope, symbol)
            elif statement of AssignmentExpr and AssignmentExpr(statement).name.len > 0:
                let assignment = AssignmentExpr(statement)
                let declared = analyzer.resolveType(scope, annotationType(assignment.typeName))
                let inferred = analyzer.analyzeExpr(scope, assignment.value)
                let typeRef = if assignment.typeName.len > 0:
                    mergeInferred(declared, inferred) else: inferred
                let symbol = analyzer.makeSymbol(assignment.name, skVariable, typeRef,
                    assignment.sourceLoc.line, assignment.sourceLoc.column,
                    assignment.sourceLoc.line, assignment.sourceLoc.column + assignment.name.len)
                symbol.annotation = assignment.typeName
                define(scope, symbol)
            elif statement of TypeDefExpr:
                let typeDef = TypeDefExpr(statement)
                define(scope, analyzer.makeSymbol(typeDef.name, skTypeAlias,
                    if typeDef.unionTypes.len > 0: annotationType(typeDef.unionTypes[0])
                    else: unknownType(), statement.sourceLoc.line,
                    statement.sourceLoc.column, statement.sourceLoc.line,
                    statement.sourceLoc.column + typeDef.name.len))
    declare(module.moduleScope, module.statements)
    for statement in module.statements:
        discard analyzer.analyzeExpr(module.moduleScope, statement)
    for name in module.moduleScope.symbols.keys:
        if name notin module.exports:
            module.exports[name] = module.moduleScope.symbols[name]

proc newAnalysis*(searchPaths: seq[string] = @[]): Analysis =
    Analysis(modules: initTable[string, ModuleInfo](),
             byPath: initTable[string, ModuleInfo](),
             byName: initTable[string, ModuleInfo](),
             loader: newModuleLoader(searchPaths),
             builtins: createBuiltins(),
             uses: @[], loading: initHashSet[string]())

proc setSearchPaths*(analysis: Analysis, paths: seq[string]) =
    for path in paths:
        if path.len > 0: analysis.loader.addSearchPath(path)

proc searchPaths*(analysis: Analysis): seq[string] = analysis.loader.searchPaths

proc openDocument*(analysis: Analysis, uri, source: string): ModuleInfo =
    ## Registers or refreshes an in-memory document and re-analyzes it together
    ## with every known module that imports it.
    result = updateModule(analysis, uri, source)
    analyzeModule(analysis, result)
    # Re-analyze importers so imported symbol changes propagate.
    var reanalyzed = initHashSet[string]()
    reanalyzed.incl(uri)
    var changed = true
    var rounds = 0
    while changed and rounds < 4:
        changed = false
        inc rounds
        for otherUri, module in analysis.modules:
            if otherUri in reanalyzed: continue
            var references = false
            for token in module.tokens:
                if token.kind == Identifier and token.value == result.name:
                    references = true
                    break
            if references:
                analyzeModule(analysis, module)
                reanalyzed.incl(otherUri)
                changed = true

proc closeDocument*(analysis: Analysis, uri: string) =
    # keep module info (file may still be importable) but drop in-memory edits
    if uri in analysis.modules:
        let module = analysis.modules[uri]
        if module.path.len > 0 and fileExists(module.path):
            try:
                let source = readFile(module.path)
                discard updateModule(analysis, uri, source)
                analyzeModule(analysis, module)
            except CatchableError:
                discard

# ---- queries ------------------------------------------------------------------

proc findModule(analysis: Analysis, uri: string): ModuleInfo =
    if uri in analysis.modules: return analysis.modules[uri]
    let path = uriToPath(uri)
    if path.len > 0 and path in analysis.byPath: return analysis.byPath[path]
    nil

proc scopeAt*(module: ModuleInfo, line, column: int): Scope =
    ## Innermost scope whose span contains the 0-based position.
    let lspLine = line + 1
    let cursorColumn = column + 1
    var best = module.moduleScope
    var bestSpan = high(int)
    for candidate in module.scopes:
        if lspLine >= candidate.startLine and lspLine <= candidate.endLine:
            if lspLine == candidate.startLine and cursorColumn < candidate.startColumn:
                continue
            if lspLine == candidate.endLine and cursorColumn > candidate.endColumn:
                continue
            let span = candidate.endLine - candidate.startLine
            if span <= bestSpan or candidate.kind in {scFunction, scClass, scBlock}:
                if span <= bestSpan:
                    best = candidate
                    bestSpan = span
    best

proc symbolKindsForCompletion(symbol: Symbol): tuple[kind: int, detail: string] =
    case symbol.kind
    of skFunction:
        var parameters: seq[string] = @[]
        for parameter in symbol.parameters:
            var text = parameter.name
            if parameter.typeName.len > 0: text &= ": " & parameter.typeName
            if parameter.defaultValue != nil: text &= " = ..."
            parameters.add(text)
        (3, "func " & symbol.name & "(" & parameters.join(", ") & ") -> " &
            displayName(symbol.returnType))
    of skClass:
        (7, "class " & symbol.name)
    of skMethod:
        var parameters: seq[string] = @[]
        for parameter in symbol.parameters:
            var text = parameter.name
            if parameter.typeName.len > 0: text &= ": " & parameter.typeName
            if parameter.defaultValue != nil: text &= " = ..."
            parameters.add(text)
        (2, "(" & parameters.join(", ") & ") -> " & displayName(symbol.returnType))
    of skField:
        (5, displayName(symbol.typeRef))
    of skModule:
        (9, "module " & symbol.name)
    of skParameter, skVariable, skLoopVar:
        (6, displayName(symbol.typeRef))
    of skTypeAlias:
        (25, "typedef " & symbol.name)
    of skImport:
        (9, "import " & symbol.name)
    of skBuiltin:
        if symbol.typeRef != nil and symbol.typeRef.kind == tkType:
            (7, "built-in type " & symbol.name)
        else:
            (3, "built-in function " & symbol.name)

proc hoverForSymbol*(symbol: Symbol): string =
    if symbol.isNil: return ""
    let resolved = resolveAliases(symbol)
    if resolved.isNil: return ""
    var lines: seq[string] = @[]
    case resolved.kind
    of skFunction, skMethod:
        var parameters: seq[string] = @[]
        for parameter in resolved.parameters:
            var text = parameter.name
            if parameter.typeName.len > 0: text &= ": " & parameter.typeName
            if parameter.defaultValue != nil: text &= " = ..."
            parameters.add(text)
        let returnText = if resolved.returnType != nil and
                            resolved.returnType.kind != tkUnknown:
            " -> " & displayName(resolved.returnType) else: ""
        var header = (if resolved.kind == skMethod: "method " else: "func ")
        header &= resolved.name & "(" & parameters.join(", ") & ")" & returnText
        lines.add("```thm\n" & header & "\n```")
    of skClass:
        var header = "class " & resolved.name
        if resolved.bases.len > 0: header &= "(" & resolved.bases.join(", ") & ")"
        lines.add("```thm\n" & header & "\n```")
    of skField:
        var header = resolved.name
        if resolved.typeRef != nil and resolved.typeRef.kind != tkUnknown:
            header &= ": " & displayName(resolved.typeRef)
        lines.add("```thm\n" & header & "\n```")
    of skModule:
        let moduleLabel = if resolved.moduleName.len > 0: resolved.moduleName
                          else: resolved.name
        lines.add("```thm\nmodule " & moduleLabel & "\n```")
    of skTypeAlias:
        lines.add("```thm\ntypedef " & resolved.name & " = " & displayName(resolved.typeRef) & "\n```")
    of skImport:
        lines.add("```thm\n" & resolved.name & ": " & displayName(resolved.typeRef) & "\n```")
    of skBuiltin:
        var header = resolved.name
        if resolved.typeRef != nil and resolved.typeRef.kind == tkFunction:
            var parameters: seq[string] = @[]
            for parameter in resolved.parameters:
                var text = parameter.name
                if parameter.typeName.len > 0: text &= ": " & parameter.typeName
                parameters.add(text)
            header &= "(" & parameters.join(", ") & ")"
            if resolved.returnType != nil and resolved.returnType.kind != tkUnknown:
                header &= " -> " & displayName(resolved.returnType)
        lines.add("```thm\n" & header & "\n```")
        if resolved.documentation.len > 0: lines.add(resolved.documentation)
    of skVariable, skParameter, skLoopVar:
        var header = resolved.name
        if resolved.typeRef != nil and resolved.typeRef.kind != tkUnknown:
            header &= ": " & displayName(resolved.typeRef)
        lines.add("```thm\n" & header & "\n```")
    if resolved.documentation.len > 0 and resolved.kind notin {skBuiltin}:
        lines.add(resolved.documentation)
    lines.join("\n\n")

proc symbolAt*(analysis: Analysis, module: ModuleInfo, line, column: int): Symbol =
    ## Resolves the symbol under a 0-based cursor position.
    let lspLine = line + 1
    let cursorColumn = column + 1
    for token in module.tokens:
        if token.line == lspLine and token.column <= cursorColumn and
           cursorColumn <= token.endCol:
            if token.kind in {Identifier, True, False, None}:
                let name = token.value
                # Search usages first (most precise for members/imports)
                var matched = false
                var matchedSymbol: Symbol = nil
                for use in analysis.uses:
                    if use.uri == module.uri and use.line == token.line and
                       use.column == token.column:
                        matched = true
                        matchedSymbol = use.symbol
                        if use.symbol != nil and use.symbol.kind != skImport:
                            return use.symbol
                if matched and matchedSymbol != nil:
                    return matchedSymbol
                # Fallback: match by name position, then scope lookup
                let scope = scopeAt(module, line, column)
                var analyzer = Analyzer(analysis: analysis, module: module)
                let found = analyzer.lookupScoped(scope, name)
                if found != nil: return found
            elif token.kind == True or token.value == "true": return nil
            elif token.kind == Identifier:
                # cursor at the end boundary of an identifier: accept only if
                # no identifier starts exactly at the cursor column
                var nextIdentifier = false
                for other in module.tokens:
                    if other.line == lspLine and other.column == cursorColumn and
                       other.kind == Identifier:
                        nextIdentifier = true
                        break
                if nextIdentifier:
                    continue
                break
            else:
                # a non-identifier token ending at the cursor: keep looking
                continue
    nil

proc resolveImportedModule(analysis: Analysis, module: ModuleInfo,
                           moduleName: string): ModuleInfo =
    if moduleName.len == 0: return nil
    let path = resolveImportPath(analysis, moduleName, 0, module)
    if path.len == 0: return nil
    ensureModule(analysis, "file://" & path, path, moduleName)

proc completeExpression(analysis: Analysis, module: ModuleInfo,
                        scope: Scope): seq[CompletionItem] =
    result = @[]
    var seen = initHashSet[string]()
    var cursorScope = scope
    while cursorScope != nil:
        for name, symbol in cursorScope.symbols:
            if name in seen: continue
            seen.incl(name)
            let info = symbolKindsForCompletion(symbol)
            result.add(CompletionItem(label: name, kind: info.kind,
                                      detail: info.detail,
                                      documentation: symbol.documentation))
        cursorScope = cursorScope.parent
    for name, symbol in module.exports:
        if name in seen: continue
        seen.incl(name)
        let info = symbolKindsForCompletion(symbol)
        result.add(CompletionItem(label: name, kind: info.kind, detail: info.detail))
    for name, symbol in analysis.builtins:
        if name in seen: continue
        seen.incl(name)
        let info = symbolKindsForCompletion(symbol)
        result.add(CompletionItem(label: name, kind: info.kind, detail: info.detail,
                                  documentation: symbol.documentation))

proc completionForModule(analysis: Analysis, module: ModuleInfo, scope: Scope,
                         moduleName: string): seq[CompletionItem] =
    result = @[]
    var last = moduleName.split('.')[^1]
    # If the text ends with a dot, we want the members of that module
    let isMember = moduleName.endsWith(".")
    let targetName = if isMember: moduleName[0 .. ^2] else: moduleName
    if not isMember:
        # Complete the module name segments
        var prefix = moduleName
        var parentName = ""
        let dot = moduleName.rfind('.')
        if dot >= 0:
            prefix = moduleName[dot + 1 .. ^1]
            parentName = moduleName[0 ..< dot]
        var seen = initHashSet[string]()
        # Search configured search paths and the importer directory for modules
        var roots: seq[string] = @[]
        if module.path.len > 0: roots.add(parentDir(module.path))
        elif module.uri.startsWith("file://"): roots.add(parentDir(module.uri[7 .. ^1]))
        for entry in analysis.loader.searchPaths: roots.add(entry)
        roots.add(getCurrentDir())
        if parentName.len > 0:
            # list submodules of the resolved package instead of top-level modules
            let parent = resolveImportedModule(analysis, module, parentName)
            if parent != nil:
                for entry in discoverSubmodules(analysis, parent.path, parentName):
                    if entry.name.startsWith(prefix):
                        result.add(CompletionItem(label: entry.name, kind: 9,
                                                  detail: parentName & "." & entry.name))
                return result
        for root in roots:
            if root.len == 0 or not dirExists(root): continue
            for kind, path in walkDir(root):
                let filename = extractFilename(path)
                if kind == pcFile and filename.endsWith(".thm"):
                    let stem = filename[0 ..< filename.len - 4]
                    if stem == "__init__": continue
                    if stem.startsWith(prefix) and stem notin seen:
                        seen.incl(stem)
                        let fullName = if parentName.len > 0: parentName & "." & stem else: stem
                        result.add(CompletionItem(label: stem, kind: 9, detail: fullName))
                elif kind == pcDir and filename notin [".git", "node_modules", "nimcache", "src", "tests", "docs", "examples", "vscode-thm", "build"]:
                    let initPath = path / "__init__.thm"
                    let modulePath = path / (filename & ".thm")
                    if (fileExists(initPath) or fileExists(modulePath) or
                        fileExists(path / "main.thm")) and filename.startsWith(prefix) and
                       filename notin seen:
                        seen.incl(filename)
                        let fullName = if parentName.len > 0: parentName & "." & filename else: filename
                        result.add(CompletionItem(label: filename, kind: 9, detail: fullName))
        # built-in/default modules: default search path libraries
        for searchPath in analysis.loader.searchPaths:
            if not dirExists(searchPath): continue
            for kind, path in walkDir(searchPath):
                let filename = extractFilename(path)
                if kind == pcFile and filename.endsWith(".thm"):
                    let stem = filename[0 ..< filename.len - 4]
                    if stem.startsWith(prefix) and stem notin seen:
                        seen.incl(stem)
                        result.add(CompletionItem(label: stem, kind: 9,
                            detail: if parentName.len > 0: parentName & "." & stem else: stem))
        for name in analysis.byName.keys:
            let stem = if parentName.len > 0: name else: name.split('.')[0]
            if stem.startsWith(prefix) and stem notin seen:
                seen.incl(stem)
                result.add(CompletionItem(label: stem, kind: 9, detail: name))
        return result
    # member completion on dotted module path
    let target = resolveImportedModule(analysis, module, targetName)
    if target != nil:
        # Submodules first so they are easy to find
        for entry in discoverSubmodules(analysis, target.path, targetName):
            if entry.name notin result.mapIt(it.label):
                result.add(CompletionItem(label: entry.name, kind: 9,
                    detail: targetName & "." & entry.name))
        for name, symbol in target.exports:
            let info = symbolKindsForCompletion(symbol)
            result.add(CompletionItem(label: name, kind: info.kind, detail: info.detail,
                                      documentation: symbol.documentation))
        return result
    # maybe it's an alias in scope
    var analyzer = Analyzer(analysis: analysis, module: module)
    let symbol = analyzer.lookupScoped(scope, targetName)
    if symbol != nil:
        let resolved = resolveAliases(symbol)
        var modType: TypeRef
        if resolved.kind == skModule:
            modType = moduleType(resolved.moduleName, resolved.modulePath)
        elif resolved.typeRef != nil and resolved.typeRef.kind == tkModule:
            modType = resolved.typeRef
        if modType != nil:
            for member in analyzer.memberSymbols(modType, scope):
                let info = symbolKindsForCompletion(member)
                result.add(CompletionItem(label: member.name, kind: info.kind,
                                          detail: info.detail))
            return
    discard last

proc importContext*(analysis: Analysis, module: ModuleInfo, line, column: int):
        tuple[active: bool, afterFrom: bool, text: string, importStart: int] =
    ## Classifies the cursor position for import completion (0-based position).
    ## Returns the module text being typed (with a trailing "." when a member is
    ## requested) or `pkg\x00prefix` after `from pkg import`.
    let lspLine = line + 1
    let lines = module.source.splitLines()
    let full = if lspLine - 1 >= 0 and lspLine - 1 < lines.len: lines[lspLine - 1] else: ""
    let index = min(column, full.len)
    let lineText = if index > 0: full[0 ..< index] else: ""
    let cursorColumn = column + 1

    # Tokens of this line that start before the cursor.
    var tokens: seq[Token] = @[]
    for token in module.tokens:
        if token.line != lspLine: continue
        if token.column > cursorColumn: break
        if token.kind in {Newline, Semicolon}: break
        tokens.add(token)
    if tokens.len == 0: return (false, false, "", -1)

    proc isKeyword(token: Token, kinds: set[TokenKind]): bool =
        token.kind in kinds
    var fromIndex = -1
    var importIndex = -1
    for i, token in tokens:
        if token.kind == From and fromIndex < 0: fromIndex = i
        elif token.kind == Import and importIndex < 0: importIndex = i
        elif token.kind == Comma and importIndex < 0: return (false, false, "", -1)
    if fromIndex < 0 and importIndex < 0: return (false, false, "", -1)
    if fromIndex >= 0 and importIndex < 0:
        # `from <module>` before the `import` keyword
        let keywordAt = lineText.find("from")
        if keywordAt < 0: return (false, false, "", -1)
        return (true, true, lineText[keywordAt + 4 .. ^1].strip, fromIndex)
    if fromIndex >= 0 and fromIndex < importIndex:
        # `from pkg[.sub] import names` - module name between the keywords
        var parts: seq[string] = @[]
        for i in fromIndex + 1 ..< importIndex:
            let token = tokens[i]
            if token.kind == Identifier: parts.add(token.value)
            elif token.kind == Dot: parts.add(".")
            elif token.kind == Comma: break
        let moduleName = parts.join("").strip(chars = {'.'})
        var prefix = ""
        if tokens.len > importIndex + 1:
            var afterParts: seq[string] = @[]
            for i in importIndex + 1 ..< tokens.len:
                let token = tokens[i]
                if token.kind == Identifier: afterParts.add(token.value)
                elif token.kind == Comma: afterParts = @["__comma__"]
            let last = if afterParts.len > 0: afterParts[^1] else: ""
            if last.len > 0 and last != "__comma__":
                prefix = last
        return (true, false, moduleName & "\x00" & prefix, importIndex)
    # plain `import path` (possibly multiple, comma separated)
    var startIndex = importIndex + 1
    var moduleText = ""
    var indexInList = startIndex
    while indexInList < tokens.len:
        let token = tokens[indexInList]
        if token.kind == Comma:
            moduleText = ""
        elif token.kind == Identifier:
            if moduleText.len > 0 and not moduleText.endsWith("."):
                moduleText = ""
            moduleText &= token.value
        elif token.kind == Dot:
            moduleText &= "."
        elif token.kind == As:
            # `import a as b`: completion is not useful after the alias
            return (false, false, "", -1)
        else:
            break
        inc indexInList
    # trailing "." may not be tokenized as attached (e.g. `import a.` -> Dot token exists)
    let trimmed = lineText.strip(leading = true)
    # If the user typed a partial name after the last dot it is in tokens already.
    (true, false, moduleText, importIndex)

proc prefixAtCursor(module: ModuleInfo, line, column: int): tuple[prefix: string,
        startColumn: int] =
    ## Identifier prefix that the cursor is inside (0-based line/character).
    let lines = module.source.splitLines()
    let lspLine = line
    if lspLine < 0 or lspLine >= lines.len: return ("", column)
    let full = lines[lspLine]
    var index = min(column, full.len)
    var start = index
    while start > 0:
        let ch = full[start - 1]
        if ch.isAlphaNumeric or ch == '_' or ord(ch) > 127:
            dec start
        else:
            break
    (full[start ..< index], start)

proc evaluateExpression*(analysis: Analysis, module: ModuleInfo, scope: Scope,
                        expr: Expr): TypeRef =
    var analyzer = Analyzer(analysis: analysis, module: module,
                            currentClass: nil, currentFunction: nil, loopTypes: @[])
    analyzer.resolveType(scope, analyzer.analyzeExpr(scope, expr))

proc findReceiverExpression*(module: ModuleInfo, dotIndex: int): Option[Expr] =
    ## Parses the expression ending just before the `.` token.
    if dotIndex <= 0: return none(Expr)
    let dotToken = module.tokens[dotIndex]
    # Find the start of the receiver by scanning backwards over a simple
    # chain of identifiers / dots / brackets / parens / calls on the same line.
    var start = dotIndex - 1
    var depth = 0
    while start >= 0:
        let token = module.tokens[start]
        if token.line != dotToken.line and depth == 0:
            break
        if token.kind in {RParen, RBracket, RBrace}:
            inc depth
        elif token.kind in {LParen, LBracket, LBrace}:
            if depth == 0: break
            dec depth
        elif token.kind in {Identifier, Dot} or token.value in keywordWords:
            if depth > 0: break
        elif token.kind in {String, Integer, Float}:
            discard
        else:
            break
        dec start
    let first = start + 1
    if first >= dotIndex: return none(Expr)
    # Parse the slice of tokens as an expression.
    var slice: seq[Token] = @[]
    for index in first ..< dotIndex:
        slice.add(module.tokens[index])
    slice.add(Token(kind: Eof, value: "", line: dotToken.line, column: dotToken.column,
                    endLine: dotToken.line, endCol: dotToken.column))
    try:
        var parser = newParser(slice, module.path)
        let programs = parser.parse()
        if programs.statements.len > 0:
            return some(programs.statements[^1])
    except CatchableError:
        discard
    none(Expr)

proc completionQuery*(analysis: Analysis, uri: string, source: string,
                      line, column: int,
                      searchPaths: seq[string] = @[]): seq[CompletionItem] =
    ## Main completion entry point (0-based line/character).
    for path in searchPaths:
        if path.len > 0 and path notin analysis.loader.searchPaths:
            analysis.loader.addSearchPath(path)
    var module = analysis.modules.getOrDefault(uri)
    if module == nil or module.source != source:
        discard openDocument(analysis, uri, source)
        module = analysis.modules[uri]
    if module == nil: return @[]
    let scope = scopeAt(module, line, column)
    result = @[]

    # 1. Import statement completion
    let context = importContext(analysis, module, line, column)
    if context.active:
        if context.text.contains("\x00"):
            let pieces = context.text.split("\x00")
            let fromModule = pieces[0]
            let prefix = if pieces.len > 1: pieces[1] else: ""
            let target = resolveImportedModule(analysis, module, fromModule)
            if target != nil:
                for name, symbol in target.exports:
                    if prefix.len == 0 or name.startsWith(prefix):
                        let info = symbolKindsForCompletion(symbol)
                        result.add(CompletionItem(label: name, kind: info.kind,
                                                  detail: info.detail))
                for entry in discoverSubmodules(analysis, target.path, fromModule):
                    if prefix.len == 0 or entry.name.startsWith(prefix):
                        result.add(CompletionItem(label: entry.name, kind: 9,
                                                  detail: fromModule & "." & entry.name))
            return result
        if context.afterFrom:
            # `from <module>` or `from pkg.`
            let text = context.text
            if text.endsWith("."):
                let base = text[0 ..< text.len - 1]
                let target = resolveImportedModule(analysis, module, base)
                if target != nil:
                    for entry in discoverSubmodules(analysis, target.path, base):
                        result.add(CompletionItem(label: entry.name, kind: 9,
                                                  detail: base & "." & entry.name))
                    return result
            # list matching module names from search paths
            let dot = text.rfind('.')
            let prefix = if dot >= 0: text[dot + 1 .. ^1] else: text
            let parentName = if dot >= 0: text[0 ..< dot] else: ""
            if parentName.len > 0:
                let target = resolveImportedModule(analysis, module, parentName)
                if target != nil:
                    for entry in discoverSubmodules(analysis, target.path, parentName):
                        if entry.name.startsWith(prefix):
                            result.add(CompletionItem(label: entry.name, kind: 9,
                                                      detail: parentName & "." & entry.name))
            return completionForModule(analysis, module, scope, text)
        return completionForModule(analysis, module, scope, context.text)

    # 2. Attribute completion: `receiver.` or `receiver.pref`
    var dotIndex = -1
    for index, token in module.tokens:
        if token.line == line + 1 and token.column <= column + 1 and
           (token.kind == Dot):
            dotIndex = index
        elif token.line == line + 1 and token.column > column + 1:
            break
    if dotIndex >= 0:
        # ensure the cursor is within the attribute name (or right after the dot)
        let receiver = findReceiverExpression(module, dotIndex)
        if receiver.isSome:
            let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
            var analyzer = Analyzer(analysis: analysis, module: module)
            var members: seq[Symbol] = @[]
            if receiverType.kind == tkModule:
                let loadedModule = analyzer.moduleFor(receiverType)
                if loadedModule != nil:
                    for name, symbol in loadedModule.exports: members.add(symbol)
                    for entry in discoverSubmodules(analysis, loadedModule.path, loadedModule.name):
                        if entry.name notin members.mapIt(it.name):
                            var sub = Symbol(name: entry.name, kind: skModule,
                                moduleName: entry.name, modulePath: entry.path,
                                typeRef: moduleType(entry.name, entry.path))
                            members.add(sub)
                else:
                    # imported module symbol by name: use members attached at import time
                    var symbol: Symbol = nil
                    for candidateUse in analysis.uses:
                        if candidateUse.uri == uri and candidateUse.name == receiverType.name and
                           candidateUse.symbol.kind == skModule:
                            symbol = candidateUse.symbol
                    if symbol == nil:
                        symbol = analyzer.lookupScoped(scope, receiverType.name)
                    if symbol != nil and symbol.kind == skModule:
                        for memberName, memberSymbol in symbol.members:
                            members.add(memberSymbol)
            else:
                members = analyzer.memberSymbols(receiverType, scope)
                let klass = analyzer.classSymbolFor(receiverType, scope)
                if klass != nil:
                    # include inherited members that were collected via baseSymbols
                    discard
            for member in members:
                if member.name.len == 0: continue
                if member.name.startsWith("__") and member.name notin ["__init__"]: continue
                let info = symbolKindsForCompletion(member)
                result.add(CompletionItem(label: member.name, kind: info.kind,
                                          detail: info.detail,
                                          documentation: member.documentation))
            if result.len > 0:
                return result
            # Receiver has no attributes (int/bool/...) or an unknown type:
            # fall through to general expression completion.

    # 3. Named argument completion inside a call: `test(x=...` -> y=
    let namedArgs = block:
        var resultItems: seq[CompletionItem] = @[]
        # Find the innermost open '(' before the cursor
        var stack: seq[int] = @[]
        for index, token in module.tokens:
            if token.line > line + 1: break
            if token.line == line + 1 and token.column > column + 1: break
            case token.kind
            of LParen: stack.add(index)
            of RParen:
                if stack.len > 0: stack.setLen(stack.len - 1)
            else: discard
        if stack.len > 0:
            let open = stack[^1]
            if open > 0 and module.tokens[open - 1].kind in {Identifier}:
                let calleeName = module.tokens[open - 1].value
                # collect already-used keyword arguments at depth 0
                var used = initHashSet[string]()
                var depth = 0
                var i = open + 1
                while i < module.tokens.len:
                    let token = module.tokens[i]
                    if token.line > line + 1 or (token.line == line + 1 and token.column > column + 1):
                        break
                    case token.kind
                    of LParen, LBracket, LBrace: inc depth
                    of RParen, RBracket, RBrace:
                        if depth > 0: dec depth
                    of Assign:
                        if depth == 0 and i > open + 1 and module.tokens[i - 1].kind == Identifier:
                            used.incl(module.tokens[i - 1].value)
                    else: discard
                    inc i
                var analyzer = Analyzer(analysis: analysis, module: module)
                let symbol = analyzer.lookupScoped(scope, calleeName)
                var parameters: seq[Parameter] = @[]
                if symbol != nil:
                    let resolved = resolveAliases(symbol)
                    parameters = resolved.parameters
                else:
                    # search imported modules for the function name
                    for otherUri, otherModule in analysis.modules:
                        if otherUri == module.uri: continue
                        if calleeName in otherModule.exports:
                            parameters = otherModule.exports[calleeName].parameters
                            break
                for parameter in parameters:
                    if parameter.name.len == 0 or parameter.name in used: continue
                    resultItems.add(CompletionItem(label: parameter.name & "=", kind: 5,
                                                   detail: "Named argument"))
        resultItems
    for item in namedArgs: result.add(item)

    # 4. General expression completion: scope symbols + module exports + builtins
    let prefixInfo = prefixAtCursor(module, line, column)
    let prefix = prefixInfo.prefix
    var seen = initHashSet[string]()
    # current and enclosing scopes
    var cursorScope = scope
    while cursorScope != nil:
        for name, symbol in cursorScope.symbols:
            if name in seen: continue
            seen.incl(name)
            if prefix.len == 0 or name.startsWith(prefix):
                let info = symbolKindsForCompletion(symbol)
                result.add(CompletionItem(label: name, kind: info.kind,
                                          detail: info.detail,
                                          documentation: symbol.documentation))
        cursorScope = cursorScope.parent
    for name, symbol in module.exports:
        if name in seen: continue
        seen.incl(name)
        if prefix.len == 0 or name.startsWith(prefix):
            let info = symbolKindsForCompletion(symbol)
            result.add(CompletionItem(label: name, kind: info.kind, detail: info.detail))
    # imported modules' exported members are accessed via the module name only
    for name, symbol in analysis.builtins:
        if name in seen: continue
        seen.incl(name)
        if prefix.len == 0 or name.startsWith(prefix):
            let info = symbolKindsForCompletion(symbol)
            result.add(CompletionItem(label: name, kind: info.kind, detail: info.detail,
                                      documentation: symbol.documentation))
    for word in keywordWords:
        if word in seen: continue
        seen.incl(word)
        if prefix.len == 0 or word.startsWith(prefix):
            result.add(CompletionItem(label: word, kind: 14, detail: "keyword"))

proc hoverQuery*(analysis: Analysis, uri: string, line, column: int): tuple[
        contents: string, hasRange: bool, startLine, startColumn,
        endLine, endColumn: int] =
    let module = analysis.modules.getOrDefault(uri)
    if module == nil: return
    let targetLine = line + 1
    let targetColumn = column + 1
    for token in module.tokens:
        if token.line == targetLine and token.column <= targetColumn and
           targetColumn <= token.endCol and token.kind == Identifier:
            var symbol = symbolAt(analysis, module, line, column)
            if symbol == nil:
                # Try attribute receiver resolution: `receiver.attr`
                var index = -1
                for i, t in module.tokens:
                    if t.line == token.line and t.column == token.column:
                        index = i
                        break
                if index >= 2 and module.tokens[index - 1].kind == Dot:
                    let receiver = findReceiverExpression(module, index - 1)
                    if receiver.isSome:
                        let scope = scopeAt(module, line, column)
                        let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
                        var analyzer = Analyzer(analysis: analysis, module: module)
                        symbol = analyzer.memberSymbol(receiverType, token.value, scope)
            if symbol != nil:
                let text = hoverForSymbol(symbol)
                if text.len > 0:
                    return (text, true, token.line - 1, token.column - 1,
                            token.endLine - 1, token.endCol - 1)
            break
    # Fallback: hover over a dotted expression or a value (show inferred type)
    let scope = scopeAt(module, line, column)
    for token in module.tokens:
        if token.line == targetLine and token.column <= targetColumn and
           targetColumn <= token.endCol:
            if token.kind == Identifier:
                let found = block:
                    var analyzer = Analyzer(analysis: analysis, module: module)
                    analyzer.lookupScoped(scope, token.value)
                if found != nil:
                    return (hoverForSymbol(found), true, token.line - 1,
                            token.column - 1, token.endLine - 1, token.endCol - 1)
            break
    ("", false, 0, 0, 0, 0)

proc definitionQuery*(analysis: Analysis, uri: string, line, column: int):
        Option[tuple[uri: string, line, column, endLine, endColumn: int]] =
    let module = analysis.modules.getOrDefault(uri)
    if module == nil: return none(tuple[uri: string, line, column, endLine, endColumn: int])
    var symbol = symbolAt(analysis, module, line, column)
    if symbol == nil:
        let targetLine = line + 1
        let targetColumn = column + 1
        for index, token in module.tokens:
            if token.line == targetLine and token.column <= targetColumn and
               targetColumn <= token.endCol and token.kind == Identifier:
                if index >= 2 and module.tokens[index - 1].kind == Dot:
                    let receiver = findReceiverExpression(module, index - 1)
                    if receiver.isSome:
                        let scope = scopeAt(module, line, column)
                        let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
                        var analyzer = Analyzer(analysis: analysis, module: module)
                        symbol = analyzer.memberSymbol(receiverType, token.value, scope)
                break
    if symbol == nil: return none(tuple[uri: string, line, column, endLine, endColumn: int])
    let resolved = resolveAliases(symbol)
    if resolved == nil: return none(tuple[uri: string, line, column, endLine, endColumn: int])
    if resolved.originUri.len == 0 or resolved.line <= 0:
        return none(tuple[uri: string, line, column, endLine, endColumn: int])
    let originUri = if resolved.originUri == "builtin://thm": ""
                     elif resolved.originUri.len > 0: resolved.originUri
                     elif resolved.originPath.len > 0: "file://" & resolved.originPath
                     else: ""
    if originUri.len == 0: return none(tuple[uri: string, line, column, endLine, endColumn: int])
    some((originUri, resolved.line - 1, resolved.column - 1,
          max(resolved.endLine - 1, resolved.line - 1),
          max(resolved.endColumn - 1, resolved.column - 1)))

proc referencesQuery*(analysis: Analysis, uri: string, line, column: int,
                      includeDeclaration: bool):
        seq[tuple[uri: string, line, column, endLine, endColumn: int]] =
    result = @[]
    let module = analysis.modules.getOrDefault(uri)
    if module == nil: return
    var symbol = symbolAt(analysis, module, line, column)
    if symbol == nil: return
    let target = resolveAliases(symbol)
    var seen = initHashSet[string]()
    for use in analysis.uses:
        let resolved = resolveAliases(use.symbol)
        let same = resolved == target or
                   (target.kind == skClass and resolved.kind == skClass and
                    resolved.name == target.name)
        if not same: continue
        if use.isDefinition and not includeDeclaration: continue
        let key = use.uri & ":" & $use.line & ":" & $use.column
        if key in seen: continue
        seen.incl(key)
        result.add((use.uri, use.line - 1, use.column - 1,
                    max(use.endLine - 1, use.line - 1),
                    max(use.endColumn - 1, use.column - 1)))

proc signatureQuery*(analysis: Analysis, uri: string, line, column: int):
        tuple[signature: Option[SignatureInfo], activeParameter: int] =
    ## Finds the innermost call whose '(' is open at the cursor.
    let module = analysis.modules.getOrDefault(uri)
    if module == nil: return (none(SignatureInfo), 0)
    var stack: seq[int] = @[]
    var commas = 0
    var topCommas: seq[int] = @[]
    for index, token in module.tokens:
        if token.line > line + 1: break
        if token.line == line + 1 and token.column >= column + 1: break
        case token.kind
        of LParen:
            stack.add(index)
            topCommas.add(0)
        of RParen:
            if stack.len > 0:
                stack.setLen(stack.len - 1)
                topCommas.setLen(topCommas.len - 1)
        of Comma:
            if stack.len > 0:
                # a comma at the top nesting level advances the active param
                var depth = 0
                for i in stack[^1] + 1 ..< index:
                    case module.tokens[i].kind
                    of LParen, LBracket, LBrace: inc depth
                    of RParen, RBracket, RBrace:
                        if depth > 0: dec depth
                    else: discard
                if depth == 0 and topCommas.len > 0: inc topCommas[^1]
        else: discard
    if stack.len == 0: return (none(SignatureInfo), 0)
    let open = stack[^1]
    let active = if topCommas.len > 0: topCommas[^1] else: 0
    if open == 0: return (none(SignatureInfo), 0)
    let calleeToken = module.tokens[open - 1]
    var calleeSymbol: Symbol = nil
    if calleeToken.kind == Identifier:
        if open >= 3 and module.tokens[open - 2].kind == Dot:
            let receiver = findReceiverExpression(module, open - 2)
            if receiver.isSome:
                let scope = scopeAt(module, line, column)
                let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
                var analyzer = Analyzer(analysis: analysis, module: module)
                calleeSymbol = analyzer.memberSymbol(receiverType, calleeToken.value, scope)
        if calleeSymbol == nil:
            let scope = scopeAt(module, line, column)
            var analyzer = Analyzer(analysis: analysis, module: module)
            calleeSymbol = analyzer.lookupScoped(scope, calleeToken.value)
            if calleeSymbol != nil:
                let resolved = resolveAliases(calleeSymbol)
                if resolved.kind == skImport and resolved.parameters.len > 0:
                    calleeSymbol = resolved
    elif calleeToken.kind == Dot:
        # method on receiver
        let receiver = findReceiverExpression(module, open - 1)
        if receiver.isSome:
            let scope = scopeAt(module, line, column)
            let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
            var analyzer = Analyzer(analysis: analysis, module: module)
            # callee is the attribute before '('
            if open >= 1 and module.tokens[open - 1].kind == RParen:
                discard
    if calleeSymbol == nil:
        # Builtin methods on receiver (e.g. `"a".split(` or `xs.append(`)
        if open >= 2 and module.tokens[open - 2].kind == Identifier:
            let receiver = findReceiverExpression(module, open - 2)
            if receiver.isSome:
                let scope = scopeAt(module, line, column)
                let receiverType = evaluateExpression(analysis, module, scope, receiver.get)
                for entry in builtinMethodsFor(receiverType.kind):
                    if entry.name == calleeToken.value:
                        return (some(SignatureInfo(
                            label: entry.name & "(" & entry.params.join(", ") & ")",
                            parameters: entry.params)), active)
        return (none(SignatureInfo), 0)
    let resolved = resolveAliases(calleeSymbol)
    if resolved.kind == skClass:
        # Constructor: find __init__ parameters
        var constructorParams: seq[Parameter] = @[]
        var constructor: Symbol = nil
        var visited = initHashSet[string]()
        proc findInit(klass: Symbol): Symbol =
            if klass.isNil or klass.name in visited: return nil
            visited.incl(klass.name)
            if "__init__" in klass.members and klass.members["__init__"].parameters.len > 0:
                return klass.members["__init__"]
            for base in klass.baseSymbols:
                let found = findInit(base)
                if found != nil: return found
            nil
        constructor = findInit(resolved)
        if constructor != nil:
            var parameters: seq[string] = @[]
            for index, parameter in constructor.parameters:
                if index == 0 and parameter.name == "self": continue
                var text = parameter.name
                if parameter.typeName.len > 0: text &= ": " & parameter.typeName
                parameters.add(text)
            let label = resolved.name & "(" & parameters.join(", ") & ")"
            return (some(SignatureInfo(label: label, parameters: parameters)), active)
        return (none(SignatureInfo), 0)
    if resolved.kind == skMethod and resolved.parameters.len > 0:
        # Skip `self` for bound methods
        var parameters: seq[string] = @[]
        for index, parameter in resolved.parameters:
            if index == 0 and parameter.name == "self": continue
            var text = parameter.name
            if parameter.typeName.len > 0: text &= ": " & parameter.typeName
            parameters.add(text)
        return (some(SignatureInfo(label: resolved.name & "(" & parameters.join(", ") & ")",
                                   parameters: parameters)), active)
    if resolved.kind in {skFunction, skMethod, skImport, skBuiltin} and
       resolved.parameters.len > 0 or resolved.kind in {skBuiltin} and
       resolved.typeRef != nil and resolved.typeRef.kind == tkFunction:
        var parameters: seq[string] = @[]
        for parameter in resolved.parameters:
            var text = parameter.name
            if parameter.typeName.len > 0: text &= ": " & parameter.typeName
            parameters.add(text)
        return (some(SignatureInfo(label: resolved.name & "(" & parameters.join(", ") & ")",
                                   parameters: parameters)), active)
    (none(SignatureInfo), 0)

proc documentSymbolsQuery*(analysis: Analysis, uri: string): seq[DocumentSymbolInfo] =
    result = @[]
    let module = analysis.modules.getOrDefault(uri)
    if module == nil: return
    proc addSymbols(scope: Scope, into: var seq[DocumentSymbolInfo]) =
        for name in module.exports.keys:
            let symbol = resolveAliases(module.exports[name])
            if symbol == nil: continue
            if symbol.kind notin {skFunction, skClass, skVariable, skTypeAlias}:
                continue
            if symbol.originUri.len > 0 and symbol.originUri != module.uri:
                continue
            if symbol.line <= 0: continue
            var info = DocumentSymbolInfo(name: symbol.name,
                kind: case symbol.kind
                    of skFunction: 12
                    of skClass: 5
                    of skTypeAlias: 14
                    else: 13,
                line: symbol.line - 1, column: symbol.column - 1,
                endLine: symbol.endLine - 1, endColumn: symbol.endColumn - 1)
            if symbol.kind == skClass:
                for memberName, member in symbol.members:
                    if member.line <= 0: continue
                    info.children.add(DocumentSymbolInfo(name: member.name,
                        kind: if member.kind in {skMethod, skFunction}: 6 else: 8,
                        line: member.line - 1, column: member.column - 1,
                        endLine: member.endLine - 1, endColumn: member.endColumn - 1))
            into.add(info)
    var symbols: seq[DocumentSymbolInfo] = @[]
    addSymbols(module.moduleScope, symbols)
    # preserve declaration order by line
    symbols.sort(proc(a, b: DocumentSymbolInfo): int = cmp(a.line, b.line))
    for symbol in symbols:
        if symbol.name.len == 4 and symbol.name == "mydict":
            discard
        result.add(symbol)
