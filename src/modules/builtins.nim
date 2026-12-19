#
# Core built-in *functions* of Thm. These are language built-ins, not a
# standard-library module: nothing here performs file, network or OS access.
#
# The registry below is the single source of truth. The interpreter installs
# exactly this table into the global scope, so adding a built-in never requires
# touching a second list. Built-ins receive the interpreter as `RootRef`; only
# the handful that need runtime facilities (iterators, class checks, dynamic
# attribute access) through hook procs that the interpreter installs.
#

import std/tables
import std/strutils
import std/math
import std/algorithm
import std/hashes

import ../parser/ast
import ../runtime/values
import ../runtime/methods

type
    BuiltinFn* = proc(interpreter: RootRef, arguments: seq[Value],
                      keywords: seq[tuple[name: string, value: Value]]): Value

    BuiltinRegistry* = object
        ## The name -> implementation table; the single list of built-ins.
        functions*: Table[string, BuiltinFn]

    BuiltinModuleDef* = object
        functions*: Table[string, BuiltinFn]
        values*: Table[string, Value]

    BuiltinHooks* = object
        ## Hooks installed by the interpreter so built-ins can reach runtime
        ## facilities without importing the interpreter (no import cycle).
        typeNameOf*: proc(interpreter: RootRef, value: Value): string
        makeIterator*: proc(interpreter: RootRef, value: Value): seq[Value]
        caseOf*: proc(interpreter: RootRef, value: Value, candidate: Value): bool
        attributeOf*: proc(interpreter: RootRef, value: Value, name: string): Value
        setAttributeOf*: proc(interpreter: RootRef, value: Value, name: string,
                              newValue: Value)
        nextValue*: proc(interpreter: RootRef, value: Value): Value
        iterValue*: proc(interpreter: RootRef, value: Value): Value
        ## raises a Thm exception (used to propagate errors out of iterator bodies)
        raiseOf*: proc(interpreter: RootRef, exceptionName, message: string)

var hooks*: BuiltinHooks

var backendFunctions = initTable[string, BuiltinFn]()
var backendValues = initTable[string, Value]()
var backendModules = initTable[string, BuiltinModuleDef]()

proc registerBuiltinModule*(name: string) =
    ## Declares a module implemented by the Nim backend. Re-registering a
    ## module preserves its existing exports.
    if name.len == 0:
        raise newException(ValueError, "built-in module name cannot be empty")
    let separator = name.rfind('.')
    if separator > 0:
        registerBuiltinModule(name[0 ..< separator])
    if name notin backendModules:
        backendModules[name] = BuiltinModuleDef(
            functions: initTable[string, BuiltinFn](),
            values: initTable[string, Value]())

proc registerBuiltinModule*(name: string, exports: Table[string, Value]) =
    registerBuiltinModule(name)
    for exportName, value in exports:
        backendModules[name].values[exportName] = value

proc registerBuiltinFunction*(name: string, function: BuiltinFn) =
    ## Registers a function in the global THM scope. A later registration
    ## with the same name replaces the previous implementation.
    if name.len == 0 or function.isNil:
        raise newException(ValueError, "built-in function needs a name and implementation")
    backendFunctions[name] = function

proc registerBuiltinFunction*(moduleName, name: string, function: BuiltinFn) =
    ## Registers a function exported by a built-in module.
    if name.len == 0 or function.isNil:
        raise newException(ValueError, "built-in function needs a name and implementation")
    registerBuiltinModule(moduleName)
    backendModules[moduleName].functions[name] = function

proc registerBuiltinValue*(name: string, value: Value) =
    ## Registers a value in the global THM scope.
    if name.len == 0:
        raise newException(ValueError, "built-in value name cannot be empty")
    backendValues[name] = value

proc registerBuiltinValue*(moduleName, name: string, value: Value) =
    ## Registers a value exported by a built-in module.
    if name.len == 0:
        raise newException(ValueError, "built-in value name cannot be empty")
    registerBuiltinModule(moduleName)
    backendModules[moduleName].values[name] = value

