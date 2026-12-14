#
# Tree-walking interpreter for Thm.
#
# Responsibilities (kept separate on purpose):
#   * name resolution / scoping                -> environment/environment.nim
#   * value semantics, equality, keys, repr    -> runtime/values.nim
#   * native value methods                     -> runtime/methods.nim
#   * user-visible exceptions, tracebacks      -> runtime/errors.nim
#   * built-in *functions* (print, len, ...)   -> modules/builtins.nim
#   * locating and caching modules             -> loader/loader.nim
#
# This module owns only the AST execution rules: statements, expressions,
# function calls and argument binding, classes/MRO, try/finally, and module
# execution through the loader.
#

import std/tables
import std/strutils
import std/math
import std/algorithm
import std/os

import ../parser/ast
import ../parser/token
import ../parser/lexer
import ../parser/parser
import ../environment/environment
import ../loader/loader
import ../errors/error as errorModule
import ../runtime/values
import ../runtime/errors
import ../runtime/methods
import ../modules/builtins as builtinModule
import ../semantic/validate as semantic
export semantic
export environment

var controlCRequested = false

proc captureControlC() {.noconv.} =
    controlCRequested = true

proc installInterruptHandler*() =
    ## Defer Ctrl-C handling to the interpreter so it can report a Thm traceback.
    setControlCHook(captureControlC)

export ast
export values

type
    Interpreter* = ref object of Visitor
        filePath*: string
        globals*: Environment
        environment*: Environment
        loader*: ModuleLoader
        ## cache: absolute module path -> module value
        modules*: Table[string, Value]
        ## modules currently being executed (circular import detection)
        loading*: seq[string]
        frames: seq[StackFrame]
        currentFunction: FunctionObj
        sourceStack: seq[string]
        ## depth of the current function call (return outside a function)
        callDepth: int
        currentException: Value
        installedBuiltins: seq[string]
        ## class whose body defines the method currently executing (for super)
        currentClass: Value

# ---- forward declarations ---------------------------------------------------

proc executeBlock*(self: Interpreter, statements: seq[Expr]): Value
proc evalBinary(self: Interpreter, operatorKind: TokenKind, leftValue,
                rightValue: Value, location: SourceLocation): Value
proc callValue*(self: Interpreter, callee: Value, arguments: seq[Value],
                location: SourceLocation): Value
proc getAttribute(self: Interpreter, objectValue: Value, attribute: string,
                  location: SourceLocation): Value
proc lookupClassValue(self: Interpreter, klass: Value, name: string): Value
proc iterableItems*(self: Interpreter, value: Value,
                    location: SourceLocation): seq[Value]
proc typeMatches(self: Interpreter, value: Value, expected: string,
        classValue: Value): bool
proc exceptionNameOf(self: Interpreter, value: Value): string
proc exceptionMessage(self: Interpreter, value: Value): string
proc raiseWithTrace(self: Interpreter, error: ThmError) {.noreturn.}
proc instantiate(self: Interpreter, klass: Value, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]],
                 location: SourceLocation): Value
proc invoke(self: Interpreter, callee: Value, arguments: seq[Value],
            keywords: seq[tuple[name: string, value: Value]],
            location: SourceLocation): Value
proc staticMethod(function: Value): Value
proc applyDecorator(self: Interpreter, decorator: Expr, target: Value,
                    location: SourceLocation): Value
proc applyMethodDecorator(self: Interpreter, decorator: Expr, methodValue, klass: Value,
                          methodName: string, location: SourceLocation): Value
proc buildClass(self: Interpreter, expr: ClassExpr): Value
proc findProperty(klass: Value, name: string): PropertyObj
proc assignTarget*(self: Interpreter, target: Expr, value: Value,
                  location: SourceLocation)
proc executeImport(self: Interpreter, expr: ImportExpr, location: SourceLocation): Value
proc normalizeError*(self: Interpreter, exceptionName, message: string,
                     location: SourceLocation) {.noreturn.}

# ---- helpers ----------------------------------------------------------------

proc lineAt*(self: Interpreter, location: SourceLocation): string =
    if location.file.len == 0 or location.line <= 0:
        return ""
    sourceLineAt(self.sourceStack[self.sourceStack.len - 1], location.line)

proc sourceOf(filePath: string): string =
    try:
        readFile(filePath)
    except CatchableError:
        ""

proc currentLocation(self: Interpreter, expr: Expr): SourceLocation =
    var location = expr.sourceLoc
    if location.file.len == 0:
        location.file = self.filePath
    location

proc frameFor(self: Interpreter, name: string,
        location: SourceLocation): StackFrame =
    StackFrame(file: location.file, line: location.line, column: location.column,
               inBlock: name, source: self.lineAt(location))

proc tracebackAt(self: Interpreter, location: SourceLocation): seq[StackFrame] =
    var traceback: seq[StackFrame] = @[]
    traceback.add(self.frameFor(if self.currentFunction !=
            nil: self.currentFunction.name
                                else: "<module>", location))
    for index in countdown(self.frames.len - 1, 0):
        traceback.add(self.frames[index])
    traceback

proc attachTrace(self: Interpreter, thrown: ThmError) =
    if thrown.traceback.len == 0:
        thrown.traceback = self.tracebackAt(thrown.location)

proc errorFromThrow(self: Interpreter, thrown: ThrowSignal): ThmError =
    result = newThmError(self.exceptionNameOf(thrown.value),
                         self.exceptionMessage(thrown.value), thrown.location)
    result.traceback = thrown.traceback
    self.attachTrace(result)

proc raiseWithTrace(self: Interpreter, error: ThmError) {.noreturn.} =
    self.attachTrace(error)
    raise error

proc normalizeError*(self: Interpreter, exceptionName, message: string,
                     location: SourceLocation) {.noreturn.} =
    self.raiseWithTrace(newThmError(exceptionName, message, location))

proc checkInterrupt(self: Interpreter, location: SourceLocation) =
    if controlCRequested:
        controlCRequested = false
        self.normalizeError("KeyboardInterrupt", "", location)

proc rethrow(self: Interpreter, error: ref ValueError,
        location: SourceLocation) {.noreturn.} =
    ## Native helpers tag their errors as "Name\x00message"; untagged errors
    ## become RuntimeError.
    let parts = error.msg.split('\0', maxsplit = 1)
    if parts.len == 2:
        self.normalizeError(parts[0], parts[1], location)
    self.normalizeError("RuntimeError", error.msg, location)

proc operatorSymbol(kind: TokenKind): string =
    case kind
    of Add: "+"
    of Sub: "-"
    of Mul: "*"
    of Div: "/"
    of Mod: "%"
    of Power: "**"
    of FloorDiv: "//"
    of EqEq: "=="
    of Neq: "!="
    of Lt: "<"
    of LtEq: "<="
    of Gt: ">"
    of GtEq: ">="
    of In: "in"
    of NotIn: "not in"
    of Is: "is"
    of IsNot: "is not"
    of And: "and"
    of Or: "or"
    of BitwiseAnd: "&"
    of BitwiseOr: "|"
    of BitwiseXor: "^"
    of ShiftLeft: "<<"
    of ShiftRight: ">>"
    else: $kind

# ---- constructors -----------------------------------------------------------

proc installBuiltins(self: Interpreter)
proc valueIsInstance*(self: Interpreter, value: Value, candidate: Value): bool
proc assignAttribute*(self: Interpreter, objectValue: Value, name: string, newValue: Value, location: SourceLocation)

proc newInterpreter*(filePath = "", moduleSearchPaths: openArray[string] = []): Interpreter =
    var loader = newModuleLoader(@["."])
    if filePath.len > 0:
        loader.addSearchPath(parentDir(absolutePath(filePath)))
        loader.baseDirectory = parentDir(absolutePath(filePath))
    for searchPath in moduleSearchPaths:
        loader.addSearchPath(searchPath)
    result = Interpreter(
        filePath: filePath,
        globals: newEnvironment(),
        environment: nil,
        loader: loader,
        modules: initTable[string, Value](),
        loading: @[],
        frames: @[],
        callDepth: 0,
        installedBuiltins: @[],
        currentClass: noneValue()
    )
    result.environment = result.globals
    result.sourceStack.add(sourceOf(filePath))
    result.installBuiltins()

