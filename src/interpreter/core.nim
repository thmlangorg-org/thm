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
import ../modules/sys as builtinSysModule
import ../modules/native_abi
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
        ## native (.so/.dll/.dylib) modules are only loaded with --allow-native
        allowNative*: bool
        isShutdown*: bool
        ## cache: absolute module path -> module value
        modules*: Table[string, Value]
        scriptArgs*: seq[string]
        ## Modules implemented directly by the Nim backend.
        builtinModules*: Table[string, Value]
        ## modules currently being executed (circular import detection)
        loading*: seq[string]
        frames: seq[StackFrame]
        currentFunction: FunctionObj
        sourceStack: seq[string]
        ## depth of the current function call (return outside a function)
        callDepth: int
        ## recursive evaluation depth inside the AST walker (expressions,
        ## operators, comparison hooks); guards against stack overflow
        evalDepth: int
        currentException: Value
        installedBuiltins: seq[string]
        ## class whose body defines the method currently executing (for super)
        currentClass: Value

type
    GeneratorCont = proc(sent: Value): Value {.closure.}
    YieldSignal = ref object of CatchableError
        yielded: Value
        cont: GeneratorCont
    TryHandler = ref object
        clauses: seq[ExceptClause]
        finallyBody: seq[Expr]
        continuation: GeneratorCont
    GenState = ref object of RootObj
        function: FunctionObj
        body: seq[Expr]
        environment: Environment
        cont: GeneratorCont
        started: bool
        finished: bool
        running: bool
        returnValue: Value
        handlers: seq[TryHandler]

const MaxSequenceLength* = 100_000_000
## Maximum Thm call depth; layered on top of the Nim stack so that runaway
## recursion raises a catchable RecursionError instead of overflowing the stack.
const MaxCallDepth* = 250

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
        classValue: Value, typeVariables: seq[string] = @[],
        aliasesSeen: seq[string] = @[]): bool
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
proc newGenerator*(self: Interpreter, function: FunctionObj,
                   environment: Environment): Value
proc nextGenerator*(self: Interpreter, generator: Value,
                    sent: Value): tuple[hasValue: bool, value: Value]
proc bodyContainsYield(body: seq[Expr]): bool
proc callGeneratorMethod(self: Interpreter, receiver: Value, name: string,
                         arguments: seq[Value], location: SourceLocation): Value
proc evalUnary(self: Interpreter, operatorKind: TokenKind, operand: Value,
               location: SourceLocation): Value
proc finishAssignment(self: Interpreter, expr: AssignmentExpr, value: Value,
                      location: SourceLocation): Value
proc evalExprList(self: Interpreter, expressions: seq[Expr], index: int,
                  collected: seq[Value],
                  k: proc(items: seq[Value]): Value): Value
proc evalCallArguments(self: Interpreter, callExpr: CallExpr, index: int,
                       arguments: seq[Value],
                       keywords: seq[tuple[name: string, value: Value]],
                       k: proc(arguments: seq[Value],
                               keywords: seq[tuple[name: string, value: Value]]): Value): Value
proc performCall(self: Interpreter, expr: CallExpr, receiver: Value,
                 hasReceiver: bool, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]],
                 location: SourceLocation): Value
proc evaluateIndex(self: Interpreter, expr: IndexExpr, objectValue: Value,
                   indexValue: Value, location: SourceLocation): Value
proc evaluateSlice(self: Interpreter, expr: SliceExpr, objectValue: Value,
                   location: SourceLocation): Value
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
    ## `expr` may be nil (for example when an error is raised from generator or
    ## builtin machinery that has no AST node); fall back to the current file
    ## and the innermost recorded frame instead of dereferencing nil.
    if expr != nil:
        result = expr.sourceLoc
    elif self.frames.len > 0:
        let frame = self.frames[^1]
        result = SourceLocation(file: frame.file, line: frame.line,
                                column: frame.column)
    if result.file.len == 0:
        result.file = self.filePath

proc frameFor(self: Interpreter, name: string,
        location: SourceLocation): StackFrame =
    StackFrame(file: location.file, line: location.line, column: location.column,
               inBlock: name, source: self.lineAt(location))

proc tracebackAt(self: Interpreter, location: SourceLocation): seq[StackFrame] =
    var traceback: seq[StackFrame] = @[]
    traceback.add(self.frameFor(if self.currentFunction !=
            nil: self.currentFunction.name
                                else: "module", location))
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

proc newInterpreter*(filePath = "", moduleSearchPaths: openArray[string] = [],
                     scriptArgs: openArray[string] = [],
                     allowNative = false): Interpreter =
    var loader = newModuleLoader(@["."])
    var scriptLibPath = ""
    if filePath.len > 0:
        let scriptDirectory = parentDir(absolutePath(filePath))
        loader.addSearchPath(scriptDirectory)
        scriptLibPath = scriptDirectory / "lib"
        loader.baseDirectory = scriptDirectory
    for searchPath in moduleSearchPaths:
        loader.addSearchPath(searchPath)
    if scriptLibPath.len > 0:
        loader.addSearchPath(scriptLibPath)
    result = Interpreter(
        filePath: filePath,
        globals: newEnvironment(),
        environment: nil,
        loader: loader,
        allowNative: allowNative,
        isShutdown: false,
        modules: initTable[string, Value](),
        scriptArgs: @[],
        builtinModules: initTable[string, Value](),
        loading: @[],
        frames: @[],
        callDepth: 0,
        evalDepth: 0,
        installedBuiltins: @[],
        currentClass: noneValue()
    )
    if filePath.len > 0:
        result.scriptArgs.add(filePath)
    for argument in scriptArgs:
        result.scriptArgs.add(argument)
    result.environment = result.globals
    result.sourceStack.add(sourceOf(filePath))
    result.installBuiltins()

proc withExceptionLookup[T](self: Interpreter,
                            action: proc(): T {.closure.}): T =
    let previous = native_abi.exceptionLookup
    let globals = self.globals
    native_abi.exceptionLookup = proc(name: string): Value =
        let found = globals.lookup(name)
        if found.found: found.value else: noneValue()
    try:
        result = action()
    finally:
        native_abi.exceptionLookup = previous

proc shutdown*(self: Interpreter) =
    ## Prevents further execution and generator callbacks on this interpreter.
    if self != nil:
        self.isShutdown = true

