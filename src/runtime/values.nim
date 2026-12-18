#
# Core value semantics shared by the interpreter, the built-ins and the value
# methods: truthiness, structural equality, identity, hashable dictionary/set
# keys, and the textual (repr/str) representation.
#
# Keeping these in one module is what makes `==`, `in`, dict lookup, set
# membership and `repr` agree with each other. Nothing here knows about the
# interpreter's call machinery; callables are handled through a hook so that
# this module does not depend on the interpreter.
#

import std/tables
import std/strutils
import std/math
import std/sets
import std/unicode
import ../parser/ast

# ---- character (code point) helpers ------------------------------------------
proc runeCount*(text: string): int =
    ## Number of Unicode code points in `text` (invalid bytes count as one).
    runeLen(text)

proc runeStrings*(text: string): seq[string] =
    ## One string per Unicode code point; iterating/indexing strings uses these.
    for rune in runes(text):
        result.add($rune)

proc runeStartBytes*(text: string): seq[int] =
    ## Byte offset of every code point, plus a final sentinel `text.len`.
    var offset = 0
    while offset < text.len:
        result.add(offset)
        let size = runeLenAt(text, offset)
        offset += (if size > 0: size else: 1)
    result.add(text.len)

proc runeSlice*(text: string, runeStart, runeStop: int): string =
    ## Substring by code point index (an empty range yields "").
    if runeStop <= runeStart:
        return ""
    let offsets = runeStartBytes(text)
    let runeTotal = offsets.len - 1
    let start = clamp(runeStart, 0, runeTotal)
    let stop = clamp(runeStop, 0, runeTotal)
    text[offsets[start] ..< offsets[stop]]

proc byteToRuneIndex*(text: string, byteIndex: int): int =
    ## Code point index of the character containing `byteIndex`.
    let offsets = runeStartBytes(text)
    result = 0
    for i in 0 ..< offsets.len - 1:
        if offsets[i] <= byteIndex: result = i else: break

var callReprHook*: proc(value: Value): string = nil

proc compareIntFloat*(integer: int, real: float): int =
    ## Exact ordering without first rounding the integer to binary64.
    if real.isNaN: return 2
    if real == Inf: return -1
    if real == NegInf: return 1
    if real >= float(high(int)): return -1
    if real < float(low(int)): return 1
    let whole = int(real)
    if integer < whole: return -1
    if integer > whole: return 1
    if real == float(whole): return 0
    if real > 0: -1 else: 1

proc typeName*(value: Value): string =
    case value.kind
    of vkInt: "int"
    of vkFloat: "float"
    of vkString: "str"
    of vkBytes: "bytes"
    of vkBool: "bool"
    of vkNone: "none"
    of vkList: "list"
    of vkDict: "dict"
    of vkTuple: "tuple"
    of vkSet: "set"
    of vkFunction, vkNative, vkBoundMethod, vkProperty: "function"
    of vkClass: "type"
    of vkInstance: value.instanceValue.klass.classValue.name
    of vkModule: "module"
    of vkGenerator: "generator"

proc className*(value: Value): string =
    case value.kind
    of vkInt: "int"
    of vkFloat: "float"
    of vkString: "str"
    of vkBytes: "bytes"
    of vkBool: "bool"
    of vkNone: "none"
    of vkList: "list"
    of vkDict: "dict"
    of vkTuple: "tuple"
    of vkSet: "set"
    of vkFunction, vkNative, vkBoundMethod, vkProperty: "function"
    of vkClass: "type"
    of vkInstance: value.instanceValue.klass.classValue.name
    of vkModule: "module"
    of vkGenerator: "generator"

proc truthy*(value: Value): bool =
    case value.kind
    of vkBool: value.boolValue
    of vkNone: false
    of vkInt: value.intValue != 0
    of vkFloat: value.floatValue != 0.0
    of vkString: value.stringValue.len > 0
    of vkBytes: value.bytesValue.len > 0
    of vkList: value.listValue.len > 0
    of vkDict: value.dictValue.len > 0
    of vkTuple: value.tupleValue.len > 0
    of vkSet: value.setValue.len > 0
    else: true

proc floatRepr*(value: float): string =
    ## Shortest representation that round-trips, with `.0` for integral floats.
    if value != value: return "nan"
    if value == 0.0 and 1.0 / value < 0: return "-0.0"
    let text = $value
    if '.' notin text and 'e' notin text and 'E' notin text and 'n' notin
            text and
       'i' notin text:
        text & ".0"
    else:
        text

proc quoteString*(text: string): string =
    result = "\""
    for c in text:
        case c
        of '\n': result.add("\\n")
        of '\t': result.add("\\t")
        of '\r': result.add("\\r")
        of '\\': result.add("\\\\")
        of '"': result.add("\\\"")
        else: result.add(c)
    result.add('"')