proc installRuntimeHooks() =
    ## One-time wiring of the hooks built-in functions use to reach the
    ## runtime (implemented without capturing a specific interpreter).
    builtinModule.installHooks(builtinModule.BuiltinHooks(
        typeNameOf: proc(value: Value): string = typeName(value),
        makeIterator: proc(value: Value): seq[Value] =
            case value.kind
            of vkList: result = value.listValue
            of vkTuple: result = value.tupleValue
            of vkSet: result = value.setValue
            of vkString:
                for c in value.stringValue:
                    result.add(stringValue($c))
            of vkDict:
                for key in value.dictValue.keys:
                    result.add(stringValue(originalKey(key)))
            else:
                fail("TypeError", "'" & typeName(value) & "' object is not iterable"),
        caseOf: proc(value: Value, candidate: Value): bool =
            if candidate.kind == vkNative:
                let name = candidate.nativeValue.name
                case name
                of "int": return value.kind in {vkInt, vkBool}
                of "float": return value.kind == vkFloat
                of "str": return value.kind == vkString
                of "bool": return value.kind == vkBool
                of "none": return value.kind == vkNone
                of "list": return value.kind == vkList
                of "dict": return value.kind == vkDict
                of "tuple": return value.kind == vkTuple
                of "set": return value.kind == vkSet
                of "function":
                    return value.kind in {vkFunction, vkNative, vkBoundMethod}
                else: return false
            if candidate.kind == vkClass:
                let name = candidate.classValue.name
                if name == "object": return true
                if name == "type": return value.kind == vkClass
                if candidate.classValue.isException:
                    return value.kind == vkInstance and
                           value.instanceValue.klass.classValue.isException
                if name in ["int", "float", "str", "bool", "none", "list", "dict", "set",
                            "tuple", "function"]:
                    if name == "int": return value.kind in {vkInt, vkBool}
                    return typeName(value) == name
                if value.kind != vkInstance: return false
                for entry in value.instanceValue.klass.classValue.mro:
                    if entry.classValue.name == name: return true
                return false
            if candidate.kind == vkString:
                return typeName(value) == candidate.stringValue
            false,
        attributeOf: proc(value: Value, name: string): Value =
            case value.kind
            of vkModule:
                if name in value.moduleValue.namespace:
                    return value.moduleValue.namespace[name]
            of vkInstance:
                if name in value.instanceValue.fields:
                    return value.instanceValue.fields[name]
                for entry in value.instanceValue.klass.classValue.mro:
                    if name in entry.classValue.attrs:
                        return entry.classValue.attrs[name]
            of vkClass:
                for entry in value.classValue.mro:
                    if name in entry.classValue.attrs:
                        return entry.classValue.attrs[name]
            else:
                discard
            fail("AttributeError", "'" & typeName(value) & "' object has no attribute '" &
                 name & "'"),
        setAttributeOf: proc(value: Value, name: string, newValue: Value) =
            case value.kind
            of vkInstance:
                value.instanceValue.fields[name] = newValue
            of vkClass:
                value.classValue.attrs[name] = newValue
            of vkModule:
                value.moduleValue.namespace[name] = newValue
            else:
                fail("AttributeError", "'" & typeName(value) &
                     "' object attribute '" & name & "' is not writable")))

proc installBuiltins(self: Interpreter) =
    ## Installs the built-in function registry into the global scope. The
    ## registry is the single definition of every built-in name.
    installRuntimeHooks()
    let registry = newBuiltinRegistry()
    for name in registry.names():
        let function = registry.get(name)
        let native = NativeObj(name: name, fn: function)
        self.globals.define(name, nativeValue(native))
        self.installedBuiltins.add(name)
    self.globals.define("true", boolValue(true))
    self.globals.define("false", boolValue(false))
    self.globals.define("none", noneValue())
    for classPair in [("Exception", ""), ("ValueError", "Exception"),
                      ("TypeError", "Exception"), ("NameError", "Exception"),
                      ("AttributeError", "Exception"), ("IndexError", "Exception"),
                      ("KeyError", "Exception"), ("RuntimeError", "Exception"),
                      ("ZeroDivisionError", "RuntimeError"),
                      ("ImportError", "Exception"), ("StopIteration", "Exception")]:
        let klass = ClassObj(name: classPair[0], bases: @[], isException: true,
                             parentException: classPair[1])
        klass.mro = @[classValue(klass)]
        self.globals.define(classPair[0], classValue(klass))
    self.globals.define("__name__", stringValue("__main__"))

proc withSource*(self: Interpreter, source: string) =
    if self.sourceStack.len > 0:
        self.sourceStack[self.sourceStack.len - 1] = source
    else:
        self.sourceStack.add(source)

proc lookup*(self: Interpreter, name: string): tuple[found: bool,
        value: Value] =
    self.environment.lookup(name)

proc defineGlobal*(self: Interpreter, name: string, value: Value) =
    self.globals.define(name, value)

proc setVariable*(self: Interpreter, name: string, value: Value,
                  globalNames: seq[string] = @[]) =
    if name in globalNames:
        self.globals.define(name, value)
        return
    if not self.environment.assign(name, value):
        self.environment.define(name, value)

# ---- exceptions -------------------------------------------------------------

proc userExceptionNames*(self: Interpreter): seq[string] =
    ## Names of user-defined exception classes, derived from the class
    ## hierarchy instead of a second hard-coded list.
    for _, value in self.globals.values:
        if value.kind == vkClass and value.classValue.isException:
            result.add(value.classValue.name)

proc exceptionValue(self: Interpreter, exceptionName, message: string): Value =
    for _, value in self.globals.values:
        if value.kind == vkClass and value.classValue.name == exceptionName:
            var attributes = initTable[string, Value]()
            attributes["message"] = stringValue(message)
            attributes["msg"] = stringValue(message)
            let instance = InstanceObj(klass: value, fields: attributes,
                                       superReceiver: noneValue())
            return instanceValue(instance)
    stringValue(message)

proc exceptionNameOf(self: Interpreter, value: Value): string =
    case value.kind
    of vkInstance:
        return value.instanceValue.klass.classValue.name
    of vkString:
        let text = value.stringValue
        let bracket = text.find('(')
        let head = if bracket >= 0: text[0 ..< bracket] else: text
        return head.strip()
    of vkClass:
        return value.classValue.name
    else:
        return ""

proc isSubclass(self: Interpreter, klass: Value, baseName: string): bool =
    for entry in klass.classValue.mro:
        if entry.classValue.name == baseName:
            return true
    false

proc valueMatchesException(self: Interpreter, value: Value,
                           exceptionName: string): bool =
    if exceptionName.len == 0:
        return true
    let actual = self.exceptionNameOf(value)
    if actual == exceptionName:
        return true
    if value.kind == vkInstance:
        return self.isSubclass(value.instanceValue.klass, exceptionName)
    false

proc exceptionMessage(self: Interpreter, value: Value): string =
    case value.kind
    of vkInstance:
        if "message" in value.instanceValue.fields:
            return valueToString(value.instanceValue.fields["message"])
        return ""
    of vkString:
        let text = value.stringValue
        let open = text.find('(')
        if open >= 0 and text.endsWith(")"):
            return text[open + 1 .. ^2]
        ""
    of vkNone:
        ""
    else:
        valueToString(value)

# ---- iteration --------------------------------------------------------------

proc iterableItems*(self: Interpreter, value: Value,
                    location: SourceLocation): seq[Value] =
    case value.kind
    of vkList: result = value.listValue
    of vkTuple: result = value.tupleValue
    of vkSet: result = value.setValue
    of vkString:
        for c in value.stringValue:
            result.add(stringValue($c))
    of vkDict:
        for key in value.dictValue.keys:
            result.add(stringValue(originalKey(key)))
    else:
        self.normalizeError("TypeError", "'" & typeName(value) & "' object is not iterable",
                            location)

# ---- numeric helpers --------------------------------------------------------

proc isNumber(value: Value): bool = value.kind in {vkInt, vkFloat}

proc asFloat(value: Value): float =
    if value.kind == vkInt: float(value.intValue) else: value.floatValue

proc floorDivInt(a, b: int): int =
    ## Python semantics: floor towards negative infinity.
    var q = a div b
    if (a mod b != 0) and ((a < 0) != (b < 0)):
        dec q
    q

proc modInt(a, b: int): int =
    result = a - floorDivInt(a, b) * b

# ---- equality / comparison --------------------------------------------------