## Keep the spelling requested by existing Nim backend code, while exposing
## the conventional `Builtin` spelling for new code.
proc registerBuildinModule*(name: string) = registerBuiltinModule(name)
proc registerBuildinModule*(name: string, exports: Table[string, Value]) =
    registerBuiltinModule(name, exports)
proc registerBuildinFunction*(name: string, function: BuiltinFn) =
    registerBuiltinFunction(name, function)
proc registerBuildinFunction*(moduleName, name: string, function: BuiltinFn) =
    registerBuiltinFunction(moduleName, name, function)
proc registerBuildinValue*(name: string, value: Value) =
    registerBuiltinValue(name, value)
proc registerBuildinValue*(moduleName, name: string, value: Value) =
    registerBuiltinValue(moduleName, name, value)

proc builtinValues*(): Table[string, Value] = backendValues

proc builtinModuleNames*(): seq[string] =
    for name in backendModules.keys:
        result.add(name)

proc createBuiltinModule*(name: string): Value =
    if name notin backendModules:
        return noneValue()
    var namespace = initTable[string, Value]()
    let definition = backendModules[name]
    for exportName, value in definition.values:
        namespace[exportName] = value
    for exportName, function in definition.functions:
        namespace[exportName] = nativeValue(NativeObj(
            name: name & "." & exportName, fn: function))
    let prefix = name & "."
    for childName in backendModules.keys:
        if childName.startsWith(prefix):
            let remainder = childName[prefix.len .. ^1]
            let childPart = remainder.split('.')[0]
            if childPart notin namespace:
                namespace[childPart] = createBuiltinModule(name & "." & childPart)
    moduleValue(ModuleObj(name: name, path: "<builtin:" & name & ">",
                          namespace: namespace))

proc installHooks*(newHooks: BuiltinHooks) =
    hooks = newHooks

proc expectCount(name: string, arguments: seq[Value], low, high: int) =
    if arguments.len < low or arguments.len > high:
        let expected =
            if low == high: $low
            else: $low & " to " & $high
        fail("TypeError", name & "() takes " & expected & " arguments but " &
             $arguments.len & " were given")

proc expectNoKeywords(name: string,
                      keywords: seq[tuple[name: string, value: Value]]) =
    if keywords.len > 0:
        fail("TypeError", name & "() got an unexpected keyword argument '" &
             keywords[0].name & "'")

proc parseDecimalInt(text: string, base: int): int =
    ## Parses `text` in an explicit base (2..36), raising ValueError.
    if base < 2 or base > 36:
        raise newException(ValueError, "base must be between 2 and 36")
    var sign = 1
    var body = text
    if body.len > 0 and (body[0] == '-' or body[0] == '+'):
        if body[0] == '-': sign = -1
        body = body[1 .. ^1]
    if body.len == 0:
        raise newException(ValueError, "empty number")
    var value = 0
    let limit = if sign < 0: low(int) else: -high(int)
    for c in body:
        let digit =
            if c in {'0'..'9'}: ord(c) - ord('0')
            elif c in {'a'..'z'}: ord(c) - ord('a') + 10
            elif c in {'A'..'Z'}: ord(c) - ord('A') + 10
            else: raise newException(ValueError, "invalid digit")
        if digit >= base:
            raise newException(ValueError, "invalid digit")
        if value < limit div base:
            raise newException(ValueError, "\0OverflowError\0integer literal is out of range")
        value *= base
        if value < limit + digit:
            raise newException(ValueError, "\0OverflowError\0integer literal is out of range")
        value -= digit
    if sign < 0: value else: -value

proc checkedIntSum(left, right: int): int =
    if (right > 0 and left > high(int) - right) or
            (right < 0 and left < low(int) - right):
        fail("OverflowError", "integer sum overflow")
    left + right

proc number(value: Value, name: string): float =
    case value.kind
    of vkInt: float(value.intValue)
    of vkFloat: value.floatValue
    of vkBool: (if value.boolValue: 1.0 else: 0.0)
    else: fail("TypeError", name & "() argument must be a number, not '" &
               typeName(value) & "'")

# ---- registration -----------------------------------------------------------