proc bytesRepr(text: string): string =
    const hex = "0123456789abcdef"
    result = "b'"
    for character in text:
        let value = ord(character)
        case character
        of '\\': result.add("\\\\")
        of '\'': result.add("\\'")
        of '\t': result.add("\\t")
        of '\n': result.add("\\n")
        of '\r': result.add("\\r")
        else:
            if value >= 32 and value <= 126:
                result.add(character)
            else:
                result.add("\\x")
                result.add(hex[value shr 4])
                result.add(hex[value and 0x0f])
    result.add('\'')

proc reprImpl(value: Value, seen: var seq[pointer]): string

proc originalKey*(key: string): string =
    ## Inverse of the tagged encoding used by `hashKey`.
    if key.len > 1 and key[0] == 's' and key[1] == ':': key[2 .. ^1]
    elif key.len > 1 and key[0] == 'i' and key[1] == ':': key[2 .. ^1]
    else: key

proc compoundId(value: Value): pointer =
    case value.kind
    of vkList: cast[pointer](value.listData)
    of vkDict: cast[pointer](value.dictData)
    of vkSet: cast[pointer](value.setData)
    of vkTuple: cast[pointer](value.tupleData)
    of vkInstance: cast[pointer](value.instanceValue)
    of vkClass: cast[pointer](value.classValue)
    else: nil

proc reprImpl(value: Value, seen: var seq[pointer]): string =
    let identity = compoundId(value)
    if identity != nil:
        for entry in seen:
            if entry == identity:
                return case value.kind
                    of vkList: "[...]"
                    of vkDict: "{...}"
                    of vkSet: "{...}"
                    of vkTuple: "(...)"
                    of vkInstance: "<" & typeName(value) & " instance>"
                    of vkClass: "<class " & typeName(value) & ">"
                    else: "..."
    if identity != nil:
        seen.add(identity)
    defer:
        if identity != nil:
            seen.setLen(seen.len - 1)
    case value.kind
    of vkInt: $value.intValue
    of vkFloat: floatRepr(value.floatValue)
    of vkString: quoteString(value.stringValue)
    of vkBytes: bytesRepr(value.bytesValue)
    of vkBool: (if value.boolValue: "true" else: "false")
    of vkNone: "none"
    of vkList:
        var items: seq[string] = @[]
        for item in value.listValue:
            items.add(reprImpl(item, seen))
        "[" & items.join(", ") & "]"
    of vkTuple:
        var items: seq[string] = @[]
        for item in value.tupleValue:
            items.add(reprImpl(item, seen))
        if items.len == 1: "(" & items[0] & ",)"
        else: "(" & items.join(", ") & ")"
    of vkDict:
        var items: seq[string] = @[]
        for key, item in value.dictValue:
            let original =
                if key in value.dictData.originals: value.dictData.originals[key]
                else: stringValue(originalKey(key))
            items.add(reprImpl(original, seen) & ": " & reprImpl(item, seen))
        "{" & items.join(", ") & "}"
    of vkSet:
        if value.setValue.len == 0: return "set()"
        var items: seq[string] = @[]
        for item in value.setValue:
            items.add(reprImpl(item, seen))
        "{" & items.join(", ") & "}"
    of vkFunction: "<function " & value.functionValue.name & ">"
    of vkNative: "<built-in function " & value.nativeValue.name & ">"
    of vkBoundMethod: "<bound method " &
            value.boundValue.function.functionValue.name & ">"
    of vkProperty: "<property>"
    of vkClass: "<class " & value.classValue.name & ">"
    of vkInstance:
        if value.instanceValue.klass.classValue.isException:
            if "message" in value.instanceValue.fields:
                let message = reprImpl(value.instanceValue.fields["message"], seen)
                if message == "\"\"":
                    typeName(value) & "()"
                else:
                    typeName(value) & "(" & message & ")"
            else:
                typeName(value) & "()"
        else:
            "<" & typeName(value) & " object>"
    of vkModule: "<module " & value.moduleValue.name & ">"
    of vkGenerator: "<generator " & value.generatorValue.name & ">"

proc repr*(value: Value): string =
    var seen: seq[pointer] = @[]
    reprImpl(value, seen)

proc valueToString*(value: Value): string =
    ## `str(value)`: strings are returned unquoted, numbers use ASCII digits,
    ## and other values use their regular representation.
    if value.kind == vkString: return value.stringValue
    if value.kind == vkNone: return "none"
    if value.kind == vkInt or value.kind == vkFloat:
        return if value.kind == vkInt: $value.intValue
               else: floatRepr(value.floatValue)
    repr(value)

proc containerIdentity(value: Value): uint =
    case value.kind
    of vkList: cast[uint](value.listData)
    of vkTuple: cast[uint](value.tupleData)
    of vkDict: cast[uint](value.dictData)
    of vkSet: cast[uint](value.setData)
    else: 0'u