proc evaluateComparison(self: Interpreter, operatorKind: TokenKind,
                        leftValue, rightValue: Value,
                        location: SourceLocation): bool =
    case operatorKind
    of EqEq:
        if leftValue.kind == vkInstance or rightValue.kind == vkInstance:
            if leftValue.kind == vkInstance:
                let eq = self.lookupClassValue(leftValue.instanceValue.klass, "__eq__")
                if eq.kind != vkNone:
                    let result = self.callValue(eq, @[leftValue, rightValue], location)
                    return truthy(result)
            return sameIdentity(leftValue, rightValue)
        return valuesEqual(leftValue, rightValue)
    of Neq:
        return not self.evaluateComparison(EqEq, leftValue, rightValue, location)
    of Is:
        return sameIdentity(leftValue, rightValue)
    of IsNot:
        return not sameIdentity(leftValue, rightValue)
    of Lt, LtEq, Gt, GtEq:
        if isNumber(leftValue) and isNumber(rightValue):
            let left = asFloat(leftValue)
            let right = asFloat(rightValue)
            case operatorKind
            of Lt: return left < right
            of LtEq: return left <= right
            of Gt: return left > right
            of GtEq: return left >= right
            else: return false
        if leftValue.kind == vkString and rightValue.kind == vkString:
            let cmp = cmp(leftValue.stringValue, rightValue.stringValue)
            case operatorKind
            of Lt: return cmp < 0
            of LtEq: return cmp <= 0
            of Gt: return cmp > 0
            of GtEq: return cmp >= 0
            else: return false
        let hook =
            if leftValue.kind == vkInstance: self.lookupClassValue(
                    leftValue.instanceValue.klass, "__lt__")
            else: noneValue()
        if hook.kind != vkNone:
            let result = self.callValue(hook, @[leftValue, rightValue], location)
            if operatorKind == Lt: return truthy(result)
            if operatorKind == Gt:
                let reverse = self.callValue(hook, @[rightValue, leftValue], location)
                return truthy(reverse)
        self.normalizeError("TypeError", "'" & operatorSymbol(operatorKind) &
                            "' not supported between instances of '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    of In, NotIn:
        var present = false
        case rightValue.kind
        of vkList:
            for item in rightValue.listValue:
                if valuesEqual(item, leftValue):
                    present = true
                    break
        of vkTuple:
            for item in rightValue.tupleValue:
                if valuesEqual(item, leftValue):
                    present = true
                    break
        of vkSet:
            present = rightValue.setContains(leftValue)
        of vkDict:
            present = rightValue.dictContains(leftValue)
        of vkString:
            if leftValue.kind != vkString:
                self.normalizeError("TypeError", "'in <string>' requires string as left operand, not " &
                                    typeName(leftValue), location)
            present = leftValue.stringValue in rightValue.stringValue
        else:
            self.normalizeError("TypeError", "argument of type '" & typeName(rightValue) &
                                "' is not iterable", location)
        return if operatorKind == In: present else: not present
    else:
        self.normalizeError("RuntimeError", "Unsupported comparison operator", location)

# ---- binary arithmetic ------------------------------------------------------

proc repeatSequence(self: Interpreter, sequence, times: Value,
                    location: SourceLocation): Value =
    var count = times.intValue
    if count < 0: count = 0
    case sequence.kind
    of vkString:
        stringValue(sequence.stringValue.repeat(count))
    of vkList:
        var items: seq[Value] = @[]
        for ignored in 0 ..< count:
            items.add(sequence.listValue)
        listValue(items)
    of vkTuple:
        var items: seq[Value] = @[]
        for ignored in 0 ..< count:
            items.add(sequence.tupleValue)
        tupleValue(items)
    else:
        self.normalizeError("TypeError", "Cannot repeat " & typeName(sequence), location)

proc evalBinary(self: Interpreter, operatorKind: TokenKind, leftValue,
                rightValue: Value, location: SourceLocation): Value =
    if isNumber(leftValue) and isNumber(rightValue):
        let bothInt = leftValue.kind == vkInt and rightValue.kind == vkInt
        case operatorKind
        of Add:
            if bothInt: return intValue(leftValue.intValue +
                    rightValue.intValue)
            return floatValue(asFloat(leftValue) + asFloat(rightValue))
        of Sub:
            if bothInt: return intValue(leftValue.intValue -
                    rightValue.intValue)
            return floatValue(asFloat(leftValue) - asFloat(rightValue))
        of Mul:
            if bothInt: return intValue(leftValue.intValue *
                    rightValue.intValue)
            return floatValue(asFloat(leftValue) * asFloat(rightValue))
        of Div:
            if asFloat(rightValue) == 0.0:
                self.normalizeError("ZeroDivisionError", "division by zero", location)
            return floatValue(asFloat(leftValue) / asFloat(rightValue))
        of FloorDiv:
            if asFloat(rightValue) == 0.0:
                self.normalizeError("ZeroDivisionError", "integer division or modulo by zero",
                                    location)
            if bothInt:
                return intValue(floorDivInt(leftValue.intValue,
                        rightValue.intValue))
            return floatValue(floor(asFloat(leftValue) / asFloat(rightValue)))
        of Mod:
            if asFloat(rightValue) == 0.0:
                self.normalizeError("ZeroDivisionError", "integer division or modulo by zero",
                                    location)
            if bothInt:
                return intValue(modInt(leftValue.intValue, rightValue.intValue))
            let a = asFloat(leftValue)
            let b = asFloat(rightValue)
            return floatValue(a - floor(a / b) * b)
        of Power:
            if bothInt and rightValue.intValue >= 0:
                var powerResult = 1
                var base = leftValue.intValue
                var exponent = rightValue.intValue
                while exponent > 0:
                    if (exponent and 1) == 1:
                        powerResult *= base
                    base *= base
                    exponent = exponent shr 1
                return intValue(powerResult)
            return floatValue(pow(asFloat(leftValue), asFloat(rightValue)))
        of BitwiseAnd, BitwiseOr, BitwiseXor, ShiftLeft, ShiftRight:
            if not bothInt:
                self.normalizeError("TypeError", "'" & operatorSymbol(operatorKind) &
                                    "' not supported between instances of '" &
                                    typeName(leftValue) & "' and '" & typeName(
                                            rightValue) &
                                    "'", location)
            case operatorKind
            of BitwiseAnd: return intValue(leftValue.intValue and
                    rightValue.intValue)
            of BitwiseOr: return intValue(leftValue.intValue or
                    rightValue.intValue)
            of BitwiseXor: return intValue(
                    leftValue.intValue xor rightValue.intValue)
            of ShiftLeft:
                if rightValue.intValue < 0:
                    self.normalizeError("ValueError", "negative shift count", location)
                return intValue(leftValue.intValue shl rightValue.intValue)
            else:
                if rightValue.intValue < 0:
                    self.normalizeError("ValueError", "negative shift count", location)
                return intValue(leftValue.intValue shr rightValue.intValue)
        else:
            discard

    case operatorKind
    of Add:
        if leftValue.kind == vkString and rightValue.kind == vkString:
            return stringValue(leftValue.stringValue & rightValue.stringValue)
        if leftValue.kind == vkList and rightValue.kind == vkList:
            var items = leftValue.listValue
            items.add(rightValue.listValue)
            return listValue(items)
        if leftValue.kind == vkTuple and rightValue.kind == vkTuple:
            var items = leftValue.tupleValue
            items.add(rightValue.tupleValue)
            return tupleValue(items)
        if leftValue.kind == vkSet and rightValue.kind == vkSet:
            var items = leftValue.setValue
            let temporary = setValue(items)
            for item in rightValue.setValue:
                if not temporary.setContains(item):
                    items.add(item)
            return setValue(uniqueValues(items))
        if leftValue.kind == vkInstance:
            let add = self.lookupClassValue(leftValue.instanceValue.klass, "__add__")
            if add.kind != vkNone:
                return self.callValue(add, @[leftValue, rightValue], location)
        self.normalizeError("TypeError", "unsupported operand type(s) for +: '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    of Sub:
        if leftValue.kind == vkSet and rightValue.kind == vkSet:
            var items: seq[Value] = @[]
            for item in leftValue.setValue:
                if not rightValue.setContains(item):
                    items.add(item)
            return setValue(items)
        self.normalizeError("TypeError", "unsupported operand type(s) for -: '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    of Mul:
        if leftValue.kind == vkString and rightValue.kind == vkInt:
            return self.repeatSequence(leftValue, rightValue, location)
        if leftValue.kind == vkInt and rightValue.kind == vkString:
            return self.repeatSequence(rightValue, leftValue, location)
        if leftValue.kind == vkList and rightValue.kind == vkInt:
            return self.repeatSequence(leftValue, rightValue, location)
        if leftValue.kind == vkInt and rightValue.kind == vkList:
            return self.repeatSequence(rightValue, leftValue, location)
        if leftValue.kind == vkTuple and rightValue.kind == vkInt:
            return self.repeatSequence(leftValue, rightValue, location)
        if leftValue.kind == vkInt and rightValue.kind == vkTuple:
            return self.repeatSequence(rightValue, leftValue, location)
        self.normalizeError("TypeError", "unsupported operand type(s) for *: '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    of BitwiseAnd:
        if leftValue.kind == vkSet and rightValue.kind == vkSet:
            var items: seq[Value] = @[]
            for item in leftValue.setValue:
                if rightValue.setContains(item):
                    items.add(item)
            return setValue(items)
        self.normalizeError("TypeError", "unsupported operand type(s) for &: '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    of BitwiseOr:
        if leftValue.kind == vkSet and rightValue.kind == vkSet:
            return evalBinary(self, Add, leftValue, rightValue, location)
        self.normalizeError("TypeError", "unsupported operand type(s) for |: '" &
                            typeName(leftValue) & "' and '" & typeName(
                                    rightValue) & "'",
                            location)
    else:
        self.normalizeError("TypeError", "unsupported operand types for " &
                            operatorSymbol(operatorKind) & ": '" & typeName(leftValue) &
                            "' and '" & typeName(rightValue) & "'", location)

# ---- equality and comparisons -----------------------------------------------
proc typeMatches(self: Interpreter, value: Value, expected: string,
                 classValue: Value): bool =
    ## Runtime support for annotations and `isinstance`-like checks.
    discard classValue
    let name = expected.strip()
    case name
    of "", "any", "Any": return true
    of "int": return value.kind in {vkInt, vkBool}
    of "float": return value.kind == vkFloat
    of "number": return value.kind in {vkInt, vkFloat}
    of "str", "string": return value.kind == vkString
    of "bool", "boolean": return value.kind == vkBool
    of "none", "None": return value.kind == vkNone
    of "list": return value.kind == vkList
    of "dict": return value.kind == vkDict
    of "set": return value.kind == vkSet
    of "tuple": return value.kind == vkTuple
    of "function", "callable": return value.kind in {vkFunction, vkNative, vkBoundMethod, vkClass}
    of "object": return true
    else:
        let klass = self.lookup(name)
        if klass.found and klass.value.kind == vkClass:
            return value.kind == vkInstance and
                   self.isSubclass(value.instanceValue.klass, name)
        return typeName(value) == name

proc checkAnnotation(self: Interpreter, parameterName, expected: string,
                     value: Value, location: SourceLocation) =
    if expected.len == 0:
        return
    let alternatives = expected.split("|")
    for alternative in alternatives:
        if self.lookup(alternative.strip()).found:
            let klass = self.lookup(alternative.strip()).value
            if klass.kind == vkClass:
                if value.kind == vkInstance and self.isSubclass(value.instanceValue.klass,
                                                                alternative.strip()):
                    return
                if alternative.strip() == typeName(value):
                    return
                continue
        if self.typeMatches(value, alternative, noneValue()):
            return
    self.normalizeError("TypeError", "argument '" & parameterName & "' expects " &
                        expected & ", got " & typeName(value), location)

# ---- argument binding -------------------------------------------------------

proc bindArguments(self: Interpreter, function: FunctionObj,
                   positional: seq[Value],
                   keywords: seq[tuple[name: string, value: Value]],
                   location: SourceLocation): Environment =
    result = newEnvironment(cast[Environment](function.closureEnvironment))
    let parameters = function.parameters
    var seenKeyword = initTable[string, bool]()
    for keyword in keywords:
        if keyword.name in seenKeyword:
            self.normalizeError("TypeError", function.name &
                                "() got multiple values for argument '" & keyword.name & "'",
                                location)
        seenKeyword[keyword.name] = true

    let hasKwargs = parameters.len > 0 and parameters[^1].isKwargs
    var unexpected: seq[string] = @[]
    for keyword in keywords:
        var matched = false
        for parameter in parameters:
            if parameter.name == keyword.name:
                matched = true
                break
        if not matched:
            unexpected.add(keyword.name)
    if unexpected.len > 0 and not hasKwargs:
        self.normalizeError("TypeError", function.name &
                            "() got an unexpected keyword argument '" & unexpected[0] & "'",
                            location)

    var positionalIndex = 0
    var index = 0
    while index < parameters.len:
        let parameter = parameters[index]
        if parameter.isVarargs:
            var collected: seq[Value] = @[]
            while positionalIndex < positional.len:
                collected.add(positional[positionalIndex])
                inc positionalIndex
            result.define(parameter.name, tupleValue(collected))
        elif parameter.isKwargs:
            break
        elif positionalIndex < positional.len and not seenKeyword.hasKey(parameter.name):
            let value = positional[positionalIndex]
            self.checkAnnotation(parameter.name, parameter.typeName, value, location)
            result.define(parameter.name, value)
            inc positionalIndex
        elif seenKeyword.hasKey(parameter.name):
            if positionalIndex < positional.len and not parameter.keywordOnly:
                self.normalizeError("TypeError", function.name &
                                    "() got multiple values for argument '" &
                                    parameter.name & "'", location)
            var value = noneValue()
            for keyword in keywords:
                if keyword.name == parameter.name:
                    value = keyword.value
                    break
            self.checkAnnotation(parameter.name, parameter.typeName, value, location)
            result.define(parameter.name, value)
        elif parameter.defaultValue != nil:
            result.define(parameter.name, function.defaults[index])
        elif parameter.keywordOnly:
            self.normalizeError("TypeError", function.name &
                                "() missing required keyword-only argument: '" &
                                parameter.name & "'", location)
        else:
            self.normalizeError("TypeError", function.name &
                                "() missing required positional argument: '" &
                                parameter.name & "'", location)
        inc index

    if positionalIndex < positional.len:
        var accepted = 0
        for parameter in parameters:
            if not parameter.isVarargs and not parameter.isKwargs and
               not parameter.keywordOnly:
                inc accepted
        self.normalizeError("TypeError", function.name & "() takes " & $accepted &
                            " positional argument(s) but " & $positional.len &
                            " were given", location)
    if hasKwargs:
        var extra = initOrderedTable[string, Value]()
        for keyword in keywords:
            var matched = false
            for parameter in parameters:
                if parameter.name == keyword.name and not parameter.isKwargs:
                    matched = true
                    break
            if not matched:
                extra[hashKey(stringValue(keyword.name))] = keyword.value
        result.define(parameters[^1].name, dictValue(extra))

proc executeFunction(self: Interpreter, function: FunctionObj, arguments: seq[Value],
                     keywords: seq[tuple[name: string, value: Value]],
                     location: SourceLocation,
                     methodReceiver: Value = noneValue()): Value =
    var positional = arguments
    if function.isMethod and methodReceiver.kind != vkNone:
        var withReceiver = @[methodReceiver]
        withReceiver.add(positional)
        positional = withReceiver
    let callEnvironment = self.bindArguments(function, positional, keywords, location)
    let savedEnvironment = self.environment
    let savedFunction = self.currentFunction
    let savedClass = self.currentClass
    self.environment = callEnvironment
    self.currentFunction = function
    self.currentClass = noneValue()
    if function.isMethod and function.ownerClass.kind == vkClass:
        self.currentClass = function.ownerClass
    self.frames.add(self.frameFor(function.name, location))
    inc self.callDepth
    try:
        var resultValue = noneValue()
        for statement in function.body:
            let node = Expr(statement)
            resultValue = node.accept(self)
            if node of IfExpr or node of WhileExpr or node of ForExpr or
               node of TryExpr:
                # a function without an explicit return yields none
                resultValue = noneValue()
        result = resultValue
    except ReturnSignal as returned:
        result = returned.value
    finally:
        dec self.callDepth
        self.frames.setLen(self.frames.len - 1)
        self.environment = savedEnvironment
        self.currentFunction = savedFunction
        self.currentClass = savedClass

proc makeFunction(self: Interpreter, expr: FunctionExpr): Value =
    var function = FunctionObj(
        name: expr.name,
        isMethod: expr.isMethod,
        parameters: expr.parameters,
        returnType: expr.returnType,
        generics: expr.generics,
        body: @[],
        isAsync: expr.isAsync,
        isGenerator: false,
        source: expr.sourceLoc,
        closureEnvironment: nil,
        decorators: @[]
    )
    var defaults: seq[Value] = @[]
    for parameter in expr.parameters:
        if parameter.defaultValue != nil:
            defaults.add(Expr(parameter.defaultValue).accept(self))
        else:
            defaults.add(noneValue())
    for statement in expr.body:
        function.body.add(statement)
    for decorator in expr.decorators:
        function.decorators.add(decorator)
    function.defaults = defaults
    function.closureEnvironment = RootRef(self.environment)
    functionValue(function)

proc staticMethod(function: Value): Value =
    ## Wraps a function so it is not bound to the receiver when reached as an
    ## attribute of an instance or class.
    boundValue(BoundMethodObj(function: function, receiver: noneValue(), isStatic: true))

# ---- call dispatch ----------------------------------------------------------

proc callValue*(self: Interpreter, callee: Value, arguments: seq[Value],
                location: SourceLocation): Value =
    case callee.kind
    of vkFunction:
        self.executeFunction(callee.functionValue, arguments, @[], location)
    of vkNative:
        let native = callee.nativeValue
        native.fn(RootRef(self), arguments, @[])
    of vkBoundMethod:
        let bound = callee.boundValue
        if bound.function.kind == vkClass:
            self.instantiate(bound.function, arguments, @[], location)
        elif bound.function.kind == vkFunction:
            self.executeFunction(bound.function.functionValue, arguments, @[], location)
        else:
            self.callValue(bound.function, arguments, location)
    of vkClass:
        self.instantiate(callee, arguments, @[], location)
    else:
        self.normalizeError("TypeError", "'" & typeName(callee) & "' object is not callable",
                            location)

proc instantiate(self: Interpreter, klass: Value, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]],
                 location: SourceLocation): Value =
    var fields = initTable[string, Value]()
    if klass.classValue.isException:
        if arguments.len > 0:
            fields["message"] = arguments[0]
            fields["msg"] = arguments[0]
        var instance = instanceValue(InstanceObj(klass: klass, fields: fields,
                                                 superReceiver: noneValue()))
        let constructor = self.lookupClassValue(klass, "__init__")
        if constructor.kind == vkFunction:
            discard self.executeFunction(constructor.functionValue, arguments,
                                         keywords, location, instance)
        return instance
    var instance = instanceValue(InstanceObj(klass: klass, fields: fields,
                                             superReceiver: noneValue()))
    let constructor = self.lookupClassValue(klass, "__init__")
    if constructor.kind == vkFunction:
        discard self.executeFunction(constructor.functionValue, arguments,
                                     keywords, location, instance)
    elif arguments.len > 0 or keywords.len > 0:
        self.normalizeError("TypeError", klass.classValue.name & "() takes no arguments",
                            location)
    return instance

# ---- decorators -------------------------------------------------------------

proc applyDecorator(self: Interpreter, decorator: Expr, target: Value,
                    location: SourceLocation): Value =
    ## `@name` / `@pkg.name` -> name(target); `@name(args)` -> name(args)(target).
    let decoratorNode = decorator
    case nodeKind(decorator)
    of "CallExpr":
        let call = CallExpr(decorator)
        var arguments: seq[Value] = @[]
        var keywords: seq[tuple[name: string, value: Value]] = @[]
        for argument in call.argumentList:
            case argument.kind
            of argPositional: arguments.add(argument.value.accept(self))
            of argKeyword: keywords.add((argument.name, argument.value.accept(self)))
            else:
                self.normalizeError("SyntaxError", "starred decorator arguments are not supported",
                                    location)
        let factory = call.callee.accept(self)
        let partial = self.invoke(factory, arguments, keywords, location)
        if partial.kind notin {vkFunction, vkNative, vkBoundMethod, vkClass}:
            self.normalizeError("TypeError", "decorator factory did not return a callable",
                                location)
        return self.invoke(partial, @[target], @[], location)
    else:
        let decoratorValue = decorator.accept(self)
        return self.invoke(decoratorValue, @[target], @[], location)

proc invoke(self: Interpreter, callee: Value, arguments: seq[Value],
            keywords: seq[tuple[name: string, value: Value]],
            location: SourceLocation): Value =
    ## Shared call entry used by call expressions, decorators and built-ins.
    if callee.kind == vkBoundMethod:
        let bound = callee.boundValue
        if bound.function.kind == vkClass:
            return self.instantiate(bound.function, arguments, keywords, location)
        if bound.function.kind == vkFunction:
            return self.executeFunction(bound.function.functionValue, arguments, keywords,
                                        location)
        return self.callValue(bound.function, arguments, location)
    if callee.kind == vkFunction:
        return self.executeFunction(callee.functionValue, arguments, keywords, location)
    if callee.kind == vkNative:
        return callee.nativeValue.fn(RootRef(self), arguments, keywords)
    if callee.kind == vkClass:
        return self.instantiate(callee, arguments, keywords, location)
    self.normalizeError("TypeError", "'" & typeName(callee) & "' object is not callable",
                        location)

# ---- statements -------------------------------------------------------------

proc executeBlock*(self: Interpreter, statements: seq[Expr]): Value =
    result = noneValue()
    for statement in statements:
        self.checkInterrupt(self.currentLocation(statement))
        result = statement.accept(self)

proc buildClass(self: Interpreter, expr: ClassExpr): Value =
    var bases: seq[Value] = @[]
    var isException = false
    var parentException = ""
    for baseExpr in expr.bases:
        let base = baseExpr.accept(self)
        if base.kind != vkClass:
            self.normalizeError("TypeError", "class base must be a class, not '" &
                                typeName(base) & "'", self.currentLocation(baseExpr))
        bases.add(base)
        if base.classValue.isException:
            isException = true
            parentException = base.classValue.name
            if base.classValue.parentException.len > 0:
                parentException = base.classValue.parentException
    var klass = ClassObj(name: expr.name, bases: bases, source: self.currentLocation(expr),
                         isException: isException, parentException: parentException)
    let classObject = classValue(klass)
    var mro: seq[Value] = @[classObject]
    for base in bases:
        for entry in base.classValue.mro:
            var present = false
            for existing in mro:
                if existing.classValue == entry.classValue:
                    present = true
                    break
            if not present:
                mro.add(entry)
    klass.mro = mro

    let savedEnvironment = self.environment
    let classEnvironment = newEnvironment(savedEnvironment)
    self.environment = classEnvironment
    try:
        for statement in expr.body:
            if statement of FunctionExpr:
                let functionExpr = cast[FunctionExpr](statement)
                functionExpr.isMethod = true
                var methodValue = self.makeFunction(functionExpr)
                methodValue.functionValue.ownerClass = classObject
                var decorators: seq[Expr] = functionExpr.decorators
                algorithm.reverse(decorators)
                for decorator in decorators:
                    methodValue = self.applyMethodDecorator(decorator, methodValue,
                                                            classObject, functionExpr.name,
                                                            self.currentLocation(decorator))
                klass.attrs[functionExpr.name] = methodValue
            elif statement of ClassExpr:
                let nested = self.buildClass(ClassExpr(statement))
                klass.attrs[ClassExpr(statement).name] = nested
            else:
                discard statement.accept(self)
        for name, value in classEnvironment.values:
            klass.attrs[name] = value
    finally:
        self.environment = savedEnvironment

    if expr.decorators.len > 0:
        var decorated = classObject
        var decorators: seq[Expr] = expr.decorators
        algorithm.reverse(decorators)
        for decorator in decorators:
            decorated = self.applyDecorator(decorator, decorated, self.currentLocation(decorator))
        return decorated
    classObject

proc applyMethodDecorator(self: Interpreter, decorator: Expr,
                          methodValue, klass: Value, methodName: string,
                          location: SourceLocation): Value =
    ## Built-in decorators are recognized syntactically so that
    ## `@staticmethod`, `@classmethod`, `@property` and `@property.setter` work
    ## without a standard library.
    var name = ""
    var setter = false
    let decoratorNode = cast[ref RootObj](decorator)
    case nodeKind(decorator)
    of "IdentifierExpr":
        name = IdentifierExpr(decorator).name
    of "AttributeExpr":
        let attribute = AttributeExpr(decorator)
        let objectNode = cast[ref RootObj](attribute.objectExpr)
        if nodeKind(attribute.objectExpr) == "IdentifierExpr":
            name = IdentifierExpr(attribute.objectExpr).name
            if attribute.attribute == "setter" or attribute.attribute == "deleter":
                setter = attribute.attribute == "setter"
    else:
        discard
    case name
    of "staticmethod":
        return staticMethod(methodValue)
    of "classmethod":
        var bound = BoundMethodObj(function: methodValue, receiver: klass)
        bound.isClassMethod = true
        return boundValue(bound)
    of "property":
        var property = PropertyObj(getter: methodValue)
        klass.classValue.properties[methodName] = property
        return propertyValue(property)
    else:
        if setter and klass.classValue.properties.hasKey(name):
            klass.classValue.properties[name].setter = methodValue
            return propertyValue(klass.classValue.properties[name])
        return self.applyDecorator(decorator, methodValue, location)

method visitStringExpr*(self: Interpreter, expr: StringExpr): Value =
    stringValue(expr.value)

method visitFstringExpr*(self: Interpreter, expr: FStringExpr): Value =
    var text = ""
    for part in expr.parts:
        text.add(valueToString(part.accept(self)))
    stringValue(text)

method visitIntegerExpr*(self: Interpreter, expr: IntegerExpr): Value = intValue(expr.value)
method visitFloatExpr*(self: Interpreter, expr: FloatExpr): Value = floatValue(expr.value)
method visitBoolExpr*(self: Interpreter, expr: BoolExpr): Value = boolValue(expr.value)
method visitNoneExpr*(self: Interpreter, expr: NoneExpr): Value = noneValue()

method visitIdentifierExpr*(self: Interpreter, expr: IdentifierExpr): Value =
    if expr.name == "super":
        ## `super` refers to the base class of the class that owns the method
        ## being executed, bound to the current receiver.
        let receiver = self.lookup("self")
        if not receiver.found or receiver.value.kind != vkInstance:
            self.normalizeError("RuntimeError", "'super' outside a method",
                                self.currentLocation(expr))
        var owner = self.currentClass
        if owner.kind != vkClass:
            owner = receiver.value.instanceValue.klass
        var superClass = noneValue()
        for index, entry in owner.classValue.mro:
            if index == 0:
                continue
            superClass = entry
            break
        var superInstance = receiver.value
        if superClass.kind == vkClass:
            var proxy = InstanceObj(klass: superClass, fields: initTable[string, Value]())
            proxy.superReceiver = receiver.value
            superInstance = instanceValue(proxy)
        return superInstance
    let found = self.lookup(expr.name)
    if found.found:
        return share(found.value)
    self.normalizeError("NameError", "name '" & expr.name & "' is not defined",
                        self.currentLocation(expr))

method visitListExpr*(self: Interpreter, expr: ListExpr): Value =
    var items: seq[Value] = @[]
    for element in expr.elements:
        items.add(element.accept(self))
    listValue(items)

method visitTupleExpr*(self: Interpreter, expr: TupleExpr): Value =
    var items: seq[Value] = @[]
    for element in expr.elements:
        items.add(element.accept(self))
    tupleValue(items)

method visitSetExpr*(self: Interpreter, expr: SetExpr): Value =
    var items: seq[Value] = @[]
    for element in expr.elements:
        items.add(element.accept(self))
    setValue(uniqueValues(items))

method visitDictExpr*(self: Interpreter, expr: DictExpr): Value =
    var entries = initOrderedTable[string, Value]()
    var originals = initTable[string, Value]()
    for index, keyExpr in expr.keys:
        let key = keyExpr.accept(self)
        if not isHashable(key):
            self.normalizeError("TypeError", "unhashable type: '" & typeName(key) & "'",
                                self.currentLocation(keyExpr))
        let encoded = hashKey(key)
        entries[encoded] = expr.values[index].accept(self)
        originals[encoded] = key
    var result = dictValue(entries)
    result.dictData.originals = originals
    result

method visitIndexExpr*(self: Interpreter, expr: IndexExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    let location = self.currentLocation(expr)
    let indexValue = expr.index.accept(self)
    if objectValue.kind == vkDict:
        let found = dictLookup(objectValue, indexValue)
        if not found.found:
            self.normalizeError("KeyError", repr(indexValue), location)
        return found.value
    if indexValue.kind != vkInt:
        self.normalizeError("TypeError", "'" & typeName(indexValue) &
                            "' object cannot be interpreted as an index", location)
    case objectValue.kind
    of vkList:
        result = objectValue.listValue[normalizedIndex(indexValue.intValue,
                                                       objectValue.listValue.len, "list")]
    of vkTuple:
        result = objectValue.tupleValue[normalizedIndex(indexValue.intValue,
                                                        objectValue.tupleValue.len, "tuple")]
    of vkString:
        let index = normalizedIndex(indexValue.intValue, objectValue.stringValue.len, "string")
        result = stringValue($objectValue.stringValue[index])
    else:
        self.normalizeError("TypeError", "'" & typeName(objectValue) &
                            "' object is not subscriptable", location)

proc sliceBounds(self: Interpreter, length: int, startExpr, stopExpr, stepExpr: Expr,
                 location: SourceLocation): tuple[start, stop, step: int] =
    var step = 1
    if stepExpr != nil:
        let value = stepExpr.accept(self)
        if value.kind != vkInt:
            self.normalizeError("TypeError", "slice step must be an integer", location)
        step = value.intValue
        if step == 0:
            self.normalizeError("ValueError", "slice step cannot be zero", location)
    var start = if step > 0: 0 else: length - 1
    var stop = if step > 0: length else: -1
    if startExpr != nil:
        let value = startExpr.accept(self)
        if value.kind != vkInt:
            self.normalizeError("TypeError", "slice indices must be integers", location)
        start = value.intValue
        if start < 0: start += length
    if stopExpr != nil:
        let value = stopExpr.accept(self)
        if value.kind != vkInt:
            self.normalizeError("TypeError", "slice indices must be integers", location)
        stop = value.intValue
        if stop < 0: stop += length
    (start, stop, step)

method visitSliceExpr*(self: Interpreter, expr: SliceExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    let location = self.currentLocation(expr)
    case objectValue.kind
    of vkList, vkTuple, vkString:
        let length =
            if objectValue.kind == vkList: objectValue.listValue.len
            elif objectValue.kind == vkTuple: objectValue.tupleValue.len
            else: objectValue.stringValue.len
        let bounds = self.sliceBounds(length, expr.start, expr.stop, expr.step, location)
        if objectValue.kind == vkString:
            var text = ""
            var index = bounds.start
            if bounds.step > 0:
                while index < min(bounds.stop, length):
                    text.add(objectValue.stringValue[index])
                    index += bounds.step
            else:
                while index > bounds.stop and index >= 0 and index < length:
                    text.add(objectValue.stringValue[index])
                    index += bounds.step
            return stringValue(text)
        let source = if objectValue.kind == vkList: objectValue.listValue
                     else: objectValue.tupleValue
        var items: seq[Value] = @[]
        var index = bounds.start
        if bounds.step > 0:
            while index < min(bounds.stop, length):
                items.add(source[index])
                index += bounds.step
        else:
            while index > bounds.stop and index >= 0 and index < length:
                items.add(source[index])
                index += bounds.step
        if objectValue.kind == vkList: listValue(items) else: tupleValue(items)
    else:
        self.normalizeError("TypeError", "'" & typeName(objectValue) &
                            "' object is not subscriptable", location)

method visitAttributeExpr*(self: Interpreter, expr: AttributeExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    self.getAttribute(objectValue, expr.attribute, self.currentLocation(expr))

method visitBlockExpr*(self: Interpreter, expr: BlockExpr): Value =
    self.executeBlock(expr.statements)

method visitFunctionExpr*(self: Interpreter, expr: FunctionExpr): Value =
    var decorated = self.makeFunction(expr)
    var decorators: seq[Expr] = expr.decorators
    decorators.reverse()
    for decorator in decorators:
        decorated = self.applyDecorator(decorator, decorated, self.currentLocation(decorator))
    if expr.name.len > 0:
        self.setVariable(expr.name, decorated)
    decorated

method visitIfExpr*(self: Interpreter, expr: IfExpr): Value =
    if truthy(expr.condition.accept(self)):
        return self.executeBlock(expr.thenBranch)
    for branch in expr.elifBranches:
        if truthy(branch.condition.accept(self)):
            return self.executeBlock(branch.body)
    self.executeBlock(expr.elseBranch)

method visitTernaryExpr*(self: Interpreter, expr: TernaryExpr): Value =
    if truthy(expr.condition.accept(self)):
        return expr.thenExpr.accept(self)
    expr.elseExpr.accept(self)

method visitWhileExpr*(self: Interpreter, expr: WhileExpr): Value =
    var resultValue = noneValue()
    var broke = false
    while true:
        self.checkInterrupt(self.currentLocation(expr))
        if not truthy(expr.condition.accept(self)):
            break
        try:
            resultValue = self.executeBlock(expr.body)
        except BreakSignal:
            broke = true
            break
        except ContinueSignal:
            continue
    if not broke and expr.elseBody.len > 0:
        resultValue = self.executeBlock(expr.elseBody)
    resultValue

method visitForExpr*(self: Interpreter, expr: ForExpr): Value =
    let iterable = expr.iterable.accept(self)
    let items = self.iterableItems(iterable, self.currentLocation(expr))
    var resultValue = noneValue()
    var broke = false
    for item in items:
        if expr.targetExpr != nil:
            self.assignTarget(expr.targetExpr, item, self.currentLocation(expr))
        else:
            self.environment.define(expr.target, item)
        try:
            resultValue = self.executeBlock(expr.body)
        except BreakSignal:
            broke = true
            break
        except ContinueSignal:
            continue
    if not broke and expr.elseBody.len > 0:
        resultValue = self.executeBlock(expr.elseBody)
    resultValue

method visitReturnExpr*(self: Interpreter, expr: ReturnExpr): Value =
    if self.callDepth == 0:
        self.normalizeError("SyntaxError", "'return' outside function",
                            self.currentLocation(expr))
    var value = noneValue()
    if expr.value != nil:
        value = expr.value.accept(self)
    raise ReturnSignal(value: value)

method visitBreakExpr*(self: Interpreter, expr: BreakExpr): Value =
    raise BreakSignal()

method visitContinueExpr*(self: Interpreter, expr: ContinueExpr): Value =
    raise ContinueSignal()

method visitPassExpr*(self: Interpreter, expr: PassExpr): Value = noneValue()

method visitRaiseExpr*(self: Interpreter, expr: RaiseExpr): Value =
    let location = self.currentLocation(expr)
    var value: Value
    if expr.exceptionName.len == 0 and expr.argument == nil:
        if self.currentException.kind == vkNone:
            self.normalizeError("RuntimeError", "No active exception to re-raise", location)
        value = self.currentException
    else:
        let found = self.lookup(expr.exceptionName)
        if found.found and found.value.kind == vkClass:
            var arguments: seq[Value] = @[]
            if expr.argument != nil:
                arguments.add(expr.argument.accept(self))
            value = self.instantiate(found.value, arguments, @[], location)
        else:
            var message = ""
            if expr.argument != nil:
                message = valueToString(expr.argument.accept(self))
            value = self.exceptionValue(expr.exceptionName, message)
    raise ThrowSignal(value: value, location: location,
                      traceback: self.tracebackAt(location))

method visitCompareExpr*(self: Interpreter, expr: CompareExpr): Value =
    var leftValue = expr.operands[0].accept(self)
    for index, operator in expr.operators:
        let rightValue = expr.operands[index + 1].accept(self)
        if not self.evaluateComparison(operator.kind, leftValue, rightValue,
                                       self.currentLocation(expr)):
            return boolValue(false)
        leftValue = rightValue
    boolValue(true)

method visitBinaryExpr*(self: Interpreter, expr: BinaryExpr): Value =
    let operatorKind = expr.opr.kind
    if operatorKind == And:
        let leftValue = expr.left.accept(self)
        if not truthy(leftValue):
            return boolValue(false)
        return boolValue(truthy(expr.right.accept(self)))
    if operatorKind == Or:
        let leftValue = expr.left.accept(self)
        if truthy(leftValue):
            return boolValue(true)
        return boolValue(truthy(expr.right.accept(self)))
    let leftValue = expr.left.accept(self)
    let rightValue = expr.right.accept(self)
    if operatorKind in {In, NotIn, Is, IsNot, EqEq, Neq, Lt, LtEq, Gt, GtEq}:
        return boolValue(self.evaluateComparison(operatorKind, leftValue, rightValue,
                                                 self.currentLocation(expr)))
    self.evalBinary(operatorKind, leftValue, rightValue, self.currentLocation(expr))

method visitUnaryExpr*(self: Interpreter, expr: UnaryExpr): Value =
    let operand = expr.operand.accept(self)
    case expr.opr.kind
    of Add:
        if not isNumber(operand):
            self.normalizeError("TypeError", "bad operand type for unary +: '" &
                                typeName(operand) & "'", self.currentLocation(expr))
        operand
    of Sub:
        case operand.kind
        of vkInt: intValue(-operand.intValue)
        of vkFloat: floatValue(-operand.floatValue)
        else:
            self.normalizeError("TypeError", "bad operand type for unary -: '" &
                                typeName(operand) & "'", self.currentLocation(expr))
    of Not:
        boolValue(not truthy(operand))
    of BitwiseNot:
        if operand.kind != vkInt:
            self.normalizeError("TypeError", "bad operand type for unary ~: '" &
                                typeName(operand) & "'", self.currentLocation(expr))
        intValue(not operand.intValue)
    else:
        self.normalizeError("RuntimeError", "unsupported unary operator",
                            self.currentLocation(expr))

proc assignTarget*(self: Interpreter, target: Expr, value: Value,
                   location: SourceLocation) =
    case nodeKind(target)
    of "IdentifierExpr":
        self.setVariable(IdentifierExpr(target).name, value)
    of "IndexExpr":
        let indexExpr = IndexExpr(target)
        var objectValue = indexExpr.objectExpr.accept(self)
        let indexValue = indexExpr.index.accept(self)
        case objectValue.kind
        of vkList:
            if indexValue.kind != vkInt:
                self.normalizeError("TypeError", "list indices must be integers, not " &
                                    typeName(indexValue), location)
            let position = normalizedIndex(indexValue.intValue,
                                           objectValue.listValue.len, "list")
            objectValue.listValue[position] = value
        of vkDict:
            if not isHashable(indexValue):
                self.normalizeError("TypeError", "unhashable type: '" & typeName(indexValue) & "'",
                                    location)
            let encoded = hashKey(indexValue)
            objectValue.dictValue[encoded] = value
            objectValue.dictData.originals[encoded] = indexValue
        else:
            self.normalizeError("TypeError", "'" & typeName(objectValue) &
                                "' object does not support item assignment", location)
    of "AttributeExpr":
        let attributeExpr = AttributeExpr(target)
        let objectValue = attributeExpr.objectExpr.accept(self)
        if objectValue.kind == vkInstance:
            let klass = objectValue.instanceValue.klass
            if attributeExpr.attribute in klass.classValue.properties:
                let property = klass.classValue.properties[attributeExpr.attribute]
                if property.setter.kind == vkNone:
                    self.normalizeError("AttributeError", "property '" &
                                        attributeExpr.attribute & "' has no setter", location)
                discard self.invoke(property.setter, @[objectValue, value], @[], location)
                return
            objectValue.instanceValue.fields[attributeExpr.attribute] = value
        elif objectValue.kind == vkClass:
            objectValue.classValue.attrs[attributeExpr.attribute] = value
        else:
            self.normalizeError("AttributeError", "'" & typeName(objectValue) &
                                "' object attribute '" & attributeExpr.attribute &
                                "' is not writable", location)
    of "TargetExpr":
        let pattern = TargetExpr(target)
        var items: seq[Value]
        if value.kind in {vkList, vkTuple}:
            items = if value.kind == vkList: value.listValue else: value.tupleValue
        else:
            items = self.iterableItems(value, location)
        if pattern.rest == nil and items.len != pattern.elements.len:
            self.normalizeError("ValueError", "cannot unpack " & $items.len &
                                " values into " & $pattern.elements.len & " targets", location)
        if pattern.rest != nil and items.len < pattern.elements.len:
            self.normalizeError("ValueError", "not enough values to unpack (expected at least " &
                                $pattern.elements.len & ", got " & $items.len & ")", location)
        var middle: seq[Value] = @[]
        if pattern.rest != nil:
            let restStart = pattern.elements.len
            let restEnd = items.len
            for index in restStart ..< restEnd:
                middle.add(items[index])
        for index, element in pattern.elements:
            if index >= items.len:
                self.normalizeError("ValueError", "not enough values to unpack", location)
            self.assignTarget(element, items[index], location)
        if pattern.rest != nil:
            let restValue = listValue(middle)
            if pattern.rest of TargetExpr:
                self.assignTarget(pattern.rest, restValue, location)
            else:
                self.setVariable(IdentifierExpr(pattern.rest).name, restValue)
    else:
        self.normalizeError("SyntaxError", "invalid assignment target", location)

method visitTargetExpr*(self: Interpreter, expr: TargetExpr): Value =
    self.normalizeError("SyntaxError", "assignment target is not an expression",
                        self.currentLocation(expr))

proc annotationMatches(self: Interpreter, value: Value, annotation: string): bool =
    for alternative in annotation.split("|"):
        let name = alternative.strip()
        let found = self.lookup(name)
        if found.found and found.value.kind == vkClass:
            if value.kind == vkInstance and self.isSubclass(value.instanceValue.klass, name):
                return true
            if name == typeName(value):
                return true
            continue
        if self.typeMatches(value, name, noneValue()):
            return true
    false

method visitAssignmentExpr*(self: Interpreter, expr: AssignmentExpr): Value =
    let location = self.currentLocation(expr)
    if expr.operatorKind.kind != Assign and expr.operatorKind.kind != Eof:
        let operatorKind = binaryOperatorFor(expr.operatorKind.kind)
        let targetExpr = if expr.target != nil: expr.target
                         else: ExprDef(IdentifierExpr(name: expr.name))
        let current = Expr(targetExpr).accept(self)
        let right = expr.value.accept(self)
        result = self.evalBinary(operatorKind, current, right, location)
    else:
        result = expr.value.accept(self)
    if expr.typeName.len > 0 and not self.annotationMatches(result, expr.typeName):
        self.normalizeError("TypeError", "variable '" & expr.name & "' expects " &
                            expr.typeName & ", got " & typeName(result), location)
    if expr.target != nil and not (expr.target of IdentifierExpr):
        self.assignTarget(expr.target, result, location)
    else:
        let name = if expr.target != nil: IdentifierExpr(expr.target).name else: expr.name
        self.setVariable(name, result, expr.globalNames)
    return result

method visitCallExpr*(self: Interpreter, expr: CallExpr): Value =
    let location = self.currentLocation(expr)
    var arguments: seq[Value] = @[]
    var keywords: seq[tuple[name: string, value: Value]] = @[]
    let isMethodCall = expr.callee of AttributeExpr
    if isMethodCall:
        let attribute = AttributeExpr(expr.callee)
        var receiver = attribute.objectExpr.accept(self)
        var callArguments = expr.argumentList
        if callArguments.len == 0:
            for argument in expr.arguments:
                callArguments.add(CallArgument(kind: argPositional, value: argument))
            for keyword in expr.keywordArguments:
                callArguments.add(CallArgument(kind: argKeyword, name: keyword.name,
                                               value: keyword.value))
        for argument in callArguments:
            case argument.kind
            of argPositional: arguments.add(argument.value.accept(self))
            of argKeyword: keywords.add((argument.name, argument.value.accept(self)))
            of argStar:
                arguments.add(self.iterableItems(argument.value.accept(self), location))
            of argStarStar:
                let mapping = argument.value.accept(self)
                if mapping.kind != vkDict:
                    self.normalizeError("TypeError", "argument after ** must be a dict", location)
                for key, item in mapping.dictValue:
                    keywords.add((originalKey(key), item))
        if receiver.kind in {vkList, vkDict, vkString, vkTuple, vkSet}:
            if keywords.len > 0:
                self.normalizeError("TypeError", attribute.attribute &
                                    "() does not accept keyword arguments", location)
            try:
                return callMethod(receiver, attribute.attribute, arguments)
            except ValueError as error:
                self.rethrow(error, self.currentLocation(attribute))
        let callable = self.getAttribute(receiver, attribute.attribute,
                                         self.currentLocation(attribute))
        if callable.kind == vkBoundMethod:
            let bound = callable.boundValue
            if bound.function.kind == vkFunction and not bound.isStatic:
                return self.executeFunction(bound.function.functionValue, arguments,
                                            keywords, location, bound.receiver)
        return self.invoke(callable, arguments, keywords, location)
    var directArguments = expr.argumentList
    if directArguments.len == 0:
        for argument in expr.arguments:
            directArguments.add(CallArgument(kind: argPositional, value: argument))
        for keyword in expr.keywordArguments:
            directArguments.add(CallArgument(kind: argKeyword, name: keyword.name,
                                             value: keyword.value))
    for argument in directArguments:
        case argument.kind
        of argPositional: arguments.add(argument.value.accept(self))
        of argKeyword: keywords.add((argument.name, argument.value.accept(self)))
        of argStar: arguments.add(self.iterableItems(argument.value.accept(self), location))
        of argStarStar:
            let mapping = argument.value.accept(self)
            if mapping.kind != vkDict:
                self.normalizeError("TypeError", "argument after ** must be a dict", location)
            for key, item in mapping.dictValue:
                keywords.add((originalKey(key), item))
    let callee = expr.callee.accept(self)
    var resultValue: Value
    try:
        resultValue = self.invoke(callee, arguments, keywords, location)
    except ValueError as error:
        self.rethrow(error, location)
    except Defect as defect:
        self.normalizeError("RuntimeError", defect.msg, location)
    resultValue

method visitLambdaExpr*(self: Interpreter, expr: LambdaExpr): Value =
    let functionExpr = FunctionExpr(name: "<lambda>", parameters: expr.parameters,
                                    body: @[Expr(ReturnExpr(value: expr.body))])
    functionExpr.sourceLoc = expr.sourceLoc
    self.makeFunction(functionExpr)

method visitAwaitExpr*(self: Interpreter, expr: AwaitExpr): Value =
    ## Async/await is parsed and rejected by the semantic pass before
    ## execution; if a value nevertheless reaches an await it passes through.
    expr.value.accept(self)

method visitTryExpr*(self: Interpreter, expr: TryExpr): Value =
    ## Semantics:
    ##   * the except clauses are tried in order against the raised value;
    ##   * `else` runs only when the try block completed without exceptions;
    ##   * `finally` runs exactly once, whatever happened: normal completion,
    ##     return/break/continue, a re-raised or new exception, or a Nim
    ##     defect (which is normalized into a Thm exception first).
    var resultValue = noneValue()
    var pending: ref CatchableError = nil
    var completed = false
    try:
        try:
            resultValue = self.executeBlock(expr.tryBody)
            completed = true
        except ReturnSignal as returned:
            pending = returned
        except BreakSignal as stopped:
            pending = stopped
        except ContinueSignal as continued:
            pending = continued
        except ThrowSignal as thrown:
            # run the matching except clause; anything it raises/returns is
            # captured into `pending` so `finally` still runs exactly once
            try:
                var matched = false
                for clause in expr.exceptClauses:
                    if self.valueMatchesException(thrown.value, clause.exceptionName):
                        matched = true
                        let savedException = self.currentException
                        self.currentException = thrown.value
                        if clause.alias.len > 0:
                            self.environment.define(clause.alias, thrown.value)
                        try:
                            resultValue = self.executeBlock(clause.body)
                        finally:
                            self.currentException = savedException
                            if clause.alias.len > 0:
                                self.environment.values.del(clause.alias)
                        break
                if not matched:
                    pending = self.errorFromThrow(thrown)
            except ThrowSignal as forwarded:
                pending = self.errorFromThrow(forwarded)
            except ReturnSignal as returned:
                pending = returned
            except BreakSignal as stopped:
                pending = stopped
            except ContinueSignal as continued:
                pending = continued
        except Defect as defect:
            let error = newThmError("RuntimeError", defect.msg, self.currentLocation(expr))
            self.attachTrace(error)
            pending = error
        if completed and expr.elseBody.len > 0:
            resultValue = self.executeBlock(expr.elseBody)
    finally:
        ## A pending return/break/continue/exception is kept, but an error in
        ## the finally block itself replaces it, as usual.
        if expr.finallyBody.len > 0:
            try:
                discard self.executeBlock(expr.finallyBody)
            except Defect as defect:
                let error = newThmError("RuntimeError", defect.msg,
                                        self.currentLocation(expr))
                self.attachTrace(error)
                pending = error
    if pending != nil:
        if pending of ReturnSignal:
            raise ReturnSignal(value: ReturnSignal(pending).value)
        raise pending
    resultValue

method visitClassExpr*(self: Interpreter, expr: ClassExpr): Value =
    let value = self.buildClass(expr)
    self.setVariable(expr.name, value)
    value

method visitTypeDefExpr*(self: Interpreter, expr: TypeDefExpr): Value =
    ## `typedef Name = int | str` records a name usable in annotations; it has
    ## no runtime value of its own.
    self.globals.define("__type__" & expr.name,
                        stringValue(expr.unionTypes.join(" | ")))
    noneValue()

method visitImportExpr*(self: Interpreter, expr: ImportExpr): Value =
    self.executeImport(expr, self.currentLocation(expr))

# ---- entry points -----------------------------------------------------------

proc evaluate*(self: Interpreter, expr: Expr): Value =
    if expr.isNil:
        raise newException(ValueError, "Cannot evaluate nil expression")
    expr.accept(self)

proc executeSource*(self: Interpreter, statements: seq[Expr], source: string): seq[Value] =
    self.sourceStack.add(source)
    try:
        try:
            for statement in statements:
                result.add(statement.accept(self))
        except ThrowSignal as thrown:
            raise self.errorFromThrow(thrown)
    finally:
        self.sourceStack.setLen(self.sourceStack.len - 1)

proc interpret*(self: Interpreter, programs: Programs): seq[Value] =
    self.executeSource(programs.statements, self.sourceStack[self.sourceStack.len - 1])

proc interpretSource*(self: Interpreter, source, filePath: string): seq[Value] =
    ## Parses and runs `source` in this interpreter's global scope.
    var lexer = newLexer(source, filePath)
    var parser = newParser(lexer.tokenize(), filePath)
    let programs = parser.parse()
    semantic.validate(programs, filePath)
    self.executeSource(programs.statements, source)
# ---- attribute access -------------------------------------------------------

proc findMethod(self: Interpreter, klass: Value, name: string): Value =
    ## MRO lookup returning `none` when absent.
    for entry in klass.classValue.mro:
        if name in entry.classValue.attrs:
            return entry.classValue.attrs[name]
    noneValue()

proc lookupClassValue(self: Interpreter, klass: Value, name: string): Value =
    self.findMethod(klass, name)

proc findProperty(klass: Value, name: string): PropertyObj =
    for entry in klass.classValue.mro:
        if name in entry.classValue.properties:
            return entry.classValue.properties[name]
    nil

proc getAttribute(self: Interpreter, objectValue: Value, attribute: string,
                  location: SourceLocation): Value =
    case objectValue.kind
    of vkModule:
        if attribute in objectValue.moduleValue.namespace:
            return objectValue.moduleValue.namespace[attribute]
        if attribute == "__name__":
            return stringValue(objectValue.moduleValue.name)
        if attribute == "__file__":
            return stringValue(objectValue.moduleValue.path)
        self.normalizeError("AttributeError", "module '" & objectValue.moduleValue.name &
                            "' has no attribute '" & attribute & "'", location)
    of vkInstance:
        let instance = objectValue.instanceValue
        if instance.superReceiver.kind != vkNone:
            ## super proxy: search the base MRO, bind to the real receiver
            let found = self.findMethod(instance.klass, attribute)
            if found.kind == vkNone:
                self.normalizeError("AttributeError", "'" & typeName(instance.superReceiver) &
                                    "' object has no attribute '" & attribute & "'", location)
            if found.kind == vkFunction and found.functionValue.isMethod:
                return boundValue(BoundMethodObj(function: found,
                                                 receiver: instance.superReceiver))
            return found
        let property = findProperty(instance.klass, attribute)
        if property != nil:
            if property.getter.kind == vkNone:
                self.normalizeError("AttributeError", "property '" & attribute &
                                    "' has no getter", location)
            return self.invoke(property.getter, @[objectValue], @[], location)
        if attribute in instance.fields:
            return instance.fields[attribute]
        let found = self.findMethod(instance.klass, attribute)
        if found.kind == vkNone:
            self.normalizeError("AttributeError", "'" & typeName(objectValue) &
                                "' object has no attribute '" & attribute & "'", location)
        # a method is a descriptor: bind the receiver unless static
        if found.kind == vkBoundMethod and found.boundValue.isStatic:
            return found
        if found.kind == vkFunction and found.functionValue.isMethod:
            return boundValue(BoundMethodObj(function: found,
                    receiver: objectValue))
        return found
    of vkClass:
        let property = findProperty(objectValue, attribute)
        if property != nil and property.getter.kind != vkNone:
            return boundValue(BoundMethodObj(function: property.getter,
                    receiver: objectValue))
        let found = self.findMethod(objectValue, attribute)
        if found.kind == vkNone:
            self.normalizeError("AttributeError", "type object '" & objectValue.classValue.name &
                                "' has no attribute '" & attribute & "'", location)
        if found.kind == vkBoundMethod and found.boundValue.isClassMethod:
            return found
        if found.kind == vkFunction:
            return staticMethod(found)
        return found
    else:
        self.normalizeError("AttributeError", "'" & typeName(objectValue) &
                            "' object has no attribute '" & attribute & "'", location)

# ---- modules ----------------------------------------------------------------

proc resolveModulePath(self: Interpreter, moduleName: string, level: int,
                       location: SourceLocation): string =
    var currentDirectory = self.loader.baseDirectory
    if self.filePath.len > 0:
        currentDirectory = parentDir(absolutePath(self.filePath))
    var name = moduleName
    var relativeLevel = level
    if relativeLevel > 0:
        var directory = currentDirectory
        for ignored in 1 ..< relativeLevel:
            directory = parentDir(directory)
        return self.loader.resolveRelative(name, directory)
    self.loader.resolve(name, currentDirectory)

proc loadModule(self: Interpreter, path: string, moduleName: string,
                location: SourceLocation): Value =
    if path in self.modules:
        return self.modules[path]
    if path in self.loading:
        self.normalizeError("ImportError", "circular import of module '" & moduleName & "'",
                            location)
    var source: string
    try:
        source = readFile(path)
    except IOError as error:
        self.normalizeError("ImportError", "cannot read module '" & moduleName & "': " &
                            error.msg, location)
    var lexer = newLexer(source, path)
    var parser = newParser(lexer.tokenize(), path)
    let programs = parser.parse()
    let savedEnvironment = self.environment
    let savedFile = self.filePath
    let moduleEnvironment = newEnvironment(self.globals)
    var module = ModuleObj(name: moduleName, path: path,
                           namespace: initTable[string, Value]())
    let moduleValue = moduleValue(module)
    self.modules[path] = moduleValue
    self.loading.add(path)
    self.environment = moduleEnvironment
    self.filePath = path
    try:
        discard self.executeSource(programs.statements, source)
    except CatchableError:
        self.modules.del(path)
        raise
    finally:
        self.loading.setLen(self.loading.len - 1)
        self.environment = savedEnvironment
        self.filePath = savedFile
    for name, value in moduleEnvironment.values:
        if not name.startsWith("_"):
            module.namespace[name] = value
    moduleValue

proc executeImport(self: Interpreter, expr: ImportExpr,
                   location: SourceLocation): Value =
    if expr.isFrom:
        let path = self.resolveModulePath(expr.moduleName, expr.level, location)
        let module = self.loadModule(path, expr.moduleName, location)
        for index, name in expr.names:
            if name == "*":
                for key, value in module.moduleValue.namespace:
                    self.environment.define(key, value)
                continue
            if name notin module.moduleValue.namespace:
                self.normalizeError("ImportError", "cannot import name '" & name &
                                    "' from '" & expr.moduleName & "'", location)
            let alias =
                if index < expr.aliases.len and expr.aliases[index].len >
                        0: expr.aliases[index]
                else: name
            self.environment.define(alias, module.moduleValue.namespace[name])
        return noneValue()
    var targets: seq[tuple[moduleName: string, alias: string]] = @[]
    targets.add((expr.moduleName, if expr.aliases.len > 0: expr.aliases[0] else: ""))
    for extra in expr.extraModules:
        targets.add(extra)
    for target in targets:
        let path = self.resolveModulePath(target.moduleName, expr.level, location)
        let module = self.loadModule(path, target.moduleName, location)
        var alias = target.alias
        if alias.len == 0:
            alias = splitFile(target.moduleName).name
        self.environment.define(alias, module)
    noneValue()

# ---- instance checks and dynamic attributes --------------------------------

proc valueIsInstance*(self: Interpreter, value: Value, candidate: Value): bool =
    ## `isinstance` support: built-in type classes by name, user classes by
    ## their MRO, a tuple of classes already flattened by the caller.
    if candidate.kind == vkClass:
        let name = candidate.classValue.name
        if candidate.classValue.isException:
            return value.kind == vkInstance and
                   self.isSubclass(value.instanceValue.klass, name)
        if name in ["int", "float", "str", "bool", "none", "list", "dict", "set",
                    "tuple", "function", "type", "object"]:
            if name == "object":
                return true
            if name == "type":
                return value.kind == vkClass
            return typeName(value) == name or (name == "int" and value.kind == vkBool)
        return value.kind == vkInstance and self.isSubclass(value.instanceValue.klass, name)
    if candidate.kind == vkString:
        return self.typeMatches(value, candidate.stringValue, noneValue())
    false

proc assignAttribute*(self: Interpreter, objectValue: Value, name: string,
                      newValue: Value, location: SourceLocation) =
    case objectValue.kind
    of vkInstance:
        let property = findProperty(objectValue.instanceValue.klass, name)
        if property != nil:
            if property.setter.kind == vkNone:
                self.normalizeError("AttributeError", "property '" & name &
                                    "' has no setter", location)
            discard self.invoke(property.setter, @[objectValue, newValue], @[], location)
            return
        objectValue.instanceValue.fields[name] = newValue
    of vkClass:
        objectValue.classValue.attrs[name] = newValue
    of vkModule:
        objectValue.moduleValue.namespace[name] = newValue
    else:
        self.normalizeError("AttributeError", "'" & typeName(objectValue) &
                            "' object attribute '" & name & "' is not writable", location)