proc register*(registry: var BuiltinRegistry, name: string, fn: BuiltinFn) =
    registry.functions[name] = fn

const MaxRangeLength* = 100_000_000

proc newBuiltinRegistry*(): BuiltinRegistry =
    result = BuiltinRegistry(functions: initTable[string, BuiltinFn]())

    result.register("print", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        var separator = " "
        var ending = "\n"
        for keyword in keywords:
            if keyword.name == "sep":
                separator = valueToString(keyword.value)
            elif keyword.name == "end":
                ending = valueToString(keyword.value)
            else:
                fail("TypeError", "print() got an unexpected keyword argument '" &
                     keyword.name & "'")
        var text = ""
        for index, argument in arguments:
            if index > 0:
                text.add(separator)
            text.add(valueToString(argument))
        text.add(ending)
        stdout.write(text)
        return noneValue())

    result.register("write", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        var separator = " "
        var ending = "\n"
        for keyword in keywords:
            if keyword.name == "sep":
                separator = valueToString(keyword.value)
            elif keyword.name == "end":
                ending = valueToString(keyword.value)
            else:
                fail("TypeError", "write() got an unexpected keyword argument '" &
                     keyword.name & "'")
        var text = ""
        for index, argument in arguments:
            if index > 0:
                text.add(separator)
            text.add(valueToString(argument))
        text.add(ending)
        stdout.write(text)
        return noneValue())
    result.register("দেখাও", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        var separator = " "
        var ending = "\n"
        for keyword in keywords:
            if keyword.name == "বিভাজক":
                separator = valueToString(keyword.value)
            elif keyword.name == "শেষ":
                ending = valueToString(keyword.value)
            else:
                fail("TypeError", "দেখাও() দেখাও এই নামে কনো আর্গুমেন্ট গ্রহণ করে না '" &
                     keyword.name & "'")
        var text = ""
        for index, argument in arguments:
            if index > 0:
                text.add(separator)
            text.add(valueToString(argument))
        text.add(ending)
        stdout.write(text)
        return noneValue())

    result.register("len", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("len", keywords)
        expectCount("len", arguments, 1, 1)
        case arguments[0].kind
        of vkString: return intValue(runeCount(arguments[0].stringValue))
        of vkBytes: return intValue(arguments[0].bytesValue.len)
        of vkList: return intValue(arguments[0].listValue.len)
        of vkDict: return intValue(arguments[0].dictValue.len)
        of vkTuple: return intValue(arguments[0].tupleValue.len)
        of vkSet: return intValue(arguments[0].setValue.len)
        else: fail("TypeError", "object of type '" & typeName(arguments[0]) &
                   "' has no len()"))

    result.register("bytes", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("bytes", keywords)
        expectCount("bytes", arguments, 0, 1)
        if arguments.len == 0:
            return bytesValue("")
        let source = arguments[0]
        if source.kind == vkBytes:
            return source
        if source.kind == vkString:
            return bytesValue(source.stringValue)
        if source.kind in {vkInt, vkBool}:
            let count = if source.kind == vkBool:
                            (if source.boolValue: 1 else: 0)
                        else: source.intValue
            if count < 0:
                fail("ValueError", "negative count")
            if count > MaxRangeLength:
                fail("MemoryError", "bytes object is too large")
            return bytesValue(repeat('\0', count))
        var raw = ""
        let items = hooks.makeIterator(api, source)
        if items.len > MaxRangeLength:
            fail("MemoryError", "bytes object is too large")
        for item in items:
            let byte =
                if item.kind == vkBool: (if item.boolValue: 1 else: 0)
                elif item.kind == vkInt: item.intValue
                else: fail("TypeError", "'bytes' object cannot be interpreted as an integer")
            if byte < 0 or byte > 255:
                fail("ValueError", "bytes must be in range(0, 256)")
            raw.add(char(byte))
        return bytesValue(raw))

    result.register("str", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("str", keywords)
        expectCount("str", arguments, 0, 1)
        if arguments.len == 0:
            return stringValue("")
        return stringValue(valueToString(arguments[0]))) 

    result.register("repr", proc(api: RootRef, arguments: seq[Value],
                                 keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("repr", keywords)
        expectCount("repr", arguments, 1, 1)
        return stringValue(repr(arguments[0]))
    )

    result.register("int", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("int", keywords)
        expectCount("int", arguments, 0, 2)
        if arguments.len == 0:
            return intValue(0)
        var base = 10
        if arguments.len == 2:
            base = asInt(arguments[1], "int() base")
        case arguments[0].kind
        of vkInt:
            return arguments[0]
        of vkBool:
            return intValue(if arguments[0].boolValue: 1 else: 0)
        of vkFloat:
            let value = arguments[0].floatValue
            if value.isNaN:
                fail("ValueError", "cannot convert float NaN to integer")
            if classify(value) in {fcInf, fcNegInf}:
                fail("OverflowError", "cannot convert float infinity to integer")
            if value < float(low(int)) or value >= float(high(int)):
                fail("OverflowError", "float is outside the integer range")
            return intValue(int(value))
        of vkString:
            let text = arguments[0].stringValue.strip()
            try:
                if base == 10:
                    return intValue(parseInt(text.replace("_", "")))
                return intValue(parseDecimalInt(text.replace("_", ""), base))
            except ValueError as error:
                if error.msg.startsWith("\0OverflowError"):
                    fail("OverflowError", "int() literal out of range: '" & text & "'")
            # The literal is syntactically valid but does not fit in an int.
            if text.len > 0 and (text[0] in {'+', '-'} or text[0].isDigit):
                var allDigits = text.len > 0
                for c in text:
                    if c notin {'+', '-', '_'} and not c.isDigit:
                        allDigits = false
                        break
                if allDigits:
                    fail("OverflowError", "int() literal out of range: '" & text & "'")
            fail("ValueError", "invalid literal for int(): '" & text & "'")
        else:
            fail("TypeError", "int() argument must be a string or a number, not '" &
                 typeName(arguments[0]) & "'")

    )

    result.register("float", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("float", keywords)
        expectCount("float", arguments, 0, 1)
        if arguments.len == 0:
            return floatValue(0.0)
        case arguments[0].kind
        of vkFloat:
            return arguments[0]
        of vkInt:
            return floatValue(float(arguments[0].intValue))
        of vkBool:
            return floatValue(if arguments[0].boolValue: 1.0 else: 0.0)
        of vkString:
            try:
                return floatValue(parseFloat(arguments[0].stringValue.strip()))
            except ValueError:
                fail("ValueError", "could not convert string to float: '" &
                     arguments[0].stringValue & "'")
        else:
            fail("TypeError", "float() argument must be a string or a number, not '" &
                 typeName(arguments[0]) & "'")
    )


    result.register("bool", proc(api: RootRef, arguments: seq[Value],
                                 keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("bool", keywords)
        expectCount("bool", arguments, 0, 1)
        if arguments.len == 0:
            return boolValue(false)
        return boolValue(truthy(arguments[0]))) 

    result.register("type", proc(api: RootRef, arguments: seq[Value],
                                 keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("type", keywords)
        expectCount("type", arguments, 1, 1)
        return stringValue(hooks.typeNameOf(api, arguments[0]))
    )

    result.register("isinstance", proc(api: RootRef, arguments: seq[Value],
                                       keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("isinstance", keywords)
        expectCount("isinstance", arguments, 2, 2)
        let candidate = arguments[1]
        if candidate.kind == vkTuple:
            for item in candidate.tupleValue:
                if hooks.caseOf(api, arguments[0], item):
                    return boolValue(true)
            return boolValue(false)
        boolValue(hooks.caseOf(api, arguments[0], candidate)))

    result.register("abs", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("abs", keywords)
        expectCount("abs", arguments, 1, 1)
        case arguments[0].kind
        of vkInt:
            if arguments[0].intValue == low(int):
                fail("OverflowError", "integer absolute value overflow")
            intValue(abs(arguments[0].intValue))
        of vkFloat: floatValue(abs(arguments[0].floatValue))
        of vkBool: intValue(if arguments[0].boolValue: 1 else: 0)
        else: fail("TypeError", "bad operand type for abs(): '" &
                   typeName(arguments[0]) & "'"))

    result.register("round", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("round", keywords)
        expectCount("round", arguments, 1, 2)
        var digits = 0
        if arguments.len == 2:
            digits = asInt(arguments[1], "ndigits")
        if arguments[0].kind == vkInt:
            let whole = arguments[0].intValue
            if digits >= 0:
                return intValue(whole)
            # ndigits below 0 rounds to a multiple of 10**(-digits), which
            # is not representable for very large ranges.
            if digits < -30 or abs(whole) < 10_000_000_000_000_000:
                let value = float(whole)
                let factor = pow(10.0, float(digits))
                if factor == 0.0:
                    return intValue(0)
                let scaled = round(value * factor) / factor
                if scaled >= float(high(int)) or scaled <= float(low(int)):
                    return intValue(whole)
                return intValue(int(scaled))
            return intValue(0)
        let value = number(arguments[0], "round")
        if value.isNaN or value == Inf or value == NegInf:
            return floatValue(value)
        if digits > 308:
            return floatValue(value)
        if digits < -308:
            return floatValue(0.0)
        let factor = pow(10.0, float(digits))
        let scaled = round(if digits == 0: value else: value * factor) /
                     (if digits == 0: 1.0 else: factor)
        return floatValue(scaled))

    result.register("min", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("min", keywords)
        if arguments.len == 0:
            fail("TypeError", "min() expected at least 1 argument, got 0")
        let items =
            if arguments.len == 1: hooks.makeIterator(api, arguments[0])
            else: hooks.makeIterator(api, tupleValue(arguments))
        if items.len == 0:
            fail("ValueError", "min() arg is an empty sequence")
        var best = items[0]
        for index in 1 ..< items.len:
            if lessThan(items[index], best):
                best = items[index]
        best)

    result.register("max", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("max", keywords)
        if arguments.len == 0:
            fail("TypeError", "max() expected at least 1 argument, got 0")
        let items =
            if arguments.len == 1: hooks.makeIterator(api, arguments[0])
            else: hooks.makeIterator(api, tupleValue(arguments))
        if items.len == 0:
            fail("ValueError", "max() arg is an empty sequence")
        var best = items[0]
        for index in 1 ..< items.len:
            if lessThan(best, items[index]):
                best = items[index]
        best)

    result.register("sum", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("sum", keywords)
        expectCount("sum", arguments, 1, 2)
        let items = hooks.makeIterator(api, arguments[0])
        var total: Value
        if arguments.len == 2:
            total = arguments[1]
            if total.kind notin {vkInt, vkFloat}:
                fail("TypeError", "sum() start value must be a number")
        else:
            total = intValue(0)
        for item in items:
            if item.kind notin {vkInt, vkFloat, vkBool}:
                fail("TypeError", "unsupported operand type(s) for +: 'int' and '" &
                     typeName(item) & "'")
            let value = if item.kind == vkBool: intValue(if item.boolValue: 1 else: 0) else: item
            if total.kind == vkInt and value.kind == vkInt:
                total = intValue(checkedIntSum(total.intValue, value.intValue))
            else:
                total = floatValue(number(total, "sum") + number(value, "sum"))
        total)

    result.register("sorted", proc(api: RootRef, arguments: seq[Value],
                                   keywords: seq[tuple[name: string, value: Value]]): Value =
        expectCount("sorted", arguments, 1, 1)
        var items = hooks.makeIterator(api, arguments[0])
        var reverse = false
        for keyword in keywords:
            if keyword.name == "reverse":
                reverse = truthy(keyword.value)
            else:
                fail("TypeError", "sorted() got an unexpected keyword argument '" &
                     keyword.name & "'")
        sortValues(items, reverse)
        listValue(items))

    result.register("enumerate", proc(api: RootRef, arguments: seq[Value],
                                      keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("enumerate", keywords)
        expectCount("enumerate", arguments, 1, 2)
        let items = hooks.makeIterator(api, arguments[0])
        var start = 0
        if arguments.len == 2:
            start = asInt(arguments[1], "enumerate() start")
        var pairs: seq[Value] = @[]
        for index, item in items:
            pairs.add(tupleValue(@[intValue(start + index), item]))
        listValue(pairs))

    result.register("zip", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("zip", keywords)
        if arguments.len == 0:
            return listValue(@[])
        var sequences: seq[seq[Value]] = @[]
        for argument in arguments:
            sequences.add(hooks.makeIterator(api, argument))
        var length = sequences[0].len
        for sequence in sequences:
            length = min(length, sequence.len)
        var rows: seq[Value] = @[]
        for index in 0 ..< length:
            var row: seq[Value] = @[]
            for sequence in sequences:
                row.add(sequence[index])
            rows.add(tupleValue(row))
        listValue(rows))

    result.register("any", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("any", keywords)
        expectCount("any", arguments, 1, 1)
        for item in hooks.makeIterator(api, arguments[0]):
            if truthy(item):
                return boolValue(true)
        boolValue(false))

    result.register("all", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("all", keywords)
        expectCount("all", arguments, 1, 1)
        for item in hooks.makeIterator(api, arguments[0]):
            if not truthy(item):
                return boolValue(false)
        boolValue(true))

    result.register("reversed", proc(api: RootRef, arguments: seq[Value],
                                     keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("reversed", keywords)
        expectCount("reversed", arguments, 1, 1)
        var items = hooks.makeIterator(api, arguments[0])
        algorithm.reverse(items)
        listValue(items))

    result.register("list", proc(api: RootRef, arguments: seq[Value],
                                 keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("list", keywords)
        expectCount("list", arguments, 0, 1)
        if arguments.len == 0:
            return listValue(@[])
        listValue(hooks.makeIterator(api, arguments[0])))

    result.register("tuple", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("tuple", keywords)
        expectCount("tuple", arguments, 0, 1)
        if arguments.len == 0:
            return tupleValue(@[])
        tupleValue(hooks.makeIterator(api, arguments[0])))

    result.register("set", proc(api: RootRef, arguments: seq[Value],
                                keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("set", keywords)
        expectCount("set", arguments, 0, 1)
        if arguments.len == 0:
            return setValue(@[])
        setValue(uniqueValues(hooks.makeIterator(api, arguments[0]))))

    result.register("range", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("range", keywords)
        expectCount("range", arguments, 1, 3)
        var start = 0
        var stop = 0
        var step = 1
        if arguments.len == 1:
            stop = asInt(arguments[0], "range() argument")
        else:
            start = asInt(arguments[0], "range() argument")
            stop = asInt(arguments[1], "range() argument")
            if arguments.len == 3:
                step = asInt(arguments[2], "range() step")
        if step == 0:
            fail("ValueError", "range() arg 3 must not be zero")
        # Refuse absurd sizes up front instead of exhausting memory.
        var enormous = false
        if step > 0 and start < stop:
            enormous = uint64(stop) - uint64(start) > uint64(MaxRangeLength) * uint64(step)
        elif step < 0 and start > stop:
            let distance = uint64(start) - uint64(stop)
            let magnitude = if step == low(int): uint64(high(int)) + 1'u64 else: uint64(-step)
            enormous = distance > uint64(MaxRangeLength) * magnitude
        if enormous:
            fail("MemoryError", "range() result has too many items")
        var items: seq[Value] = @[]
        var current = start
        while (step > 0 and current < stop) or (step < 0 and current > stop):
            items.add(intValue(current))
            if (step > 0 and current > high(int) - step) or
                    (step < 0 and current < low(int) - step):
                break
            current += step
        listValue(items))

    result.register("id", proc(api: RootRef, arguments: seq[Value],
                               keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("id", keywords)
        expectCount("id", arguments, 1, 1)
        let value = arguments[0]
        let identity = case value.kind
            of vkList: cast[pointer](value.listData)
            of vkDict: cast[pointer](value.dictValue.unsafeAddr)
            of vkSet: cast[pointer](value.setData)
            of vkTuple: cast[pointer](value.tupleData)
            of vkInstance: cast[pointer](value.instanceValue)
            of vkClass: cast[pointer](value.classValue)
            of vkFunction: cast[pointer](value.functionValue)
            of vkNative: cast[pointer](value.nativeValue)
            of vkBoundMethod: cast[pointer](value.boundValue)
            of vkModule: cast[pointer](value.moduleValue)
            of vkGenerator: cast[pointer](value.generatorValue)
            else: nil
        if identity == nil:
            fail("TypeError", "id() is only defined for reference values, not '" &
                 typeName(value) & "'")
        intValue(int(cast[uint](identity) and 0x7fffffff'u)))

    result.register("callable", proc(api: RootRef, arguments: seq[Value],
                                     keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("callable", keywords)
        expectCount("callable", arguments, 1, 1)
        return boolValue(arguments[0].kind in {vkFunction, vkNative, vkBoundMethod, vkClass})
    )

    result.register("hash", proc(api: RootRef, arguments: seq[Value],
                                 keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("hash", keywords)
        expectCount("hash", arguments, 1, 1)
        if not isHashable(arguments[0]):
            fail("TypeError", "unhashable type: '" & typeName(arguments[0]) & "'")
        return intValue(int(hash(hashKey(arguments[0]))))
    )


    result.register("next", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("next", keywords)
        expectCount("next", arguments, 1, 2)
        try:
            return hooks.nextValue(api, arguments[0])
        except ValueError as error:
            # Only an exhausted iterator triggers the default; errors raised
            # by the iterator's own body must propagate.
            let parts = error.msg.split('\0', maxsplit = 1)
            if parts.len == 2 and parts[0] == "StopIteration":
                if arguments.len == 2:
                    return arguments[1]
                fail("StopIteration", "")
            if parts.len == 2:
                hooks.raiseOf(api, parts[0], parts[1])
            raise)

    result.register("iter", proc(api: RootRef, arguments: seq[Value],
                                  keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("iter", keywords)
        expectCount("iter", arguments, 1, 1)
        hooks.iterValue(api, arguments[0]))

    result.register("getattr", proc(api: RootRef, arguments: seq[Value],
                                    keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("getattr", keywords)
        expectCount("getattr", arguments, 2, 3)
        let name = asString(arguments[1], "getattr() name")
        try:
            return hooks.attributeOf(api, arguments[0], name)
        except ValueError as error:
            let parts = error.msg.split('\0', maxsplit = 1)
            if parts.len == 2 and parts[0] == "AttributeError":
                if arguments.len == 3:
                    return arguments[2]
                hooks.raiseOf(api, parts[0], parts[1])
            if parts.len == 2:
                hooks.raiseOf(api, parts[0], parts[1])
            raise
    )

    result.register("hasattr", proc(api: RootRef, arguments: seq[Value],
                                    keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("hasattr", keywords)
        expectCount("hasattr", arguments, 2, 2)
        try:
            discard hooks.attributeOf(api, arguments[0],
                asString(arguments[1], "hasattr() name"))
            return boolValue(true)
        except ValueError as error:
            let parts = error.msg.split('\0', maxsplit = 1)
            if parts.len == 2 and parts[0] == "AttributeError":
                return boolValue(false)
            elif parts.len == 2:
                hooks.raiseOf(api, parts[0], parts[1])
            else:
                raise)

    result.register("setattr", proc(api: RootRef, arguments: seq[Value],
                                    keywords: seq[tuple[name: string, value: Value]]): Value =
        expectNoKeywords("setattr", keywords)
        expectCount("setattr", arguments, 3, 3)
        hooks.setAttributeOf(api, arguments[0],
            asString(arguments[1], "setattr() name"), arguments[2])
        return noneValue())

    for name, function in backendFunctions:
        result.register(name, function)

# ---- registry view ----------------------------------------------------------

proc names*(registry: BuiltinRegistry): seq[string] =
    for name in registry.functions.keys:
        result.add(name)

proc contains*(registry: BuiltinRegistry, name: string): bool =
    name in registry.functions

proc get*(registry: BuiltinRegistry, name: string): BuiltinFn =
    if name notin registry.functions:
        return nil
    registry.functions[name]