proc valuesEqualSeen(leftValue, rightValue: Value,
                     seen: var HashSet[string]): bool

proc alreadyCompared(leftValue, rightValue: Value,
                     seen: var HashSet[string]): bool =
    let leftId = containerIdentity(leftValue)
    let rightId = containerIdentity(rightValue)
    if leftId == 0 or rightId == 0:
        return false
    let pair = $leftId & ":" & $rightId
    if pair in seen:
        return true
    seen.incl(pair)
    false

proc valuesEqualSeen(leftValue, rightValue: Value,
                     seen: var HashSet[string]): bool =
    ## Structural equality. Lists/tuples compare element-wise, dicts/sets by
    ## their keys, numbers compare across int/float, and instances compare by
    ## identity unless they define `__eq__` (handled by the interpreter).
    if leftValue.kind != rightValue.kind:
        if leftValue.kind == vkInt and rightValue.kind == vkFloat:
            return compareIntFloat(leftValue.intValue, rightValue.floatValue) == 0
        if leftValue.kind == vkFloat and rightValue.kind == vkInt:
            return compareIntFloat(rightValue.intValue, leftValue.floatValue) == 0
        return false
    case leftValue.kind
    of vkInt: leftValue.intValue == rightValue.intValue
    of vkFloat: leftValue.floatValue == rightValue.floatValue
    of vkString: leftValue.stringValue == rightValue.stringValue
    of vkBytes: leftValue.bytesValue == rightValue.bytesValue
    of vkBool: leftValue.boolValue == rightValue.boolValue
    of vkNone: true
    of vkList:
        if alreadyCompared(leftValue, rightValue, seen): return true
        if leftValue.listValue.len != rightValue.listValue.len: return false
        for index in 0 ..< leftValue.listValue.len:
            if not valuesEqualSeen(leftValue.listValue[index], rightValue.listValue[index], seen):
                return false
        true
    of vkTuple:
        if alreadyCompared(leftValue, rightValue, seen): return true
        if leftValue.tupleValue.len != rightValue.tupleValue.len: return false
        for index in 0 ..< leftValue.tupleValue.len:
            if not valuesEqualSeen(leftValue.tupleValue[index],
                    rightValue.tupleValue[index], seen):
                return false
        true
    of vkDict:
        if alreadyCompared(leftValue, rightValue, seen): return true
        if leftValue.dictValue.len != rightValue.dictValue.len: return false
        for key, leftItem in leftValue.dictValue:
            if key notin rightValue.dictValue: return false
            if not valuesEqualSeen(leftItem, rightValue.dictValue[key], seen): return false
        true
    of vkSet:
        if alreadyCompared(leftValue, rightValue, seen): return true
        if leftValue.setValue.len != rightValue.setValue.len: return false
        for leftItem in leftValue.setValue:
            var found = false
            for rightItem in rightValue.setValue:
                if valuesEqualSeen(leftItem, rightItem, seen):
                    found = true
                    break
            if not found: return false
        true
    of vkFunction: leftValue.functionValue == rightValue.functionValue
    of vkNative: leftValue.nativeValue == rightValue.nativeValue
    of vkBoundMethod: leftValue.boundValue == rightValue.boundValue
    of vkProperty: leftValue.propertyValue == rightValue.propertyValue
    of vkClass: leftValue.classValue == rightValue.classValue
    of vkInstance: leftValue.instanceValue == rightValue.instanceValue
    of vkModule: leftValue.moduleValue == rightValue.moduleValue
    of vkGenerator: leftValue.generatorValue == rightValue.generatorValue

proc valuesEqual*(leftValue, rightValue: Value): bool =
    var seen = initHashSet[string]()
    valuesEqualSeen(leftValue, rightValue, seen)

proc sameRefs[T](left, right: T): bool =
    ## Deep structural equality for the data stored inside Value variants
    ## (Nim's `==` does not support `case` objects with ref fields).
    when T is ref | ptr:
        if left == nil or right == nil:
            return left == right
        left[] == right[]
    elif T is seq:
        if left.len != right.len: return false
        for index in 0 ..< left.len:
            if not sameRefs(left[index], right[index]): return false
        true
    elif T is OrderedTable:
        var leftKeys: seq[string] = @[]
        for key in left.keys: leftKeys.add(key)
        var rightKeys: seq[string] = @[]
        for key in right.keys: rightKeys.add(key)
        if leftKeys.len != rightKeys.len: return false
        for index in 0 ..< leftKeys.len:
            if leftKeys[index] != rightKeys[index]: return false
            if not sameRefs(left[leftKeys[index]], right[leftKeys[index]]): return false
        true
    else:
        when T is Value:
            valuesEqual(left, right)
        else:
            left == right