proc installRuntimeHooks() =
    ## One-time wiring of the hooks built-in functions use to reach the
    ## runtime (implemented without capturing a specific interpreter).
    builtinModule.installHooks(builtinModule.BuiltinHooks(
        typeNameOf: proc(_: RootRef, value: Value): string = typeName(value),
        makeIterator: proc(owner: RootRef, value: Value): seq[Value] =
            let self = cast[Interpreter](owner)
            case value.kind
            of vkList: result = value.listValue
            of vkTuple: result = value.tupleValue
            of vkSet: result = value.setValue
            of vkString:
                for character in runeStrings(value.stringValue):
                    result.add(stringValue(character))
            of vkBytes:
                for character in value.bytesValue:
                    result.add(intValue(ord(character)))
            of vkDict:
                for key in value.dictValue.keys:
                    if key in value.dictData.originals:
                        result.add(value.dictData.originals[key])
                    else:
                        result.add(originalKeyValue(key))
            of vkGenerator:
                while true:
                    let generatorOwner = value.generatorValue.owner
                    let interpreter =
                        if generatorOwner == nil: self
                        else: cast[Interpreter](generatorOwner)
                    let produced = interpreter.nextGenerator(value, noneValue())
                    if not produced.hasValue:
                        break
                    result.add(produced.value)
            else:
                fail("TypeError", "'" & typeName(value) & "' object is not iterable"),
        caseOf: proc(_: RootRef, value: Value, candidate: Value): bool =
            if candidate.kind == vkNative:
                let name = candidate.nativeValue.name
                case name
                of "int": return value.kind in {vkInt, vkBool}
                of "float": return value.kind == vkFloat
                of "str": return value.kind == vkString
                of "bytes": return value.kind == vkBytes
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
                if name in ["int", "float", "str", "bytes", "bool", "none", "list", "dict", "set",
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
        attributeOf: proc(_: RootRef, value: Value, name: string): Value =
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
        nextValue: proc(owner: RootRef, value: Value): Value =
            ## used by the `next()` built-in
            if value.kind == vkGenerator:
                let caller = cast[Interpreter](owner)
                let generatorOwner = value.generatorValue.owner
                let interpreter =
                    if generatorOwner == nil: caller
                    else: cast[Interpreter](generatorOwner)
                let produced = interpreter.nextGenerator(value, noneValue())
                if not produced.hasValue:
                    fail("StopIteration", "")
                return produced.value
            fail("TypeError", "'" & typeName(value) & "' object is not an iterator"),
        iterValue: proc(_: RootRef, value: Value): Value =
            ## used by the `iter()` built-in
            if value.kind == vkGenerator:
                return value
            fail("TypeError", "'" & typeName(value) & "' object is not iterable"),
        raiseOf: proc(_: RootRef, exceptionName, message: string) =
            fail(exceptionName, message),
        setAttributeOf: proc(_: RootRef, value: Value, name: string,
                             newValue: Value) =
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
    builtinSysModule.registerSysModule()
    installRuntimeHooks()
    let registry = newBuiltinRegistry()
    for name in registry.names():
        let function = registry.get(name)
        let native = NativeObj(name: name, fn: function)
        self.globals.define(name, nativeValue(native))
        self.installedBuiltins.add(name)
    for name, value in builtinModule.builtinValues():
        self.globals.define(name, value)
    for name in builtinModule.builtinModuleNames():
        self.builtinModules[name] = builtinModule.createBuiltinModule(name)
    if "sys" in self.builtinModules:
        var sysModule = self.builtinModules["sys"]
        var argv: seq[Value] = @[]
        for argument in self.scriptArgs:
            argv.add(stringValue(argument))
        sysModule.moduleValue.namespace["argv"] = listValue(argv)
    self.globals.define("true", boolValue(true))
    self.globals.define("false", boolValue(false))
    self.globals.define("none", noneValue())
    for classPair in [("Exception", ""), ("ValueError", "Exception"),
                      ("TypeError", "Exception"), ("NameError", "Exception"),
                      ("AttributeError", "Exception"), ("IndexError", "Exception"),
                      ("KeyError", "Exception"), ("RuntimeError", "Exception"),
                      ("ZeroDivisionError", "RuntimeError"),
                      ("ImportError", "Exception"), ("StopIteration", "Exception"),
                      ("SyntaxError", "Exception"), ("IndentationError", "SyntaxError"),
                      ("KeyboardInterrupt", "Exception"), ("RecursionError", "RuntimeError"),
                      ("MemoryError", "Exception"), ("OverflowError", "ArithmeticError"),
                      ("ArithmeticError", "Exception"), ("OSError", "Exception"),
                      ("IOError", "OSError"), ("FileNotFoundError", "OSError")
                      ]:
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
    if self.environment.globalNames.hasKey(name):
        return self.environment.root().lookup(name)
    self.environment.lookup(name)

proc defineGlobal*(self: Interpreter, name: string, value: Value) =
    self.globals.define(name, value)

proc setVariable*(self: Interpreter, name: string, value: Value,
                  globalNames: seq[string] = @[]) =
    if name in globalNames:
        self.globals.define(name, value)
        return
    if self.environment.globalNames.hasKey(name):
        self.globals.define(name, value)
        return
    if self.environment.nonlocalNames.hasKey(name):
        if not self.environment.assignNonlocal(name, value):
            self.normalizeError("SyntaxError", "no binding for nonlocal '" & name &
                                "'", self.currentLocation(IdentifierExpr(name: name)))
        return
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
        for character in runeStrings(value.stringValue):
            result.add(stringValue(character))
    of vkBytes:
        for character in value.bytesValue:
            result.add(intValue(ord(character)))
    of vkDict:
        for key in value.dictValue.keys:
            if key in value.dictData.originals:
                result.add(value.dictData.originals[key])
            else:
                result.add(originalKeyValue(key))
    of vkGenerator:
        ## collect lazily, one resume at a time, until exhaustion
        while true:
            let produced = self.nextGenerator(value, noneValue())
            if not produced.hasValue:
                break
            result.add(produced.value)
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
    if a == low(int) and b == -1: return 0
    result = a mod b
    if result != 0 and ((result < 0) != (b < 0)):
        result += b

proc checkedAdd(self: Interpreter, a, b: int,
                location: SourceLocation): int =
    if (b > 0 and a > high(int) - b) or (b < 0 and a < low(int) - b):
        self.normalizeError("OverflowError", "integer addition overflow", location)
    a + b

proc checkedSub(self: Interpreter, a, b: int,
                location: SourceLocation): int =
    if (b < 0 and a > high(int) + b) or (b > 0 and a < low(int) + b):
        self.normalizeError("OverflowError", "integer subtraction overflow", location)
    a - b

proc checkedMul(self: Interpreter, a, b: int,
                location: SourceLocation): int =
    if a == 0 or b == 0: return 0
    if (a == low(int) and b == -1) or (b == low(int) and a == -1):
        self.normalizeError("OverflowError", "integer multiplication overflow", location)
    if a > 0:
        if (b > 0 and a > high(int) div b) or
                (b < 0 and b < low(int) div a):
            self.normalizeError("OverflowError", "integer multiplication overflow", location)
    else:
        if (b > 0 and a < low(int) div b) or
                (b < 0 and a < high(int) div b):
            self.normalizeError("OverflowError", "integer multiplication overflow", location)
    a * b

# ---- equality / comparison --------------------------------------------------

proc evalCps(self: Interpreter, state: GenState, expr: Expr,
             k: GeneratorCont): Value
proc execStmtCps(self: Interpreter, state: GenState, stmt: Expr,
                 k: GeneratorCont): Value
proc execBlockCps(self: Interpreter, state: GenState, statements: seq[Expr],
                  start: int, k: GeneratorCont): Value
proc enterEval(self: Interpreter, location: SourceLocation) =
    ## Counts nested operator/comparison evaluations (which can re-enter the
    ## interpreter through `__eq__`/`__lt__` hooks) so that pathological
    ## nesting raises RecursionError instead of overflowing the native stack.
    inc self.evalDepth
    if self.evalDepth > MaxCallDepth * 4:
        dec self.evalDepth
        self.normalizeError("RecursionError", "maximum recursion depth exceeded", location)

proc leaveEval(self: Interpreter) =
    if self.evalDepth > 0: dec self.evalDepth

proc evaluateComparison(self: Interpreter, operatorKind: TokenKind,
                        leftValue, rightValue: Value,
                        location: SourceLocation): bool =
    self.enterEval(location)
    defer: self.leaveEval()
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
            if leftValue.kind == vkInt and rightValue.kind == vkInt:
                case operatorKind
                of Lt: return leftValue.intValue < rightValue.intValue
                of LtEq: return leftValue.intValue <= rightValue.intValue
                of Gt: return leftValue.intValue > rightValue.intValue
                of GtEq: return leftValue.intValue >= rightValue.intValue
                else: return false
            if leftValue.kind == vkInt and rightValue.kind == vkFloat:
                let comparison = compareIntFloat(leftValue.intValue, rightValue.floatValue)
                if comparison == 2: return false
                case operatorKind
                of Lt: return comparison < 0
                of LtEq: return comparison <= 0
                of Gt: return comparison > 0
                of GtEq: return comparison >= 0
                else: return false
            if leftValue.kind == vkFloat and rightValue.kind == vkInt:
                let comparison = compareIntFloat(rightValue.intValue, leftValue.floatValue)
                if comparison == 2: return false
                case operatorKind
                of Lt: return comparison > 0
                of LtEq: return comparison >= 0
                of Gt: return comparison < 0
                of GtEq: return comparison <= 0
                else: return false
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
        of vkBytes:
            if leftValue.kind != vkInt:
                self.normalizeError("TypeError", "'in <bytes>' requires an integer as left operand, not " &
                                    typeName(leftValue), location)
            present = leftValue.intValue >= 0 and leftValue.intValue <= 255 and
                char(leftValue.intValue) in rightValue.bytesValue
        else:
            self.normalizeError("TypeError", "argument of type '" & typeName(rightValue) &
                                "' is not iterable", location)
        return if operatorKind == In: present else: not present
    else:
        self.normalizeError("RuntimeError", "Unsupported comparison operator", location)

# ---- binary arithmetic ------------------------------------------------------


proc checkedRepeatCount(self: Interpreter, unitLength, count: int,
                        location: SourceLocation): int =
    ## Guard against overflow and absurd allocation sizes for `x * n`.
    if count <= 0 or unitLength <= 0: return 0
    if count > MaxSequenceLength or unitLength > MaxSequenceLength div count:
        self.normalizeError("MemoryError",
            "repeated sequence would be too large", location)
    count

proc repeatSequence(self: Interpreter, sequence, times: Value,
                    location: SourceLocation): Value =
    var count = times.intValue
    if count < 0: count = 0
    case sequence.kind
    of vkString:
        let safeCount = self.checkedRepeatCount(sequence.stringValue.len, count, location)
        stringValue(sequence.stringValue.repeat(safeCount))
    of vkBytes:
        let safeCount = self.checkedRepeatCount(sequence.bytesValue.len, count, location)
        bytesValue(sequence.bytesValue.repeat(safeCount))
    of vkList:
        let safeCount = self.checkedRepeatCount(sequence.listValue.len, count, location)
        var items: seq[Value] = @[]
        for ignored in 0 ..< safeCount:
            items.add(sequence.listValue)
        listValue(items)
    of vkTuple:
        let safeCount = self.checkedRepeatCount(sequence.tupleValue.len, count, location)
        var items: seq[Value] = @[]
        for ignored in 0 ..< safeCount:
            items.add(sequence.tupleValue)
        tupleValue(items)
    else:
        self.normalizeError("TypeError", "Cannot repeat " & typeName(sequence), location)

proc evalBinary(self: Interpreter, operatorKind: TokenKind, leftValue,
                rightValue: Value, location: SourceLocation): Value =
    self.enterEval(location)
    defer: self.leaveEval()
    if isNumber(leftValue) and isNumber(rightValue):
        let bothInt = leftValue.kind == vkInt and rightValue.kind == vkInt
        case operatorKind
        of Add:
            if bothInt: return intValue(self.checkedAdd(leftValue.intValue,
                    rightValue.intValue, location))
            return floatValue(asFloat(leftValue) + asFloat(rightValue))
        of Sub:
            if bothInt: return intValue(self.checkedSub(leftValue.intValue,
                    rightValue.intValue, location))
            return floatValue(asFloat(leftValue) - asFloat(rightValue))
        of Mul:
            if bothInt: return intValue(self.checkedMul(leftValue.intValue,
                    rightValue.intValue, location))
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
                if leftValue.intValue == low(int) and rightValue.intValue == -1:
                    self.normalizeError("OverflowError", "integer division overflow", location)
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
                        powerResult = self.checkedMul(powerResult, base, location)
                    exponent = exponent shr 1
                    if exponent > 0:
                        base = self.checkedMul(base, base, location)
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
                let shift = rightValue.intValue
                if shift >= 64:
                    self.normalizeError("OverflowError",
                                        "integer shift count is too large", location)
                let left = leftValue.intValue
                if left != 0 and shift >= 63:
                    self.normalizeError("OverflowError",
                                        "integer left shift overflow", location)
                if left != 0 and shift > 0:
                    let factor = 1 shl shift
                    if left > high(int) div factor or
                            left < low(int) div factor:
                        self.normalizeError("OverflowError",
                                            "integer left shift overflow", location)
                return intValue(left shl shift)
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
        if leftValue.kind == vkBytes and rightValue.kind == vkBytes:
            return bytesValue(leftValue.bytesValue & rightValue.bytesValue)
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
        if leftValue.kind == vkBytes and rightValue.kind == vkInt:
            return self.repeatSequence(leftValue, rightValue, location)
        if leftValue.kind == vkInt and rightValue.kind == vkBytes:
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
proc splitTypeUnion(annotation: string): seq[string] =
    ## Splits a type annotation into union alternatives, ignoring `|` that is
    ## nested inside brackets, braces, parentheses or quoted literals.
    ## `list[int | str]` is one alternative; `dict[str, int] | none` is two.
    let text = annotation.strip()
    result = @[]
    if text.len == 0:
        return
    var depth = 0
    var inString = false
    var escaped = false
    var start = 0
    var index = 0
    while index < text.len:
        let ch = text[index]
        if inString:
            if escaped: escaped = false
            elif ch == '\\': escaped = true
            elif ch == '"': inString = false
        else:
            case ch
            of '"': inString = true
            of '[', '(', '{': inc depth
            of ']', ')', '}': dec depth
            of '|':
                if depth == 0:
                    result.add(text[start ..< index].strip())
                    start = index + 1
            else: discard
        inc index
    result.add(text[start .. ^1].strip())

proc splitTypeTopLevel(text: string, delimiter: char): seq[string] =
    ## Splits on `delimiter` only at nesting depth 0 and outside string literals.
    result = @[]
    var depth = 0
    var inString = false
    var escaped = false
    var start = 0
    for index, ch in text:
        if inString:
            if escaped: escaped = false
            elif ch == '\\': escaped = true
            elif ch == '"': inString = false
        else:
            case ch
            of '"': inString = true
            of '[', '(', '{': inc depth
            of ']', ')', '}': dec depth
            else:
                if ch == delimiter and depth == 0:
                    result.add(text[start ..< index].strip())
                    start = index + 1
    result.add(text[start .. ^1].strip())

proc unescapeTypeString(text: string): string =
    ## Decodes the canonical quoted form produced by the parser
    ## (`"red\n"`) back to the raw string value.
    var index = 1
    while index < text.len - 1:
        let ch = text[index]
        if ch == '\\' and index + 1 < text.len - 1:
            inc index
            case text[index]
            of 'n': result.add('\n')
            of 't': result.add('\t')
            of 'r': result.add('\r')
            of '\\': result.add('\\')
            of '"': result.add('"')
            else: result.add(text[index])
        else:
            result.add(ch)
        inc index

proc typeLiteralValue(text: string): tuple[ok: bool, value: Value] =
    ## Converts one literal member of a type expression (quoted string, int,
    ## float, bool, none) into a runtime value.
    let atom = text.strip()
    if atom.len >= 2 and atom[0] == '"' and atom[^1] == '"':
        return (true, stringValue(unescapeTypeString(atom)))
    case atom
    of "true": return (true, boolValue(true))
    of "false": return (true, boolValue(false))
    of "none": return (true, noneValue())
    else: discard
    try:
        if '.' in atom or 'e' in atom or 'E' in atom:
            return (true, floatValue(parseFloat(atom)))
        return (true, intValue(parseInt(atom)))
    except CatchableError:
        return (false, noneValue())

proc isLiteralTypeText(text: string): bool =
    let atom = text.strip()
    if atom.len == 0: return false
    if atom[0] == '"' and atom[^1] == '"' and atom.len >= 2: return true
    if atom in ["true", "false", "none"]: return true
    var digits = atom
    if digits.len > 0 and digits[0] == '-': digits = digits[1 .. ^1]
    if digits.len == 0: return false
    var hasDigit = false
    for ch in digits:
        if ch.isDigit: hasDigit = true
        elif ch notin {'.', 'e', 'E', '+', '-'}: return false
    hasDigit

proc genericTypeParts(annotation: string): tuple[name: string, arguments: seq[string]] =
    let text = annotation.strip()
    if text.len == 0 or text[0] in {'{', '[', '"'} or text.startsWith("func("):
        return (text, @[])
    var opening = -1
    for index, ch in text:
        if ch == '[':
            opening = index
            break
        if ch in {'(', '{', '"'}:
            return (text, @[])
    if opening < 0 or not text.endsWith("]"):
        return (text, @[])
    result.name = text[0 ..< opening].strip()
    let contents = text[opening + 1 ..< text.len - 1]
    result.arguments = splitTypeTopLevel(contents, ',')

proc typeMatches(self: Interpreter, value: Value, expected: string,
                 classValue: Value, typeVariables: seq[string],
                 aliasesSeen: seq[string]): bool =
    ## Runtime support for annotations and `isinstance`-like checks.
    discard classValue
    let alternatives = splitTypeUnion(expected)
    if alternatives.len > 1:
        for alternative in alternatives:
            if self.typeMatches(value, alternative, noneValue(), typeVariables,
                                aliasesSeen):
                return true
        return false
    let text = expected.strip()
    if text.len == 0:
        return true
    ## --- extended typedef forms -------------------------------------------
    if isLiteralTypeText(text):
        let literal = typeLiteralValue(text)
        if literal.ok:
            return valuesEqual(value, literal.value)
    if text[0] == '[' and text[^1] == ']':
        ## Literal list type, e.g. `typedef ls = ["sobuj", "masum"]`:
        ## a list value must equal the literal list element-wise; any other
        ## value must equal one of the listed elements (enum style).
        let items = splitTypeTopLevel(text[1 ..< text.len - 1], ',')
        var literals: seq[Value] = @[]
        for itemText in items:
            let literal = typeLiteralValue(itemText)
            if not literal.ok: return false
            literals.add(literal.value)
        if value.kind == vkList:
            ## List value: every element must be one of the listed values.
            for element in value.listValue:
                var matched = false
                for candidate in literals:
                    if valuesEqual(element, candidate): matched = true
                if not matched: return false
            return true
        ## Scalar value: must equal one of the listed values.
        for candidate in literals:
            if valuesEqual(value, candidate): return true
        return false
    if text[0] == '{' and text[^1] == '}':
        ## Object type, e.g. `{name:str, age:int}`: a dict with the listed
        ## keys whose values match the listed field types.
        if value.kind != vkDict: return false
        let fields = splitTypeTopLevel(text[1 ..< text.len - 1], ',')
        for fieldText in fields:
            let colon = fieldText.find(':')
            if colon <= 0: return false
            var keyName = fieldText[0 ..< colon].strip()
            if keyName.len >= 2 and keyName[0] == '"' and keyName[^1] == '"':
                keyName = unescapeTypeString(keyName)
            let fieldType = fieldText[colon + 1 .. ^1].strip()
            let key = stringValue(keyName)
            let found = dictLookup(value, key)
            if not found.found: return false
            if not self.typeMatches(found.value, fieldType, noneValue(),
                                    typeVariables, aliasesSeen):
                return false
        return true
    if text.startsWith("func("):
        ## Function type: any callable passes; the signature text is
        ## informational.
        return value.kind in {vkFunction, vkNative, vkBoundMethod, vkClass}
    let parsed = genericTypeParts(expected)
    let name = parsed.name
    if name in typeVariables:
        return true
    let alias = self.lookup("__type__" & name)
    if alias.found and alias.value.kind == vkString:
        if name in aliasesSeen:
            return false
        for alternative in splitTypeUnion(alias.value.stringValue):
            if self.typeMatches(value, alternative.strip(), noneValue(),
                                typeVariables, aliasesSeen & @[name]):
                return true
        return false
    case name
    of "", "any", "Any": return true
    of "int": return value.kind in {vkInt, vkBool}
    of "float": return value.kind == vkFloat
    of "number": return value.kind in {vkInt, vkFloat}
    of "str", "string": return value.kind == vkString
    of "bytes": return value.kind == vkBytes
    of "bool", "boolean": return value.kind == vkBool
    of "none", "None": return value.kind == vkNone
    of "list":
        if value.kind != vkList: return false
        if parsed.arguments.len == 0: return true
        if parsed.arguments.len != 1: return false
        for item in value.listValue:
            if not self.typeMatches(item, parsed.arguments[0], noneValue(),
                                    typeVariables, aliasesSeen):
                return false
        return true
    of "dict":
        if value.kind != vkDict: return false
        if parsed.arguments.len == 0: return true
        if parsed.arguments.len != 2: return false
        for encoded, item in value.dictValue:
            let key = if encoded in value.dictData.originals:
                          value.dictData.originals[encoded]
                      else: stringValue(originalKey(encoded))
            if not self.typeMatches(key, parsed.arguments[0], noneValue(),
                                    typeVariables, aliasesSeen) or
               not self.typeMatches(item, parsed.arguments[1], noneValue(),
                                    typeVariables, aliasesSeen):
                return false
        return true
    of "set":
        if value.kind != vkSet: return false
        if parsed.arguments.len == 0: return true
        if parsed.arguments.len != 1: return false
        for item in value.setValue:
            if not self.typeMatches(item, parsed.arguments[0], noneValue(),
                                    typeVariables, aliasesSeen):
                return false
        return true
    of "tuple": return value.kind == vkTuple
    of "function", "callable": return value.kind in {vkFunction, vkNative, vkBoundMethod, vkClass}
    of "object": return true
    else:
        let klass = self.lookup(name)
        if klass.found and klass.value.kind == vkClass:
            return value.kind == vkInstance and
                   self.isSubclass(value.instanceValue.klass, name)
        return typeName(value) == name

proc expandedAnnotation(self: Interpreter, annotation: string,
                        aliasesSeen: seq[string] = @[]): string =
    let parsed = genericTypeParts(annotation)
    let alias = self.lookup("__type__" & parsed.name)
    if alias.found and alias.value.kind == vkString and
       parsed.name notin aliasesSeen:
        return self.expandedAnnotation(alias.value.stringValue,
                                       aliasesSeen & @[parsed.name])
    annotation.strip()

proc typeMismatchDetail(self: Interpreter, value: Value, expected: string,
                        typeVariables: seq[string] = @[],
                        aliasesSeen: seq[string] = @[]): string =
    if self.typeMatches(value, expected, noneValue(), typeVariables):
        return ""
    let parsed = genericTypeParts(expected)
    let alias = self.lookup("__type__" & parsed.name)
    if alias.found and alias.value.kind == vkString and
       parsed.name notin aliasesSeen:
        for alternative in splitTypeUnion(alias.value.stringValue):
            let detail = self.typeMismatchDetail(value, alternative.strip(),
                typeVariables, aliasesSeen & @[parsed.name])
            if detail.len > 0: return detail
    if parsed.name == "list" and value.kind == vkList and
       parsed.arguments.len == 1:
        for index, item in value.listValue:
            let detail = self.typeMismatchDetail(item, parsed.arguments[0],
                                                  typeVariables, aliasesSeen)
            if detail.len > 0:
                return "item at index " & $index & ": " & detail
    elif parsed.name == "set" and value.kind == vkSet and
         parsed.arguments.len == 1:
        for item in value.setValue:
            let detail = self.typeMismatchDetail(item, parsed.arguments[0],
                                                  typeVariables, aliasesSeen)
            if detail.len > 0:
                return "set item " & repr(item) & ": " & detail
    elif parsed.name == "dict" and value.kind == vkDict and
         parsed.arguments.len == 2:
        for encoded, item in value.dictValue:
            let key = if encoded in value.dictData.originals:
                          value.dictData.originals[encoded]
                      else: stringValue(originalKey(encoded))
            let keyDetail = self.typeMismatchDetail(key, parsed.arguments[0],
                                                     typeVariables, aliasesSeen)
            if keyDetail.len > 0:
                return "key " & repr(key) & ": " & keyDetail
            let valueDetail = self.typeMismatchDetail(item, parsed.arguments[1],
                                                       typeVariables, aliasesSeen)
            if valueDetail.len > 0:
                return "value for key " & repr(key) & ": " & valueDetail
    "expects " & self.expandedAnnotation(expected) & ", got " & typeName(value)

proc checkAnnotation(self: Interpreter, parameterName, expected: string,
                     value: Value, location: SourceLocation,
                     typeVariables: seq[string] = @[]) =
    if expected.len == 0:
        return
    let alternatives = splitTypeUnion(expected)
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
        if self.typeMatches(value, alternative, noneValue(), typeVariables):
            return
    self.normalizeError("TypeError", "argument '" & parameterName & "' " &
                        self.typeMismatchDetail(value, expected, typeVariables),
                        location)

# ---- argument binding -------------------------------------------------------

proc bindArguments(self: Interpreter, function: FunctionObj,
                   positional: seq[Value],
                   keywords: seq[tuple[name: string, value: Value]],
                   location: SourceLocation): Environment =
    result = newEnvironment(cast[Environment](function.closureEnvironment))
    let parameters = function.parameters
    var typeVariables = function.generics
    if function.ownerClass.kind == vkClass:
        for name in function.ownerClass.classValue.generics:
            if name notin typeVariables:
                typeVariables.add(name)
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
        elif positionalIndex < positional.len and
             not seenKeyword.hasKey(parameter.name) and not parameter.keywordOnly:
            let value = positional[positionalIndex]
            self.checkAnnotation(parameter.name, parameter.typeName, value, location,
                                 typeVariables)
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
            self.checkAnnotation(parameter.name, parameter.typeName, value, location,
                                 typeVariables)
            result.define(parameter.name, value)
        elif parameter.defaultValue != nil:
            let value = function.defaults[index]
            self.checkAnnotation(parameter.name, parameter.typeName, value, location,
                                 typeVariables)
            result.define(parameter.name, value)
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
    if function.isMethod and methodReceiver.kind != vkNone and
            not function.injectSelf:
        var withReceiver = @[methodReceiver]
        withReceiver.add(positional)
        positional = withReceiver
    let callEnvironment = self.bindArguments(function, positional, keywords, location)
    if function.injectSelf and methodReceiver.kind != vkNone:
        ## `func greet(name: str)` inside a class body: `self` is bound implicitly
        ## so the method body can use `self.field` without declaring it.
        callEnvironment.define("self", methodReceiver)
    if function.isGenerator:
        ## A generator function does not run its body: it returns a suspended
        ## generator object. The body executes lazily, one resume at a time.
        return self.newGenerator(function, callEnvironment)
    if self.callDepth >= MaxCallDepth:
        self.normalizeError("RecursionError", "maximum recursion depth exceeded",
                            location)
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
        if function.returnType.len > 0:
            self.checkAnnotation(function.name & " return", function.returnType,
                                 returned.value, location,
                                 function.generics)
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
        injectSelf: expr.isMethod and
            (expr.parameters.len == 0 or expr.parameters[0].name != "self"),
        parameters: expr.parameters,
        returnType: expr.returnType,
        generics: expr.generics,
        body: @[],
        isAsync: expr.isAsync,
        isGenerator: bodyContainsYield(expr.body),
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

proc invokeNativeMethod(self: Interpreter, native: NativeObj, receiver: Value,
                        arguments: seq[Value],
                        keywords: seq[tuple[name: string, value: Value]]): Value =
    ## Runs a native class method/classmethod with its receiver available to
    ## the C callback through `thm_args_receiver`. Static methods and plain
    ## native functions never see a receiver.
    if receiver.kind != vkNone and native.isMethod and not native.isStatic:
        native_abi.setNativeReceiver(receiver, true)
        try:
            return self.withExceptionLookup(proc(): Value =
                native.fn(RootRef(self), arguments, keywords))
        finally:
            native_abi.setNativeReceiver(noneValue(), false)
    self.withExceptionLookup(proc(): Value =
        native.fn(RootRef(self), arguments, keywords))

proc callValue*(self: Interpreter, callee: Value, arguments: seq[Value],
                location: SourceLocation): Value =
    if self.isShutdown:
        self.normalizeError("RuntimeError", "interpreter has been shut down", location)
    case callee.kind
    of vkFunction:
        self.executeFunction(callee.functionValue, arguments, @[], location)
    of vkNative:
        let native = callee.nativeValue
        self.withExceptionLookup(proc(): Value =
            native.fn(RootRef(self), arguments, @[]))
    of vkBoundMethod:
        let bound = callee.boundValue
        if bound.function.kind == vkClass:
            self.instantiate(bound.function, arguments, @[], location)
        elif bound.function.kind == vkFunction:
            self.executeFunction(bound.function.functionValue, arguments, @[], location)
        elif bound.function.kind == vkNative:
            self.invokeNativeMethod(bound.function.nativeValue, bound.receiver,
                                    arguments, @[])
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
        elif constructor.kind == vkNative:
            try:
                discard self.invokeNativeMethod(constructor.nativeValue, instance,
                                                arguments, keywords)
            except ValueError as error:
                self.rethrow(error, location)
        return instance
    var instance = instanceValue(InstanceObj(klass: klass, fields: fields,
                                             superReceiver: noneValue()))
    let constructor = self.lookupClassValue(klass, "__init__")
    if constructor.kind == vkFunction:
        discard self.executeFunction(constructor.functionValue, arguments,
                                     keywords, location, instance)
    elif constructor.kind == vkNative:
        try:
            discard self.invokeNativeMethod(constructor.nativeValue, instance,
                                            arguments, keywords)
        except ValueError as error:
            self.rethrow(error, location)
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
        if bound.function.kind == vkNative:
            try:
                return self.invokeNativeMethod(bound.function.nativeValue,
                                               bound.receiver, arguments, keywords)
            except ValueError as error:
                self.rethrow(error, location)
        return self.callValue(bound.function, arguments, location)
    if callee.kind == vkFunction:
        return self.executeFunction(callee.functionValue, arguments, keywords, location)
    if callee.kind == vkNative:
        try:
            return callee.nativeValue.fn(RootRef(self), arguments, keywords)
        except ValueError as error:
            self.rethrow(error, location)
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
    var klass = ClassObj(name: expr.name, generics: expr.generics,
                         bases: bases, source: self.currentLocation(expr),
                         isException: isException, parentException: parentException)
    let classObject = classValue(klass)
    ## Canonical C3 linearization, shared with native ABI classes
    ## (`computeC3Mro` in runtime/values.nim).
    let linearized = computeC3Mro(classObject, bases)
    if not linearized.ok:
        self.normalizeError("TypeError", "cannot create a consistent method resolution order " &
                            "for class '" & expr.name & "'", self.currentLocation(expr))
    klass.mro = linearized.mro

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
        let owner = if self.currentClass.kind == vkClass:
                        self.currentClass
                    else:
                        receiver.value.instanceValue.klass
        let receiverClass = receiver.value.instanceValue.klass
        for index, entry in receiverClass.classValue.mro:
            if entry.classValue == owner.classValue:
                if index + 1 >= receiverClass.classValue.mro.len:
                    self.normalizeError("RuntimeError", "no next class in method resolution order",
                                        self.currentLocation(expr))
                let superClass = receiverClass.classValue.mro[index + 1]
                var proxy = InstanceObj(klass: superClass,
                                        fields: initTable[string, Value]())
                proxy.superReceiver = receiver.value
                return instanceValue(proxy)
        self.normalizeError("RuntimeError", "current class is not in the receiver's method resolution order",
                            self.currentLocation(expr))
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
        if keyExpr == nil:
            let unpacked = expr.values[index].accept(self)
            if unpacked.kind != vkDict:
                self.normalizeError("TypeError", "dictionary unpacking requires a dict",
                                    self.currentLocation(expr.values[index]))
            for encoded, value in unpacked.dictValue:
                entries[encoded] = value
                if encoded in unpacked.dictData.originals:
                    originals[encoded] = unpacked.dictData.originals[encoded]
            continue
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

proc substituteTypeVariables(annotation: string,
        substitutions: Table[string, string]): string =
    var index = 0
    while index < annotation.len:
        if annotation[index].isAlphaAscii or annotation[index] == '_':
            let start = index
            inc index
            while index < annotation.len and
                  (annotation[index].isAlphaNumeric or annotation[index] == '_'):
                inc index
            let identifier = annotation[start ..< index]
            result.add(if identifier in substitutions:
                           substitutions[identifier]
                       else: identifier)
        else:
            result.add(annotation[index])
            inc index

proc typeArgumentName(value: Value): string =
    case value.kind
    of vkNative: value.nativeValue.name
    of vkClass: value.classValue.name
    of vkString: value.stringValue
    else: ""

proc specialize(function: FunctionObj,
        substitutions: Table[string, string]): FunctionObj =
    result = FunctionObj(
        name: function.name,
        parameters: function.parameters,
        returnType: substituteTypeVariables(function.returnType, substitutions),
        generics: @[],
        body: function.body,
        isAsync: function.isAsync,
        isGenerator: function.isGenerator,
        isMethod: function.isMethod,
        injectSelf: function.injectSelf,
        ownerClass: function.ownerClass,
        source: function.source,
        closureEnvironment: function.closureEnvironment,
        defaults: function.defaults,
        decorators: function.decorators)
    for index in 0 ..< result.parameters.len:
        result.parameters[index].typeName = substituteTypeVariables(
            result.parameters[index].typeName, substitutions)

proc specializeClassMethod(value, owner: Value,
        substitutions: Table[string, string]): Value =
    if value.kind != vkFunction:
        return value
    var function = specialize(value.functionValue, substitutions)
    function.ownerClass = owner
    functionValue(function)

proc evaluateIndex(self: Interpreter, expr: IndexExpr, objectValue: Value,
                   indexValue: Value, location: SourceLocation): Value =
    if objectValue.kind == vkFunction and
       objectValue.functionValue.generics.len > 0:
        let typeArguments = if indexValue.kind == vkTuple:
                                indexValue.tupleValue
                            else: @[indexValue]
        let supplied = typeArguments.len
        if supplied != objectValue.functionValue.generics.len:
            self.normalizeError("TypeError", objectValue.functionValue.name &
                                "() expects " &
                                $objectValue.functionValue.generics.len &
                                " generic type argument(s), got " & $supplied,
                                location)
        var substitutions = initTable[string, string]()
        for index, genericName in objectValue.functionValue.generics:
            let typeName = typeArgumentName(typeArguments[index])
            if typeName.len == 0:
                self.normalizeError("TypeError", "generic argument for '" &
                                    genericName & "' must be a type", location)
            substitutions[genericName] = typeName
        return functionValue(specialize(objectValue.functionValue, substitutions))
    if objectValue.kind == vkClass and objectValue.classValue.generics.len > 0:
        let typeArguments = if indexValue.kind == vkTuple:
                                indexValue.tupleValue
                            else: @[indexValue]
        if typeArguments.len != objectValue.classValue.generics.len:
            self.normalizeError("TypeError", "class '" & objectValue.classValue.name &
                                "' expects " & $objectValue.classValue.generics.len &
                                " generic type argument(s), got " & $typeArguments.len,
                                location)
        var substitutions = initTable[string, string]()
        for index, typeArgument in typeArguments:
            let typeName = typeArgumentName(typeArgument)
            if typeName.len == 0:
                self.normalizeError("TypeError", "generic class arguments must be types",
                                    location)
            substitutions[objectValue.classValue.generics[index]] = typeName
        let original = objectValue.classValue
        var specialized = ClassObj(name: original.name, generics: @[],
            bases: original.bases, attrs: initTable[string, Value](),
            properties: initTable[string, PropertyObj](), mro: @[],
            isException: original.isException,
            parentException: original.parentException, source: original.source)
        let specializedValue = classValue(specialized)
        for entry in original.mro:
            if entry.classValue == original:
                specialized.mro.add(specializedValue)
            else:
                specialized.mro.add(entry)
        for name, attribute in original.attrs:
            specialized.attrs[name] = specializeClassMethod(attribute,
                specializedValue, substitutions)
        for name, property in original.properties:
            specialized.properties[name] = PropertyObj(
                getter: specializeClassMethod(property.getter, specializedValue,
                                              substitutions),
                setter: specializeClassMethod(property.setter, specializedValue,
                                              substitutions),
                deleter: specializeClassMethod(property.deleter, specializedValue,
                                               substitutions))
        return specializedValue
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
        let characters = runeStrings(objectValue.stringValue)
        let index = normalizedIndex(indexValue.intValue, characters.len, "string")
        result = stringValue(characters[index])
    of vkBytes:
        let index = normalizedIndex(indexValue.intValue, objectValue.bytesValue.len,
                                    "bytes")
        result = intValue(ord(objectValue.bytesValue[index]))
    else:
        self.normalizeError("TypeError", "'" & typeName(objectValue) &
                            "' object is not subscriptable", location)

method visitIndexExpr*(self: Interpreter, expr: IndexExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    let location = self.currentLocation(expr)
    let indexValue = expr.index.accept(self)
    try:
        self.evaluateIndex(expr, objectValue, indexValue, location)
    except ValueError as error:
        self.rethrow(error, location)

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
        if start < 0:
            if start < -length: start = 0
            else: start += length
    if stopExpr != nil:
        let value = stopExpr.accept(self)
        if value.kind != vkInt:
            self.normalizeError("TypeError", "slice indices must be integers", location)
        stop = value.intValue
        if stop < 0:
            if stop < -length: stop = -1
            else: stop += length
    (start, stop, step)

proc evaluateSlice(self: Interpreter, expr: SliceExpr, objectValue: Value,
                   location: SourceLocation): Value =
    case objectValue.kind
    of vkList, vkTuple, vkString, vkBytes:
        let length =
            if objectValue.kind == vkList: objectValue.listValue.len
            elif objectValue.kind == vkTuple: objectValue.tupleValue.len
            elif objectValue.kind == vkBytes: objectValue.bytesValue.len
            else: runeCount(objectValue.stringValue)
        let bounds = self.sliceBounds(length, expr.start, expr.stop, expr.step, location)
        if objectValue.kind == vkString:
            if bounds.step == 1:
                let start = clamp(bounds.start, 0, length)
                let stop = clamp(bounds.stop, 0, length)
                return stringValue(runeSlice(objectValue.stringValue, start, stop))
            let characters = runeStrings(objectValue.stringValue)
            var text = ""
            var index = bounds.start
            if bounds.step > 0:
                while index < min(bounds.stop, length):
                    text.add(characters[index])
                    index += bounds.step
            else:
                while index > bounds.stop and index >= 0 and index < length:
                    text.add(characters[index])
                    index += bounds.step
            return stringValue(text)
        if objectValue.kind == vkBytes:
            var raw = ""
            var index = bounds.start
            if bounds.step > 0:
                while index < min(bounds.stop, length):
                    raw.add(objectValue.bytesValue[index])
                    index += bounds.step
            else:
                while index > bounds.stop and index >= 0 and index < length:
                    raw.add(objectValue.bytesValue[index])
                    index += bounds.step
            return bytesValue(raw)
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

method visitSliceExpr*(self: Interpreter, expr: SliceExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    self.evaluateSlice(expr, objectValue, self.currentLocation(expr))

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

method visitSwitchExpr*(self: Interpreter, expr: SwitchExpr): Value =
    let switchValue = expr.controllingExpr.accept(self)
    var startIndex = -1
    var defaultIndex = -1
    for index, clause in expr.clauses:
        if clause.isDefault:
            defaultIndex = index
        elif startIndex < 0:
            let caseValue = clause.caseValue.accept(self)
            if self.evaluateComparison(TokenKind.EqEq, switchValue, caseValue,
                                       self.currentLocation(clause.caseValue)):
                startIndex = index
    if startIndex < 0:
        startIndex = defaultIndex
    if startIndex < 0:
        return noneValue()
    var resultValue = noneValue()
    try:
        for index in startIndex ..< expr.clauses.len:
            resultValue = self.executeBlock(expr.clauses[index].body)
    except BreakSignal:
        discard
    return resultValue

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
    if iterable.kind == vkGenerator:
        ## lazy: pull one item per iteration so infinite generators work
        var resultValue = noneValue()
        var broke = false
        while true:
            let produced = self.nextGenerator(iterable, noneValue())
            if not produced.hasValue:
                break
            let item = produced.value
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
        return resultValue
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

method visitGlobalExpr*(self: Interpreter, expr: GlobalExpr): Value =
    for name in expr.names:
        self.environment.declareGlobal(name)
    noneValue()

method visitNonlocalExpr*(self: Interpreter, expr: NonlocalExpr): Value =
    for name in expr.names:
        self.environment.declareNonlocal(name)
    noneValue()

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

proc evalUnary(self: Interpreter, operatorKind: TokenKind, operand: Value,
               location: SourceLocation): Value =
    self.enterEval(location)
    defer: self.leaveEval()
    case operatorKind
    of Add:
        if not isNumber(operand):
            self.normalizeError("TypeError", "bad operand type for unary +: '" &
                                typeName(operand) & "'", location)
        operand
    of Sub:
        case operand.kind
        of vkInt:
            if operand.intValue == low(int):
                self.normalizeError("OverflowError", "integer negation overflow", location)
            intValue(-operand.intValue)
        of vkFloat: floatValue(-operand.floatValue)
        else:
            self.normalizeError("TypeError", "bad operand type for unary -: '" &
                                typeName(operand) & "'", location)
    of Not:
        boolValue(not truthy(operand))
    of BitwiseNot:
        if operand.kind != vkInt:
            self.normalizeError("TypeError", "bad operand type for unary ~: '" &
                                typeName(operand) & "'", location)
        intValue(not operand.intValue)
    else:
        self.normalizeError("RuntimeError", "unsupported unary operator", location)

method visitUnaryExpr*(self: Interpreter, expr: UnaryExpr): Value =
    let operand = expr.operand.accept(self)
    self.evalUnary(expr.opr.kind, operand, self.currentLocation(expr))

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
    of "SliceExpr":
        let sliceExpr = SliceExpr(target)
        var objectValue = sliceExpr.objectExpr.accept(self)
        if objectValue.kind != vkList:
            self.normalizeError("TypeError", "'" & typeName(objectValue) &
                                "' object does not support slice assignment", location)
        let replacement = self.iterableItems(value, location)
        let length = objectValue.listValue.len
        let bounds = self.sliceBounds(length, sliceExpr.start, sliceExpr.stop,
                                      sliceExpr.step, location)
        let normalizedStart = if bounds.start < 0: bounds.start + length else: bounds.start
        let normalizedStop = if bounds.stop < 0: bounds.stop + length else: bounds.stop
        if bounds.step == 1:
            let fromIndex = clamp(normalizedStart, 0, length)
            let toIndex = clamp(normalizedStop, 0, length)
            if toIndex > fromIndex:
                for _ in fromIndex ..< toIndex:
                    objectValue.listValue.delete(fromIndex)
            for offset, item in replacement:
                objectValue.listValue.insert(item, fromIndex + offset)
        else:
            var indices: seq[int] = @[]
            var index = bounds.start
            if bounds.step > 0:
                while index < min(bounds.stop, length):
                    indices.add(index)
                    index += bounds.step
            else:
                while index > bounds.stop and index >= 0 and index < length:
                    indices.add(index)
                    index += bounds.step
            if replacement.len != indices.len:
                self.normalizeError("ValueError",
                    "attempt to assign sequence of size " & $replacement.len &
                    " to extended slice of size " & $indices.len, location)
            for offset, item in replacement:
                objectValue.listValue[indices[offset]] = item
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
        elif objectValue.kind == vkModule:
            objectValue.moduleValue.namespace[attributeExpr.attribute] = value
        elif objectValue.kind == vkDict:
            objectValue.dictValue[hashKey(stringValue(attributeExpr.attribute))] = value
            objectValue.dictData.originals[hashKey(stringValue(attributeExpr.attribute))] =
                stringValue(attributeExpr.attribute)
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
            if pattern.rest of RestTargetExpr:
                self.assignTarget(RestTargetExpr(pattern.rest).target, restValue,
                                  location)
            elif pattern.rest of TargetExpr:
                self.assignTarget(pattern.rest, restValue, location)
            else:
                self.setVariable(IdentifierExpr(pattern.rest).name, restValue)
    else:
        self.normalizeError("SyntaxError", "invalid assignment target", location)

method visitTargetExpr*(self: Interpreter, expr: TargetExpr): Value =
    self.normalizeError("SyntaxError", "assignment target is not an expression",
                        self.currentLocation(expr))

method visitRestTargetExpr*(self: Interpreter, expr: RestTargetExpr): Value =
    self.normalizeError("SyntaxError", "starred target is not an expression",
                        self.currentLocation(expr))

proc annotationMatches(self: Interpreter, value: Value, annotation: string): bool =
    for alternative in splitTypeUnion(annotation):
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

proc finishAssignment(self: Interpreter, expr: AssignmentExpr, value: Value,
                      location: SourceLocation): Value =
    if expr.typeName.len > 0 and not self.annotationMatches(value, expr.typeName):
        self.normalizeError("TypeError", "variable '" & expr.name & "' " &
            self.typeMismatchDetail(value, expr.typeName), location)
    if expr.target != nil and not (expr.target of IdentifierExpr):
        self.assignTarget(expr.target, value, location)
    else:
        let name = if expr.target != nil: IdentifierExpr(expr.target).name else: expr.name
        self.setVariable(name, value, expr.globalNames)
    value

method visitAssignmentExpr*(self: Interpreter, expr: AssignmentExpr): Value =
    let location = self.currentLocation(expr)
    if expr.operatorKind.kind != Assign and expr.operatorKind.kind != Eof:
        let operatorKind = binaryOperatorFor(expr.operatorKind.kind)
        let targetExpr = if expr.target != nil: expr.target
                         else: ExprDef(IdentifierExpr(name: expr.name))
        if targetExpr of IndexExpr:
            let indexExpr = IndexExpr(targetExpr)
            let objectValue = indexExpr.objectExpr.accept(self)
            let indexValue = indexExpr.index.accept(self)
            let current = self.evaluateIndex(indexExpr, objectValue, indexValue, location)
            let right = expr.value.accept(self)
            let computed = self.evalBinary(operatorKind, current, right, location)
            if expr.typeName.len > 0 and not self.annotationMatches(computed, expr.typeName):
                self.normalizeError("TypeError", "assignment " &
                    self.typeMismatchDetail(computed, expr.typeName), location)
            case objectValue.kind
            of vkList:
                if indexValue.kind != vkInt:
                    self.normalizeError("TypeError", "list indices must be integers, not " &
                                        typeName(indexValue), location)
                let position = normalizedIndex(indexValue.intValue,
                                               objectValue.listValue.len, "list")
                objectValue.listValue[position] = computed
            of vkDict:
                if not isHashable(indexValue):
                    self.normalizeError("TypeError", "unhashable type: '" &
                                        typeName(indexValue) & "'", location)
                let encoded = hashKey(indexValue)
                objectValue.dictValue[encoded] = computed
                objectValue.dictData.originals[encoded] = indexValue
            else:
                self.normalizeError("TypeError", "'" & typeName(objectValue) &
                                    "' object does not support item assignment", location)
            return computed
        if targetExpr of AttributeExpr:
            let attributeExpr = AttributeExpr(targetExpr)
            let objectValue = attributeExpr.objectExpr.accept(self)
            let current = self.getAttribute(objectValue, attributeExpr.attribute, location)
            let right = expr.value.accept(self)
            let computed = self.evalBinary(operatorKind, current, right, location)
            if expr.typeName.len > 0 and not self.annotationMatches(computed, expr.typeName):
                self.normalizeError("TypeError", "assignment " &
                    self.typeMismatchDetail(computed, expr.typeName), location)
            self.assignAttribute(objectValue, attributeExpr.attribute, computed, location)
            return computed
        let current = Expr(targetExpr).accept(self)
        let right = expr.value.accept(self)
        let computed = self.evalBinary(operatorKind, current, right, location)
        return self.finishAssignment(expr, computed, location)
    let result = expr.value.accept(self)
    self.finishAssignment(expr, result, location)

proc evalExprList(self: Interpreter, expressions: seq[Expr], index: int,
                  collected: seq[Value],
                  k: proc(items: seq[Value]): Value): Value =
    if index >= expressions.len:
        return k(collected)
    let value = expressions[index].accept(self)
    self.evalExprList(expressions, index + 1, collected & @[value], k)

proc evalCallArguments(self: Interpreter, callExpr: CallExpr, index: int,
                       arguments: seq[Value],
                       keywords: seq[tuple[name: string, value: Value]],
                       k: proc(arguments: seq[Value],
                               keywords: seq[tuple[name: string, value: Value]]): Value): Value =
    ## CPS version of call-argument evaluation: expands `*`/`**` in source
    ## order and reports duplicate keyword values.
    if index >= callExpr.argumentList.len:
        return k(arguments, keywords)
    let argument = callExpr.argumentList[index]
    case argument.kind
    of argPositional:
        return self.evalCps(GenState(nil), argument.value, proc(value: Value): Value =
            return self.evalCallArguments(callExpr, index + 1, arguments & @[value], keywords, k))
    of argKeyword:
        return self.evalCps(GenState(nil), argument.value, proc(value: Value): Value =
            for keyword in keywords:
                if keyword.name == argument.name:
                    self.normalizeError("TypeError", "multiple values for argument '" &
                                        argument.name & "'", self.currentLocation(callExpr))
            return self.evalCallArguments(callExpr, index + 1, arguments,
                                          keywords & @[(argument.name, value)], k))
    of argStar:
        return self.evalCps(GenState(nil), argument.value, proc(value: Value): Value =
            let items = self.iterableItems(value, self.currentLocation(callExpr))
            return self.evalCallArguments(callExpr, index + 1, arguments & items, keywords, k))
    of argStarStar:
        return self.evalCps(GenState(nil), argument.value, proc(value: Value): Value =
            if value.kind != vkDict:
                self.normalizeError("TypeError", "argument after ** must be a dict",
                                    self.currentLocation(callExpr))
            var nextKeywords = keywords
            for key, item in value.dictValue:
                let name = originalKey(key)
                for keyword in nextKeywords:
                    if keyword.name == name:
                        self.normalizeError("TypeError", "multiple values for argument '" &
                                            name & "'", self.currentLocation(callExpr))
                nextKeywords.add((name, item))
            return self.evalCallArguments(callExpr, index + 1, arguments, nextKeywords, k))

proc expandCallArguments(self: Interpreter, callArguments: seq[CallArgument],
                         arguments: var seq[Value],
                         keywords: var seq[tuple[name: string, value: Value]],
                         location: SourceLocation) =
    var seenKeywords = initTable[string, bool]()
    for keyword in keywords:
        seenKeywords[keyword.name] = true
    proc addKeywords(self: Interpreter, name: string, item: Value,
                     seenKeywords: var Table[string, bool],
                     keywords: var seq[tuple[name: string, value: Value]],
                     location: SourceLocation) =
        if seenKeywords.hasKey(name):
            self.normalizeError("TypeError", "multiple values for argument '" &
                                name & "'", location)
        seenKeywords[name] = true
        keywords.add((name, item))
    for argument in callArguments:
        case argument.kind
        of argPositional: arguments.add(argument.value.accept(self))
        of argKeyword:
            let value = argument.value.accept(self)
            addKeywords(self, argument.name, value, seenKeywords, keywords, location)
        of argStar:
            let items = self.iterableItems(argument.value.accept(self), location)
            for item in items:
                arguments.add(item)
        of argStarStar:
            let mapping = argument.value.accept(self)
            if mapping.kind != vkDict:
                self.normalizeError("TypeError", "argument after ** must be a dict", location)
            for key, item in mapping.dictValue:
                addKeywords(self, originalKey(key), item, seenKeywords, keywords, location)

proc performCall(self: Interpreter, expr: CallExpr, receiver: Value,
                 hasReceiver: bool, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]],
                 location: SourceLocation): Value =
    if hasReceiver:
        let attribute = AttributeExpr(expr.callee)
        if receiver.kind == vkGenerator:
            if keywords.len > 0:
                self.normalizeError("TypeError", attribute.attribute &
                                    "() does not accept keyword arguments", location)
            return self.callGeneratorMethod(receiver, attribute.attribute, arguments, location)
        if receiver.kind in {vkList, vkString, vkTuple, vkSet}:
            if keywords.len > 0:
                self.normalizeError("TypeError", attribute.attribute &
                                    "() does not accept keyword arguments", location)
            var receiverCopy = receiver
            try:
                return callMethod(receiverCopy, attribute.attribute, arguments)
            except ValueError as error:
                self.rethrow(error, self.currentLocation(attribute))
        if receiver.kind == vkDict and attribute.attribute in
                ["keys", "values", "items", "get", "setdefault", "update",
                 "pop", "clear", "copy"]:
            if keywords.len > 0:
                self.normalizeError("TypeError", attribute.attribute &
                                    "() does not accept keyword arguments", location)
            var receiverCopy = receiver
            try:
                return callMethod(receiverCopy, attribute.attribute, arguments)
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
    let callee = expr.callee.accept(self)
    try:
        return self.invoke(callee, arguments, keywords, location)
    except ValueError as error:
        self.rethrow(error, location)
    except Defect as defect:
        self.normalizeError("RuntimeError", defect.msg, location)
    noneValue()

method visitCallExpr*(self: Interpreter, expr: CallExpr): Value =
    let location = self.currentLocation(expr)
    var arguments: seq[Value] = @[]
    var keywords: seq[tuple[name: string, value: Value]] = @[]
    var callArguments = expr.argumentList
    if callArguments.len == 0:
        for argument in expr.arguments:
            callArguments.add(CallArgument(kind: argPositional, value: argument))
        for keyword in expr.keywordArguments:
            callArguments.add(CallArgument(kind: argKeyword, name: keyword.name,
                                           value: keyword.value))
    ## `super()` is the language's zero-argument super proxy expression; it
    ## must not dispatch as a call on the base class instance it produces.
    if expr.callee of IdentifierExpr and IdentifierExpr(expr.callee).name == "super":
        if callArguments.len != 0:
            self.normalizeError("TypeError", "super() does not accept arguments", location)
        return expr.callee.accept(self)
    if expr.callee of AttributeExpr:
        let attribute = AttributeExpr(expr.callee)
        let receiver = attribute.objectExpr.accept(self)
        self.expandCallArguments(callArguments, arguments, keywords, location)
        return self.performCall(expr, receiver, true, arguments, keywords, location)
    self.expandCallArguments(callArguments, arguments, keywords, location)
    self.performCall(expr, noneValue(), false, arguments, keywords, location)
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
    proc runExceptClauses(thrownValue: Value): bool =
        ## Tries the except clauses against `thrownValue`; raises/returns from
        ## a matching clause propagate to the caller (which captures them).
        for clause in expr.exceptClauses:
            if self.valueMatchesException(thrownValue, clause.exceptionName):
                let savedException = self.currentException
                self.currentException = thrownValue
                if clause.alias.len > 0:
                    self.environment.define(clause.alias, thrownValue)
                try:
                    resultValue = self.executeBlock(clause.body)
                finally:
                    self.currentException = savedException
                    if clause.alias.len > 0:
                        self.environment.values.del(clause.alias)
                return true
        false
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
                if not runExceptClauses(thrown.value):
                    pending = self.errorFromThrow(thrown)
            except ThrowSignal as forwarded:
                pending = self.errorFromThrow(forwarded)
            except ReturnSignal as returned:
                pending = returned
            except BreakSignal as stopped:
                pending = stopped
            except ContinueSignal as continued:
                pending = continued
            except ThmError as forwarded:
                pending = forwarded
        except ThmError as thrown:
            ## Runtime errors raised by built-ins and native callbacks are
            ## normalized ThmErrors; make them catchable like `raise`d
            ## exceptions so native errors reach calling Thm code.
            let thrownValue = self.exceptionValue(thrown.exceptionName, thrown.detail)
            try:
                if not runExceptClauses(thrownValue):
                    pending = thrown
            except ThrowSignal as forwarded:
                pending = self.errorFromThrow(forwarded)
            except ReturnSignal as returned:
                pending = returned
            except BreakSignal as stopped:
                pending = stopped
            except ContinueSignal as continued:
                pending = continued
            except ThmError as forwarded:
                pending = forwarded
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
    ## no runtime value of its own. The alias lives in the scope where it is
    ## declared, so a typedef in a module is visible to that module's
    ## functions (their closures capture the module environment) without
    ## leaking into other modules or the global scope.
    self.environment.define("__type__" & expr.name,
                            stringValue(expr.unionTypes.join(" | ")))
    noneValue()

method visitImportExpr*(self: Interpreter, expr: ImportExpr): Value =
    self.executeImport(expr, self.currentLocation(expr))

# ---- generators and comprehensions ------------------------------------------
#
# A generator function is detected at declaration time by scanning its body
# for `yield` / `yield from`. Calling it returns a `vkGenerator` value without
# running the body. Resuming runs the body through the CPS interpreter below:
# `yield` suspends by raising `YieldSignal` carrying the continuation of the
# rest of the body; `next()`/`send()` calls that continuation with the sent
# value. Nothing is collected eagerly.
proc containsYieldExpr(expr: Expr): bool

proc containsYieldList(statements: seq[Expr]): bool =
    for statement in statements:
        if containsYieldExpr(statement):
            return true

proc containsYieldExpr(expr: Expr): bool =
    if expr.isNil:
        return false
    case nodeKind(expr)
    of "YieldExpr": return true
    of "FunctionExpr", "ClassExpr":
        ## a nested function/class is a separate scope; its yields are its own
        return false
    of "BinaryExpr":
        let node = BinaryExpr(expr)
        return containsYieldExpr(node.left) or containsYieldExpr(node.right)
    of "UnaryExpr": return containsYieldExpr(UnaryExpr(expr).operand)
    of "CompareExpr":
        for operand in CompareExpr(expr).operands:
            if containsYieldExpr(operand): return true
        return false
    of "TernaryExpr":
        let node = TernaryExpr(expr)
        return containsYieldExpr(node.condition) or containsYieldExpr(node.thenExpr) or
               containsYieldExpr(node.elseExpr)
    of "AssignmentExpr":
        let node = AssignmentExpr(expr)
        return containsYieldExpr(node.value) or containsYieldExpr(node.target)
    of "CallExpr":
        let call = CallExpr(expr)
        if containsYieldExpr(call.callee): return true
        for argument in call.argumentList:
            if containsYieldExpr(argument.value): return true
        return false
    of "ListExpr": return containsYieldList(ListExpr(expr).elements)
    of "TupleExpr": return containsYieldList(TupleExpr(expr).elements)
    of "SetExpr": return containsYieldList(SetExpr(expr).elements)
    of "DictExpr":
        let node = DictExpr(expr)
        return containsYieldList(node.keys) or containsYieldList(node.values)
    of "FStringExpr": return containsYieldList(FStringExpr(expr).parts)
    of "IndexExpr":
        let node = IndexExpr(expr)
        return containsYieldExpr(node.objectExpr) or containsYieldExpr(node.index)
    of "SliceExpr":
        let node = SliceExpr(expr)
        return containsYieldExpr(node.objectExpr) or containsYieldExpr(node.start) or
               containsYieldExpr(node.stop) or containsYieldExpr(node.step)
    of "AttributeExpr": return containsYieldExpr(AttributeExpr(expr).objectExpr)
    of "BlockExpr": return containsYieldList(BlockExpr(expr).statements)
    of "IfExpr":
        let node = IfExpr(expr)
        if containsYieldExpr(node.condition) or containsYieldList(node.thenBranch):
            return true
        for branch in node.elifBranches:
            if containsYieldExpr(branch.condition) or containsYieldList(branch.body):
                return true
        return containsYieldList(node.elseBranch)
    of "WhileExpr":
        let node = WhileExpr(expr)
        return containsYieldExpr(node.condition) or containsYieldList(node.body) or
               containsYieldList(node.elseBody)
    of "ForExpr":
        let node = ForExpr(expr)
        return containsYieldExpr(node.iterable) or containsYieldExpr(node.targetExpr) or
               containsYieldList(node.body) or containsYieldList(node.elseBody)
    of "ReturnExpr":
        let node = ReturnExpr(expr)
        return node.value != nil and containsYieldExpr(node.value)
    of "RaiseExpr":
        let node = RaiseExpr(expr)
        return node.argument != nil and containsYieldExpr(node.argument)
    of "TryExpr":
        let node = TryExpr(expr)
        if containsYieldList(node.tryBody) or containsYieldList(node.elseBody) or
           containsYieldList(node.finallyBody):
            return true
        for clause in node.exceptClauses:
            if containsYieldList(clause.body): return true
        return false
    of "SwitchExpr":
        let node = SwitchExpr(expr)
        if containsYieldExpr(node.controllingExpr): return true
        for clause in node.clauses:
            if clause.caseValue != nil and containsYieldExpr(clause.caseValue):
                return true
            if containsYieldList(clause.body): return true
        return false
    of "ComprehensionExpr":
        let node = ComprehensionExpr(expr)
        if containsYieldExpr(node.elementExpr) or containsYieldExpr(node.valueExpr):
            return true
        for clause in node.clauses:
            if containsYieldExpr(clause.iterable) or containsYieldExpr(clause.condition):
                return true
        return false
    else: return false

proc bodyContainsYield(body: seq[Expr]): bool = containsYieldList(body)

proc functionBody(function: FunctionObj): seq[Expr] =
    for statement in function.body:
        let expression = Expr(statement)
        if not expression.isNil:
            result.add(expression)

proc newGenerator*(self: Interpreter, function: FunctionObj,
                   environment: Environment): Value =
    let state = GenState(function: function, body: functionBody(function),
                         environment: environment, returnValue: noneValue())
    generatorValue(GeneratorObj(state: cast[RootRef](state), name: function.name,
                                owner: RootRef(self)))

# ---- statements in CPS -------------------------------------------------------

proc execBlockCps(self: Interpreter, state: GenState, statements: seq[Expr],
                  start: int, k: GeneratorCont): Value =
    if start >= statements.len:
        return k(noneValue())
    let statement = statements[start]
    self.execStmtCps(state, statement, proc(v: Value): Value =
        self.execBlockCps(state, statements, start + 1, k))

proc execWhileCps(self: Interpreter, state: GenState, node: WhileExpr,
                  k: GeneratorCont): Value =
    var step: GeneratorCont
    step = proc(_: Value): Value =
        if not truthy(node.condition.accept(self)):
            if node.elseBody.len > 0:
                return self.execBlockCps(state, node.elseBody, 0, k)
            return k(noneValue())
        try:
            return self.execBlockCps(state, node.body, 0, step)
        except ContinueSignal:
            return step(noneValue())
        except BreakSignal:
            return k(noneValue())
    step(noneValue())

proc execForCps(self: Interpreter, state: GenState, node: ForExpr,
                k: GeneratorCont): Value =
    let iterable = node.iterable.accept(self)
    if iterable.kind == vkGenerator:
        var step: GeneratorCont
        step = proc(_: Value): Value =
            let produced = self.nextGenerator(iterable, noneValue())
            if not produced.hasValue:
                if node.elseBody.len > 0:
                    return self.execBlockCps(state, node.elseBody, 0, k)
                return k(noneValue())
            let item = produced.value
            if node.targetExpr != nil:
                self.assignTarget(node.targetExpr, item, self.currentLocation(node))
            else:
                state.environment.define(node.target, item)
            try:
                return self.execBlockCps(state, node.body, 0, step)
            except ContinueSignal:
                return step(noneValue())
            except BreakSignal:
                return k(noneValue())
        return step(noneValue())
    let items = self.iterableItems(iterable, self.currentLocation(node))
    var index = 0
    var step: GeneratorCont
    step = proc(_: Value): Value =
        if index >= items.len:
            if node.elseBody.len > 0:
                return self.execBlockCps(state, node.elseBody, 0, k)
            return k(noneValue())
        let item = items[index]
        inc index
        if node.targetExpr != nil:
            self.assignTarget(node.targetExpr, item, self.currentLocation(node))
        else:
            state.environment.define(node.target, item)
        try:
            return self.execBlockCps(state, node.body, 0, step)
        except ContinueSignal:
            return step(noneValue())
        except BreakSignal:
            return k(noneValue())
    step(noneValue())


proc execTryCps(self: Interpreter, state: GenState, node: TryExpr,
                k: GeneratorCont): Value =
    let handlerIndex = state.handlers.len
    let handler = TryHandler(clauses: node.exceptClauses,
                             finallyBody: node.finallyBody, continuation: k)
    let bodyDone: GeneratorCont = proc(v: Value): Value =
        ## normal completion: run else then finally, then continue after try
        if state.handlers.len > handlerIndex:
            state.handlers.setLen(handlerIndex)
        var resultValue = v
        if node.elseBody.len > 0:
            resultValue = self.execBlockCps(state, node.elseBody, 0,
                                            proc(_: Value): Value = resultValue)
        if node.finallyBody.len > 0:
            return self.execBlockCps(state, node.finallyBody, 0, k)
        k(resultValue)
    state.handlers.add(handler)
    try:
        return self.execBlockCps(state, node.tryBody, 0, bodyDone)
    except ThrowSignal as thrown:
        if state.handlers.len <= handlerIndex:
            raise thrown
        state.handlers.setLen(handlerIndex)
        for clauseValue in node.exceptClauses:
            let clause = clauseValue
            if self.valueMatchesException(thrown.value, clause.exceptionName):
                if clause.alias.len > 0:
                    state.environment.define(clause.alias, thrown.value)
                let alias = clause.alias
                let afterClause: GeneratorCont = proc(v: Value): Value =
                    if alias.len > 0:
                        state.environment.values.del(alias)
                    if node.finallyBody.len > 0:
                        return self.execBlockCps(state, node.finallyBody, 0, k)
                    k(v)
                return self.execBlockCps(state, clause.body, 0, afterClause)
        if node.finallyBody.len > 0:
            discard self.execBlockCps(state, node.finallyBody, 0,
                                      proc(_: Value): Value = noneValue())
        raise thrown
    except BreakSignal, ContinueSignal, ReturnSignal:
        if state.handlers.len > handlerIndex:
            state.handlers.setLen(handlerIndex)
        if node.finallyBody.len > 0:
            discard self.execBlockCps(state, node.finallyBody, 0,
                                      proc(_: Value): Value = noneValue())
        raise

proc handleResumeThrow(self: Interpreter, state: GenState,
                       thrown: ThrowSignal): Value =
    ## An exception escaped from a *resumed* continuation (after a yield).
    ## Give the innermost pending `try` a chance to handle it; if none does,
    ## re-raise so the generator finishes with that exception.
    while state.handlers.len > 0:
        let handler = state.handlers.pop()
        for clauseValue in handler.clauses:
            let clause = clauseValue
            if self.valueMatchesException(thrown.value, clause.exceptionName):
                if clause.alias.len > 0:
                    state.environment.define(clause.alias, thrown.value)
                let alias = clause.alias
                let afterClause: GeneratorCont = proc(v: Value): Value =
                    if alias.len > 0:
                        state.environment.values.del(alias)
                    if handler.finallyBody.len > 0:
                        return self.execBlockCps(state, handler.finallyBody, 0,
                                                 handler.continuation)
                    handler.continuation(v)
                return self.execBlockCps(state, clause.body, 0, afterClause)
        if handler.finallyBody.len > 0:
            discard self.execBlockCps(state, handler.finallyBody, 0,
                                      proc(_: Value): Value = noneValue())
    raise thrown

proc execStmtCps(self: Interpreter, state: GenState, stmt: Expr,
                 k: GeneratorCont): Value =
    case nodeKind(stmt)
    of "ReturnExpr":
        let node = ReturnExpr(stmt)
        if node.value == nil:
            raise ReturnSignal(value: noneValue())
        return self.evalCps(state, node.value, proc(v: Value): Value =
            raise ReturnSignal(value: v))
    of "BreakExpr":
        raise BreakSignal()
    of "ContinueExpr":
        raise ContinueSignal()
    of "IfExpr":
        let node = IfExpr(stmt)
        return self.evalCps(state, node.condition, proc(conditionValue: Value): Value =
            if truthy(conditionValue):
                return self.execBlockCps(state, node.thenBranch, 0, k)
            for branch in node.elifBranches:
                if truthy(branch.condition.accept(self)):
                    return self.execBlockCps(state, branch.body, 0, k)
            if node.elseBranch.len > 0:
                return self.execBlockCps(state, node.elseBranch, 0, k)
            k(noneValue()))
    of "WhileExpr":
        return self.execWhileCps(state, WhileExpr(stmt), k)
    of "ForExpr":
        return self.execForCps(state, ForExpr(stmt), k)
    of "TryExpr":
        return self.execTryCps(state, TryExpr(stmt), k)
    of "SwitchExpr":
        let node = SwitchExpr(stmt)
        return self.evalCps(state, node.controllingExpr, proc(switchValue: Value): Value =
            var startIndex = -1
            var defaultIndex = -1
            for index, clause in node.clauses:
                if clause.isDefault:
                    defaultIndex = index
                elif startIndex < 0:
                    let caseValue = clause.caseValue.accept(self)
                    if self.evaluateComparison(TokenKind.EqEq, switchValue, caseValue,
                                               self.currentLocation(clause.caseValue)):
                        startIndex = index
            if startIndex < 0:
                startIndex = defaultIndex
            if startIndex < 0:
                return k(noneValue())
            var runClauses: proc(index: int): Value {.closure.}
            runClauses = proc(index: int): Value =
                if index >= node.clauses.len:
                    return k(noneValue())
                try:
                    return self.execBlockCps(state, node.clauses[index].body, 0,
                        proc(_: Value): Value = runClauses(index + 1))
                except BreakSignal:
                    return k(noneValue())
            runClauses(startIndex))
    of "GlobalExpr":
        for name in GlobalExpr(stmt).names:
            state.environment.declareGlobal(name)
        return k(noneValue())
    of "NonlocalExpr":
        for name in NonlocalExpr(stmt).names:
            state.environment.declareNonlocal(name)
        return k(noneValue())
    of "PassExpr":
        return k(noneValue())
    else:
        return self.evalCps(state, stmt, k)

# ---- expressions in CPS ------------------------------------------------------

proc yieldFromCps(self: Interpreter, state: GenState, iterableValue: Value,
                  k: GeneratorCont): Value =
    if iterableValue.kind == vkGenerator:
        proc pump(sent: Value): Value =
            let produced = self.nextGenerator(iterableValue, sent)
            if not produced.hasValue:
                let subState = cast[GenState](iterableValue.generatorValue.state)
                return k(subState.returnValue)
            raise YieldSignal(yielded: produced.value, cont: pump)
        return pump(noneValue())
    let items = self.iterableItems(iterableValue, self.currentLocation(nil))
    proc step(index: int): Value =
        if index >= items.len:
            return k(noneValue())
        raise YieldSignal(yielded: items[index],
                          cont: proc(nextSent: Value): Value = step(index + 1))
    step(0)

proc evalCps(self: Interpreter, state: GenState, expr: Expr,
             k: GeneratorCont): Value =
    if expr.isNil:
        return k(noneValue())
    if not containsYieldExpr(expr):
        return k(expr.accept(self))
    case nodeKind(expr)
    of "YieldExpr":
        let node = YieldExpr(expr)
        if node.value == nil:
            raise YieldSignal(yielded: noneValue(), cont: k)
        return self.evalCps(state, node.value, proc(yieldedValue: Value): Value =
            if node.isFrom:
                self.yieldFromCps(state, yieldedValue, k)
            else:
                raise YieldSignal(yielded: yieldedValue, cont: k))
    of "AssignmentExpr":
        let node = AssignmentExpr(expr)
        let location = self.currentLocation(node)
        if node.operatorKind.kind != Assign and node.operatorKind.kind != Eof:
            let operatorKind = binaryOperatorFor(node.operatorKind.kind)
            let targetExpr = if node.target != nil: node.target
                             else: ExprDef(IdentifierExpr(name: node.name))
            let current = Expr(targetExpr).accept(self)
            return self.evalCps(state, node.value, proc(right: Value): Value =
                let computed = self.evalBinary(operatorKind, current, right, location)
                k(self.finishAssignment(node, computed, location)))
        return self.evalCps(state, node.value, proc(value: Value): Value =
            k(self.finishAssignment(node, value, location)))
    of "BinaryExpr":
        let node = BinaryExpr(expr)
        return self.evalCps(state, node.left, proc(left: Value): Value =
            self.evalCps(state, node.right, proc(right: Value): Value =
                k(self.evalBinary(node.opr.kind, left, right,
                                  self.currentLocation(node)))))
    of "UnaryExpr":
        let node = UnaryExpr(expr)
        return self.evalCps(state, node.operand, proc(operand: Value): Value =
            k(self.evalUnary(node.opr.kind, operand, self.currentLocation(node))))
    of "CompareExpr":
        let node = CompareExpr(expr)
        proc compareAt(index: int, left: Value): Value =
            let right = node.operands[index + 1].accept(self)
            let ok = self.evaluateComparison(node.operators[index].kind, left, right,
                                             self.currentLocation(node))
            if not ok:
                return k(boolValue(false))
            if index + 1 == node.operators.len:
                return k(boolValue(true))
            compareAt(index + 1, right)
        return self.evalCps(state, node.operands[0], proc(first: Value): Value =
            compareAt(0, first))
    of "TernaryExpr":
        let node = TernaryExpr(expr)
        return self.evalCps(state, node.condition, proc(conditionValue: Value): Value =
            if truthy(conditionValue):
                self.evalCps(state, node.thenExpr, k)
            else:
                self.evalCps(state, node.elseExpr, k))
    of "CallExpr":
        let node = CallExpr(expr)
        let location = self.currentLocation(node)
        if node.callee of AttributeExpr:
            let attribute = AttributeExpr(node.callee)
            return self.evalCps(state, attribute.objectExpr, proc(receiver: Value): Value =
                self.evalCallArguments(node, 0, @[], @[],
                    proc(arguments: seq[Value],
                         keywords: seq[tuple[name: string, value: Value]]): Value =
                        k(self.performCall(node, receiver, true, arguments, keywords, location))))
        return self.evalCps(state, node.callee, proc(callee: Value): Value =
            self.evalCallArguments(node, 0, @[], @[],
                proc(arguments: seq[Value],
                     keywords: seq[tuple[name: string, value: Value]]): Value =
                    k(self.performCall(node, noneValue(), false, arguments, keywords, location))))
    of "ListExpr":
        return self.evalExprList(ListExpr(expr).elements, 0, @[],
            proc(items: seq[Value]): Value = k(listValue(items)))
    of "TupleExpr":
        return self.evalExprList(TupleExpr(expr).elements, 0, @[],
            proc(items: seq[Value]): Value = k(tupleValue(items)))
    of "SetExpr":
        return self.evalExprList(SetExpr(expr).elements, 0, @[],
            proc(items: seq[Value]): Value = k(setValue(uniqueValues(items))))
    of "DictExpr":
        let node = DictExpr(expr)
        proc entriesAt(index: int, keys: seq[Value], values: seq[Value]): Value =
            if index >= node.keys.len:
                var table = initOrderedTable[string, Value]()
                var originals = initTable[string, Value]()
                for position, key in keys:
                    if not isHashable(key):
                        self.normalizeError("TypeError", "unhashable type: '" &
                                            typeName(key) & "'",
                                            self.currentLocation(node.keys[position]))
                    let encoded = hashKey(key)
                    table[encoded] = values[position]
                    originals[encoded] = key
                var dictionary = dictValue(table)
                dictionary.dictData.originals = originals
                return k(dictionary)
            return self.evalCps(state, node.keys[index], proc(key: Value): Value =
                self.evalCps(state, node.values[index], proc(value: Value): Value =
                    entriesAt(index + 1, keys & @[key], values & @[value])))
        return entriesAt(0, @[], @[])
    of "FStringExpr":
        return self.evalExprList(FStringExpr(expr).parts, 0, @[],
            proc(items: seq[Value]): Value =
                var text = ""
                for item in items:
                    text.add(valueToString(item))
                k(stringValue(text)))
    of "IndexExpr":
        let node = IndexExpr(expr)
        return self.evalCps(state, node.objectExpr, proc(objectValue: Value): Value =
            self.evalCps(state, node.index, proc(indexValue: Value): Value =
                k(self.evaluateIndex(node, objectValue, indexValue,
                                     self.currentLocation(node)))))
    of "SliceExpr":
        let node = SliceExpr(expr)
        return self.evalCps(state, node.objectExpr, proc(objectValue: Value): Value =
            k(self.evaluateSlice(node, objectValue, self.currentLocation(node))))
    of "AttributeExpr":
        let node = AttributeExpr(expr)
        return self.evalCps(state, node.objectExpr, proc(objectValue: Value): Value =
            k(self.getAttribute(objectValue, node.attribute, self.currentLocation(node))))
    of "BlockExpr":
        return self.execBlockCps(state, BlockExpr(expr).statements, 0, k)
    of "AwaitExpr":
        return self.evalCps(state, AwaitExpr(expr).value, k)
    of "RaiseExpr":
        let node = RaiseExpr(expr)
        if node.argument == nil:
            return k(expr.accept(self))
        return self.evalCps(state, node.argument, proc(argumentValue: Value): Value =
            raise ThrowSignal(value: argumentValue, location: self.currentLocation(node)))
    else:
        return k(expr.accept(self))

# ---- generator driver --------------------------------------------------------

proc finishGenerator(gen: GeneratorObj, state: GenState, returnValue: Value) =
    gen.exhausted = true
    state.finished = true
    state.returnValue = returnValue

proc nextGenerator*(self: Interpreter, generator: Value,
                    sent: Value): tuple[hasValue: bool, value: Value] =
    ## Resumes `generator` with `sent` (the value of the suspended `yield`
    ## expression) and returns the next yielded value, or `hasValue = false`
    ## once the generator is exhausted.
    if generator.kind != vkGenerator:
        self.normalizeError("TypeError", "'" & typeName(generator) &
                            "' object is not a generator", self.currentLocation(nil))
    let gen = generator.generatorValue
    if gen.owner != nil and gen.owner != RootRef(self):
        let owner = cast[Interpreter](gen.owner)
        if owner.isShutdown:
            self.normalizeError("RuntimeError",
                "generator's interpreter has been shut down", self.currentLocation(nil))
        return owner.nextGenerator(generator, sent)
    if self.isShutdown:
        self.normalizeError("RuntimeError", "interpreter has been shut down",
                            self.currentLocation(nil))
    let state = cast[GenState](gen.state)
    if gen.exhausted or state.finished:
        return (false, noneValue())
    if state.running:
        self.normalizeError("ValueError", "generator already executing",
                            self.currentLocation(nil))
    if self.callDepth >= MaxCallDepth:
        self.normalizeError("RecursionError", "maximum recursion depth exceeded",
                            self.currentLocation(nil))
    state.running = true
    let savedEnvironment = self.environment
    let savedFunction = self.currentFunction
    let savedClass = self.currentClass
    let savedCallDepth = self.callDepth
    let savedFrames = self.frames.len
    self.environment = state.environment
    self.currentFunction = state.function
    self.currentClass = noneValue()
    if state.function.isMethod and state.function.ownerClass.kind == vkClass:
        self.currentClass = state.function.ownerClass
    if self.frames.len == 0 or self.frames[^1].inBlock != "<" & state.function.name & ">":
        self.frames.add(self.frameFor("<" & state.function.name & ">",
                                      state.function.source))
    inc self.callDepth
    var produced: tuple[hasValue: bool, value: Value] = (false, noneValue())
    var pendingError: ref CatchableError = nil
    try:
        try:
            if not state.started:
                state.started = true
                ## the first resume starts at the first statement; a value sent
                ## before the first yield is ignored
                state.cont = proc(_: Value): Value = noneValue()
                let initial: GeneratorCont = proc(_: Value): Value =
                    self.execBlockCps(state, state.body, 0,
                        proc(v: Value): Value = v)
                discard initial(noneValue())
            else:
                discard state.cont(sent)
        except YieldSignal as yielded:
            produced = (true, yielded.yielded)
            state.cont = yielded.cont
        except ReturnSignal as returned:
            finishGenerator(gen, state, returned.value)
        except ThrowSignal as thrown:
            pendingError = self.errorFromThrow(thrown)
        except ThmError as thrown:
            pendingError = thrown
        except Defect as defect:
            let wrapped = newThmError("RuntimeError", defect.msg, state.function.source)
            self.attachTrace(wrapped)
            pendingError = wrapped
    finally:
        self.callDepth = savedCallDepth
        if self.frames.len > savedFrames:
            self.frames.setLen(savedFrames)
        self.environment = savedEnvironment
        self.currentFunction = savedFunction
        self.currentClass = savedClass
        state.running = false
    if pendingError != nil:
        if state.handlers.len > 0:
            try:
                try:
                    discard self.handleResumeThrow(state, ThrowSignal(pendingError))
                except YieldSignal as yielded:
                    produced = (true, yielded.yielded)
                    state.cont = yielded.cont
                except ReturnSignal as returned:
                    finishGenerator(gen, state, returned.value)
                except ThrowSignal as again:
                    finishGenerator(gen, state, noneValue())
                    raise again
                except CatchableError as again:
                    finishGenerator(gen, state, noneValue())
                    raise again
                return produced
            except CatchableError:
                raise
        finishGenerator(gen, state, noneValue())
        raise pendingError
    produced

proc callGeneratorMethod(self: Interpreter, receiver: Value, name: string,
                         arguments: seq[Value], location: SourceLocation): Value =
    let gen = receiver.generatorValue
    let state = cast[GenState](gen.state)
    case name
    of "next", "__next__":
        if arguments.len != 0:
            self.normalizeError("TypeError", name & "() takes no arguments", location)
        let produced = self.nextGenerator(receiver, noneValue())
        if not produced.hasValue:
            self.normalizeError("StopIteration", "", location)
        return produced.value
    of "send":
        if arguments.len != 1:
            self.normalizeError("TypeError", "send() takes exactly one argument", location)
        if not state.started:
            if arguments[0].kind != vkNone:
                self.normalizeError("TypeError",
                                    "can't send non-None value to a just-started generator",
                                    location)
            let produced = self.nextGenerator(receiver, noneValue())
            if not produced.hasValue:
                self.normalizeError("StopIteration", "", location)
            return produced.value
        let produced = self.nextGenerator(receiver, arguments[0])
        if not produced.hasValue:
            self.normalizeError("StopIteration", "", location)
        return produced.value
    of "close":
        if arguments.len != 0:
            self.normalizeError("TypeError", "close() takes no arguments", location)
        if not gen.exhausted:
            gen.exhausted = true
            state.finished = true
            while state.handlers.len > 0:
                let handler = state.handlers.pop()
                if handler.finallyBody.len > 0:
                    let savedEnvironment = self.environment
                    self.environment = state.environment
                    try:
                        discard self.execBlockCps(state, handler.finallyBody, 0,
                                                  proc(_: Value): Value = noneValue())
                    except YieldSignal:
                        # A generator that yields while being closed violates
                        # the close protocol (Python raises RuntimeError).
                        self.normalizeError("RuntimeError",
                                            "generator ignored GeneratorExit", location)
                    finally:
                        self.environment = savedEnvironment
        return noneValue()
    of "__iter__":
        return receiver
    else:
        self.normalizeError("AttributeError", "'generator' object has no attribute '" &
                            name & "'", location)

# ---- comprehensions ----------------------------------------------------------

proc runComprehensionClauses(self: Interpreter, comprehension: ComprehensionExpr,
                             clauseIndex: int, environment: Environment,
                             emit: proc(): Value): Value =
    ## Evaluates the clauses left to right, defining each target in the
    ## comprehension's own scope (never leaking into the enclosing one).
    if clauseIndex >= comprehension.clauses.len:
        return emit()
    let clause = comprehension.clauses[clauseIndex]
    if clause.condition != nil:
        let saved = self.environment
        self.environment = environment
        try:
            if not truthy(clause.condition.accept(self)):
                return noneValue()
        finally:
            self.environment = saved
        return self.runComprehensionClauses(comprehension, clauseIndex + 1,
                                            environment, emit)
    let saved = self.environment
    self.environment = environment
    var items: seq[Value]
    try:
        let iterableValue = clause.iterable.accept(self)
        items = self.iterableItems(iterableValue, self.currentLocation(clause.iterable))
    finally:
        self.environment = saved
    for item in items:
        if clause.targetExpr != nil:
            self.assignTarget(clause.targetExpr, item, self.currentLocation(clause.iterable))
        else:
            environment.define(clause.target, item)
        discard self.runComprehensionClauses(comprehension, clauseIndex + 1,
                                             environment, emit)
    noneValue()

proc evaluateComprehension(self: Interpreter, expr: ComprehensionExpr): Value =
    let saved = self.environment
    let comprehensionEnvironment = newEnvironment(saved)
    self.environment = comprehensionEnvironment
    try:
        case expr.kind
        of ckList:
            var items: seq[Value] = @[]
            discard self.runComprehensionClauses(expr, 0, comprehensionEnvironment,
                proc(): Value =
                    items.add(expr.elementExpr.accept(self))
                    noneValue())
            return listValue(items)
        of ckSet:
            var items: seq[Value] = @[]
            discard self.runComprehensionClauses(expr, 0, comprehensionEnvironment,
                proc(): Value =
                    items.add(expr.elementExpr.accept(self))
                    noneValue())
            return setValue(uniqueValues(items))
        of ckDict:
            var keys: seq[Value] = @[]
            var values: seq[Value] = @[]
            discard self.runComprehensionClauses(expr, 0, comprehensionEnvironment,
                proc(): Value =
                    keys.add(expr.elementExpr.accept(self))
                    values.add(expr.valueExpr.accept(self))
                    noneValue())
            var table = initOrderedTable[string, Value]()
            var originals = initTable[string, Value]()
            for position, key in keys:
                if not isHashable(key):
                    self.normalizeError("TypeError", "unhashable type: '" &
                                        typeName(key) & "'",
                                        self.currentLocation(expr))
                let encoded = hashKey(key)
                table[encoded] = values[position]
                originals[encoded] = key
            var dictionary = dictValue(table)
            dictionary.dictData.originals = originals
            return dictionary
        of ckGenerator:
            ## generator expression: build a generator function whose body is
            ## the nested `for`/`if` clauses with `yield <element>` at the
            ## innermost level. Nothing is evaluated until `next()` is called.
            var body: seq[Expr] = @[Expr(YieldExpr(value: expr.elementExpr))]
            for index in countdown(expr.clauses.len - 1, 0):
                let clause = expr.clauses[index]
                if clause.condition != nil:
                    body = @[Expr(IfExpr(condition: clause.condition,
                                         thenBranch: body))]
                else:
                    body = @[Expr(ForExpr(target: clause.target,
                                          targetExpr: clause.targetExpr,
                                          iterable: clause.iterable,
                                          body: body))]
            var bodyDefs: seq[ExprDef] = @[]
            for statement in body:
                bodyDefs.add(ExprDef(statement))
            let generatorFunction = FunctionObj(name: "<genexpr>", body: bodyDefs,
                                                isGenerator: true)
            let state = GenState(function: generatorFunction, body: body,
                                 environment: comprehensionEnvironment,
                                 returnValue: noneValue())
            let gen = GeneratorObj(state: cast[RootRef](state), name: "<genexpr>",
                                   owner: RootRef(self))
            return generatorValue(gen)
    finally:
        self.environment = saved

method visitComprehensionExpr*(self: Interpreter, expr: ComprehensionExpr): Value =
    self.evaluateComprehension(expr)

method visitYieldExpr*(self: Interpreter, expr: YieldExpr): Value =
    self.normalizeError("SyntaxError", "'yield' outside function",
                        self.currentLocation(expr))

# ---- entry points -----------------------------------------------------------

proc evaluate*(self: Interpreter, expr: Expr): Value =
    if expr.isNil:
        raise newException(ValueError, "Cannot evaluate nil expression")
    expr.accept(self)

proc executeSource*(self: Interpreter, statements: seq[Expr], source: string): seq[Value] =
    if self.isShutdown:
        self.normalizeError("RuntimeError", "interpreter has been shut down",
                            self.currentLocation(nil))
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
            if found.kind == vkNative and found.nativeValue.isMethod and
                    not found.nativeValue.isStatic:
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
        if found.kind == vkNative and found.nativeValue.isMethod and
                not found.nativeValue.isStatic:
            if found.nativeValue.isClassMethod:
                return boundValue(BoundMethodObj(function: found,
                        receiver: instance.klass))
            return boundValue(BoundMethodObj(function: found,
                    receiver: objectValue))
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
        if found.kind == vkNative and found.nativeValue.isMethod:
            if found.nativeValue.isStatic:
                return found
            if found.nativeValue.isClassMethod:
                return boundValue(BoundMethodObj(function: found,
                        receiver: objectValue))
            ## instance method reached through the class: no receiver bound
            return found
        if found.kind == vkFunction:
            return staticMethod(found)
        return found
    of vkDict:
        ## Built-in dict methods take precedence over same-named user keys.
        if attribute in ["keys", "values", "items", "get", "setdefault",
                         "update", "pop", "clear", "copy"]:
            let receiver = objectValue
            return nativeValue(NativeObj(name: "dict." & attribute,
                fn: proc(interpreter: RootRef, arguments: seq[Value],
                         keywords: seq[tuple[name: string, value: Value]]): Value =
                    if keywords.len > 0:
                        raise newException(ValueError, attribute &
                            "() does not accept keyword arguments")
                    var receiverCopy = receiver
                    callMethod(receiverCopy, attribute, arguments)))
        ## Other names fall back to string dictionary keys.
        let found = dictLookup(objectValue, stringValue(attribute))
        if found.found:
            return found.value
        self.normalizeError("AttributeError", "dictionary has no key '" &
                            attribute & "'", location)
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
        if splitFile(self.filePath).name != "__init__" and
                not fileExists(directory / "__init__.thm"):
            self.normalizeError("ImportError", "relative import outside a package",
                                location)
        for ignored in 1 ..< relativeLevel:
            directory = parentDir(directory)
            if not fileExists(directory / "__init__.thm"):
                self.normalizeError("ImportError", "relative import goes beyond the top-level package",
                                    location)
        return self.loader.resolveRelative(name, directory)
    self.loader.resolve(name, currentDirectory)

proc loadModule(self: Interpreter, path: string, moduleName: string,
                location: SourceLocation): Value =
    if path in self.loading:
        self.normalizeError("ImportError", "circular import of module '" & moduleName & "'",
                            location)
    if path in self.modules:
        return self.modules[path]
    if path.len == 0:
        self.normalizeError("ImportError", "cannot resolve module '" & moduleName & "'", location)
    let native = isNativeLibrary(path)
    var builder: ThmModuleBuilder = nil
    var source: string
    if native:
        if not self.allowNative and not self.loader.allowsNativePath(path):
            self.normalizeError("ImportError", "native module '" & moduleName &
                "' requires --allow-native", location)
        let globals = self.globals
        let lookup = proc(name: string): Value =
            let found = globals.lookup(name)
            if found.found: found.value else: noneValue()
        try:
            builder = self.withExceptionLookup(proc(): ThmModuleBuilder =
                loadNativeModule(path, moduleName, lookup))
        except CatchableError as error:
            self.normalizeError("ImportError", "cannot load module '" & moduleName &
                                "': " & error.msg, location)
        source = builder.sources.join("\n")

    elif not dirExists(path):

        try:
            source = readFile(path)
        except CatchableError as error:
            self.normalizeError("ImportError", "cannot load module '" & moduleName &
                                "': " & error.msg, location)
    var programs: Programs
    if source.len > 0:
        var lexer = newLexer(source, path)
        var parser = newParser(lexer.tokenize(), path)
        programs = parser.parse()
        semantic.validate(programs, path, source)
    let savedEnvironment = self.environment
    let savedFile = self.filePath
    let moduleEnvironment = newEnvironment(self.globals)
    var module = ModuleObj(name: moduleName, path: path,
                           namespace: initTable[string, Value]())
    let moduleValue = moduleValue(module)
    self.loading.add(path)
    self.environment = moduleEnvironment
    self.filePath = path
    try:
        if builder != nil:
            for name, value in builder.exports:
                moduleEnvironment.define(name, value)
            for name, typeExpression in builder.typeAliases:
                moduleEnvironment.define("__type__" & name,
                                         stringValue(typeExpression))
        if source.len > 0:
            discard self.executeSource(programs.statements, source)
        self.modules[path] = moduleValue
    except CatchableError as error:
        self.modules.del(path)
        raise error
    finally:
        if self.loading.len > 0 and self.loading[^1] == path:
            self.loading.setLen(self.loading.len - 1)
        self.environment = savedEnvironment
        self.filePath = savedFile
    for name, value in moduleEnvironment.values:
        if not name.startsWith("_"):
            module.namespace[name] = value
    if builder != nil:
        ## Native exports are always part of the namespace even if the module
        ## also returned Thm source (e.g. wrappers defined in Thm).
        for name, value in builder.exports:
            module.namespace[name] = value
    moduleValue

proc executeImport(self: Interpreter, expr: ImportExpr,
                   location: SourceLocation): Value =
    if expr.isFrom:
        let isBuiltin = expr.level == 0 and
                        expr.moduleName in self.builtinModules
        let path = if isBuiltin: ""
                   else: self.resolveModulePath(expr.moduleName, expr.level, location)
        var module: Value
        if isBuiltin:
            module = self.builtinModules[expr.moduleName]
        elif expr.moduleName.len == 0 and path.len > 0 and
                absolutePath(self.filePath) == path and
                splitFile(self.filePath).name == "__init__":
            ## `from . import name` inside a package initializer refers to the
            ## package currently being initialized. Re-entering loadModule()
            ## here would incorrectly report a circular import of itself.
            var namespace = initTable[string, Value]()
            for name, value in self.environment.values:
                if not name.startsWith("_"):
                    namespace[name] = value
            module = moduleValue(ModuleObj(name: expr.moduleName,
                path: path, namespace: namespace))
        else:
            module = self.loadModule(path, expr.moduleName, location)
        for index, name in expr.names:
            if name == "*":
                for key, value in module.moduleValue.namespace:
                    self.environment.define(key, value)
                continue
            let alias =
                if index < expr.aliases.len and expr.aliases[index].len >
                        0: expr.aliases[index]
                else: name
            if name in module.moduleValue.namespace:
                self.environment.define(alias, module.moduleValue.namespace[name])
                continue
            ## not a name defined by the module: try a submodule of the package
            ## (`from pkg import mod` -> `pkg.mod`, `pkg/__init__.thm` or
            ## `pkg/mod.thm`)
            let subName =
                if expr.moduleName.len > 0: expr.moduleName & "." & name
                else: name
            if expr.level == 0 and subName in self.builtinModules:
                let subModule = self.builtinModules[subName]
                self.environment.define(alias, subModule)
                module.moduleValue.namespace[name] = subModule
                continue
            let subPath = self.resolveModulePath(subName, expr.level, location)
            if subPath.len > 0:
                let subModule = self.loadModule(subPath, subName, location)
                self.environment.define(alias, subModule)
                module.moduleValue.namespace[name] = subModule
                continue
            self.normalizeError("ImportError", "cannot import name '" & name &
                                "' from '" & expr.moduleName & "'", location)
        return noneValue()
    var targets: seq[tuple[moduleName: string, alias: string]] = @[]
    targets.add((expr.moduleName, if expr.aliases.len > 0: expr.aliases[0] else: ""))
    for extra in expr.extraModules:
        targets.add(extra)
    for target in targets:
        let parts = target.moduleName.split('.')
        var module: Value
        var rootModule = noneValue()
        if parts.len > 1:
            var parentModule = noneValue()
            for index, part in parts:
                let prefix = parts[0 .. index].join(".")
                var childModule: Value
                if expr.level == 0 and prefix in self.builtinModules:
                    childModule = self.builtinModules[prefix]
                else:
                    let path = self.resolveModulePath(prefix, expr.level, location)
                    childModule = self.loadModule(path, prefix, location)
                if index == 0:
                    rootModule = childModule
                else:
                    parentModule.moduleValue.namespace[part] = childModule
                parentModule = childModule
            module = parentModule
        elif expr.level == 0 and target.moduleName in self.builtinModules:
            module = self.builtinModules[target.moduleName]
            rootModule = module
        else:
            let path = self.resolveModulePath(target.moduleName, expr.level, location)
            module = self.loadModule(path, target.moduleName, location)
        var alias = target.alias
        if alias.len == 0:
            if parts.len > 1:
                alias = parts[0]
                module = rootModule
            else:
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
        if name in ["int", "float", "str", "bytes", "bool", "none", "list", "dict", "set",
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
    of vkDict:
        if name.len == 0:
            self.normalizeError("KeyError", "dictionary key is empty", location)
        objectValue.dictValue[hashKey(stringValue(name))] = newValue
    else:
        self.normalizeError("AttributeError", "'" & typeName(objectValue) &
                            "' object attribute '" & name & "' is not writable", location)