proc sameIdentity*(leftValue, rightValue: Value): bool =
    ## `is`: object identity for heap values, value equality for scalars.
    if leftValue.kind != rightValue.kind:
        return false
    case leftValue.kind
    of vkList: leftValue.listData == rightValue.listData
    of vkDict: leftValue.dictData == rightValue.dictData
    of vkSet: leftValue.setData == rightValue.setData
    of vkTuple: leftValue.tupleData == rightValue.tupleData
    of vkInstance: leftValue.instanceValue == rightValue.instanceValue
    of vkClass: leftValue.classValue == rightValue.classValue
    of vkFunction: leftValue.functionValue == rightValue.functionValue
    of vkNative: leftValue.nativeValue == rightValue.nativeValue
    of vkProperty: leftValue.propertyValue == rightValue.propertyValue
    of vkModule: leftValue.moduleValue == rightValue.moduleValue
    of vkGenerator: leftValue.generatorValue == rightValue.generatorValue
    else: valuesEqual(leftValue, rightValue)

proc isHashable*(value: Value): bool =
    case value.kind
    of vkList, vkDict, vkSet: false
    of vkTuple:
        for item in value.tupleValue:
            if not isHashable(item): return false
        true
    else: true

proc originalKeyValue*(key: string): Value =
    ## Best-effort inverse of `hashKey` for dict entries whose original key
    ## value was not recorded.
    if key.len > 2 and key[0] == 'i' and key[1] == ':':
        try: return intValue(parseBiggestInt(key[2 .. ^1]))
        except ValueError: discard
    if key.len > 1 and key[0] == 's' and key[1] == ':':
        return stringValue(key[2 .. ^1])
    if key == "b:t": return boolValue(true)
    if key == "b:f": return boolValue(false)
    if key == "n": return noneValue()
    stringValue(key)

proc hashKey*(value: Value): string =
    ## Canonical key for dict/set. Equal values produce equal keys (1 and 1.0
    ## collide), and non-string keys are tagged to avoid clashing with strings.
    case value.kind
    of vkInt: "i:" & $value.intValue
    of vkFloat:
        if value.floatValue >= float(low(int)) and
           value.floatValue < float(high(int)) and
           value.floatValue == float(int(value.floatValue)):
            "i:" & $int(value.floatValue)
        else:
            "f:" & floatRepr(value.floatValue)
    of vkBool: (if value.boolValue: "b:t" else: "b:f")
    of vkNone: "n"
    of vkString: "s:" & value.stringValue
    of vkBytes: "y:" & value.bytesValue
    of vkTuple:
        var parts: seq[string] = @[]
        for item in value.tupleValue:
            let encoded = hashKey(item)
            parts.add($encoded.len & ":" & encoded)
        "t:(" & parts.join("") & ")"
    of vkFunction: "fn:" & $cast[uint](value.functionValue)
    of vkNative: "nf:" & $cast[uint](value.nativeValue)
    of vkClass: "c:" & $cast[uint](value.classValue)
    of vkInstance: "o:" & $cast[uint](value.instanceValue)
    of vkModule: "m:" & $cast[uint](value.moduleValue)
    of vkGenerator: "g:" & $cast[uint](value.generatorValue)
    else: "x:" & repr(value)

proc displayKey*(key: string, original: Value): string =
    if original.kind == vkString: original.stringValue else: repr(original)



proc computeC3Mro*(classObject: Value, bases: seq[Value]): tuple[ok: bool, mro: seq[Value]] =
    ## Canonical C3 linearization shared by Thm source classes and the
    ## native ABI (`thm_class_new`). `classObject` must be the class value
    ## being created; each base must already have its `mro` computed.
    ## Returns `ok == false` (with an empty mro) for an inconsistent hierarchy.
    var remaining: seq[seq[Value]] = @[]
    for base in bases:
        if base.kind != vkClass:
            return (false, newSeq[Value]())
        remaining.add(base.classValue.mro)
    if bases.len > 0:
        remaining.add(bases)
    var mro: seq[Value] = @[classObject]
    while true:
        var hasEntries = false
        for sequence in remaining:
            if sequence.len > 0:
                hasEntries = true
                break
        if not hasEntries:
            break
        var candidate = noneValue()
        for sequence in remaining:
            if sequence.len == 0:
                continue
            let head = sequence[0]
            var appearsInTail = false
            for other in remaining:
                for index in 1 ..< other.len:
                    if other[index].classValue == head.classValue:
                        appearsInTail = true
                        break
                if appearsInTail:
                    break
            if not appearsInTail:
                candidate = head
                break
        if candidate.kind != vkClass:
            return (false, newSeq[Value]())
        mro.add(candidate)
        for index in 0 ..< remaining.len:
            if remaining[index].len > 0 and
                    remaining[index][0].classValue == candidate.classValue:
                remaining[index].delete(0)
    (true, mro)
