#
# Native value methods and helper operations on Thm values.
#
# These are *core runtime* methods of built-in values (list.append, dict.get,
# str.split, set.add, ...). They are not a standard library and they never do
# I/O or touch the operating system.
#
# Every helper raises a tagged ValueError ("ExceptionName\x00message") which
# the interpreter converts into a ThmError with the proper class, location and
# traceback. Container receivers are taken by `var` so that in-place mutation
# really mutates the shared value.
#

import std/tables
import std/algorithm
import std/strutils
from std/unicode import toLower, toUpper
import ../parser/ast
import values

# ---- errors and conversions --------------------------------------------------

proc fail*(exceptionName, message: string) {.noreturn.} =
    raise newException(ValueError, exceptionName & '\0' & message)

proc asInt*(value: Value, context: string): int =
    if value.kind != vkInt:
        fail("TypeError", context & " must be int, not " & typeName(value))
    value.intValue

proc asString*(value: Value, context: string): string =
    if value.kind != vkString:
        fail("TypeError", context & " must be str, not " & typeName(value))
    value.stringValue

proc copyValue*(value: Value): Value =
    ## Shallow copy of a mutable container; immutable values are returned as is.
    case value.kind
    of vkList: return listValue(value.listValue)
    of vkDict:
        var copy = initOrderedTable[string, Value]()
        for key, item in value.dictValue:
            copy[key] = item
        var originals = initTable[string, Value]()
        for key, original in value.dictData.originals:
            originals[key] = original
        result = dictValue(copy)
        result.dictData.originals = originals
        return result
    of vkSet: return setValue(value.setValue)
    else: return value

proc normalizedIndex*(index: int, length: int, context: string): int =
    var position = index
    if position < 0:
        # check before adding so that low(int) - length cannot overflow
        if position < -length:
            fail("IndexError", context & " index out of range")
        position = length + position
    if position < 0 or position >= length:
        fail("IndexError", context & " index out of range")
    position

proc dictEntryIndex*(dict: OrderedTable[string, Value], key: string): int =
    var index = 0
    for existing in dict.keys:
        if existing == key:
            return index
        inc index
    -1

# ---- ordering ----------------------------------------------------------------

proc numericKey(value: Value): float =
    case value.kind
    of vkInt: float(value.intValue)
    of vkFloat: value.floatValue
    of vkBool: (if value.boolValue: 1.0 else: 0.0)
    else: fail("TypeError", "'<' not supported between instances of '" &
               typeName(value) & "' and a number")

proc sortKey(value: Value): string =
    case value.kind
    of vkInt: "\x10" & align($value.intValue, 24, '0')
    of vkFloat: "\x10" & align(floatRepr(value.floatValue), 24, '0')
    of vkString: "\x20" & value.stringValue
    of vkBytes: "\x21" & value.bytesValue
    of vkBool: "\x05" & (if value.boolValue: "1" else: "0")
    of vkNone: "\x00"
    else: fail("TypeError", "'<' not supported between instances of '" &
               typeName(value) & "'")

proc compareValues(a, b: Value): int =
    if a.kind in {vkInt, vkFloat, vkBool} and b.kind in {vkInt, vkFloat, vkBool}:
        let left = numericKey(a)
        let right = numericKey(b)
        if left < right: return -1
        if left > right: return 1
        return 0
    if a.kind != b.kind:
        # Match `<`: values of incomparable types are an error, not an
        # arbitrary type-based ordering.
        fail("TypeError", "'<' not supported between instances of '" &
             typeName(a) & "' and '" & typeName(b) & "'")
    let comparison = cmp(sortKey(a), sortKey(b))
    comparison

proc lessThan*(a, b: Value): bool =
    compareValues(a, b) < 0

proc sortValues*(data: var seq[Value], reverse = false) =
    sort(data, proc(a, b: Value): int =
        let comparison = compareValues(a, b)
        if reverse: -comparison else: comparison)

proc setContainsLoose(items: seq[Value], item: Value): bool =
    for existing in items:
        if valuesEqual(existing, item):
            return true
    false

proc uniqueValues*(items: seq[Value]): seq[Value] =
    for item in items:
        if not isHashable(item):
            fail("TypeError", "unhashable type: '" & typeName(item) & "'")
        if not result.setContainsLoose(item):
            result.add(item)

# ---- list --------------------------------------------------------------------

proc originalKeyValue(receiver: Value, key: string): Value =
    if key in receiver.dictData.originals:
        return receiver.dictData.originals[key]
    originalKeyValue(key)

proc listMethod*(receiver: var Value, name: string,
                 arguments: seq[Value]): Value =
    case name
    of "append":
        if arguments.len != 1:
            fail("TypeError", "append() takes exactly one argument")
        receiver.listValue.add(arguments[0])
        return noneValue()
    of "extend":
        if arguments.len != 1:
            fail("TypeError", "extend() takes exactly one argument")
        var extra: seq[Value] = @[]
        case arguments[0].kind
        of vkList: extra = arguments[0].listValue
        of vkTuple: extra = arguments[0].tupleValue
        of vkSet: extra = arguments[0].setValue
        of vkString:
            for character in runeStrings(arguments[0].stringValue):
                extra.add(stringValue(character))
        of vkBytes:
            for character in arguments[0].bytesValue:
                extra.add(intValue(ord(character)))
        of vkDict:
            for key in arguments[0].dictValue.keys:
                extra.add(originalKeyValue(arguments[0], key))
        else:
            fail("TypeError", "extend() argument must be iterable")
        receiver.listValue.add(extra)
        return noneValue()
    of "insert":
        if arguments.len != 2:
            fail("TypeError", "insert() takes exactly two arguments")
        var index = asInt(arguments[0], "insert() index")
        let length = receiver.listValue.len
        if index < 0:
            index = max(0, length + index)
        if index > length:
            index = length
        receiver.listValue.insert(arguments[1], index)
        return noneValue()
    of "remove":
        if arguments.len != 1:
            fail("TypeError", "remove() takes exactly one argument")
        for index, item in receiver.listValue:
            if valuesEqual(item, arguments[0]):
                receiver.listValue.delete(index)
                return noneValue()
        fail("ValueError", "list.remove(x): x not in list")
    of "pop":
        if arguments.len > 1:
            fail("TypeError", "pop() takes at most one argument")
        if receiver.listValue.len == 0:
            fail("IndexError", "pop from empty list")
        var index = receiver.listValue.len - 1
        if arguments.len == 1:
            index = normalizedIndex(asInt(arguments[0], "pop() index"),
                                    receiver.listValue.len, "pop()")
        result = receiver.listValue[index]
        receiver.listValue.delete(index)
    of "clear":
        if arguments.len != 0: fail("TypeError", "clear() takes no arguments")
        receiver.listValue.setLen(0)
        return noneValue()
    of "copy":
        if arguments.len != 0: fail("TypeError", "copy() takes no arguments")
        return listValue(receiver.listValue)
    of "sort":
        if arguments.len > 1: fail("TypeError", "sort() takes at most one argument")
        var reverse = false
        for argument in arguments:
            if argument.kind != vkBool:
                fail("TypeError", "sort() argument must be a bool (reverse)")
            reverse = argument.boolValue
        sortValues(receiver.listValue, reverse)
        return noneValue()
    of "reverse":
        if arguments.len != 0: fail("TypeError", "reverse() takes no arguments")
        var left = 0
        var right = receiver.listValue.len - 1
        while left < right:
            swap(receiver.listValue[left], receiver.listValue[right])
            inc left
            dec right
        return noneValue()
    of "index":
        if arguments.len notin 1 .. 3:
            fail("TypeError", "index() takes one to three arguments")
        var start = 0
        if arguments.len >= 2:
            start = asInt(arguments[1], "index() start")
            if start < 0: start = max(0, receiver.listValue.len + start)
        var stop = receiver.listValue.len
        if arguments.len == 3:
            stop = asInt(arguments[2], "index() stop")
            if stop < 0: stop = max(0, receiver.listValue.len + stop)
        for position in start ..< min(stop, receiver.listValue.len):
            if valuesEqual(receiver.listValue[position], arguments[0]):
                return intValue(position)
        fail("ValueError", repr(arguments[0]) & " is not in list")
    of "count":
        if arguments.len != 1:
            fail("TypeError", "count() takes exactly one argument")
        var count = 0
        for item in receiver.listValue:
            if valuesEqual(item, arguments[0]):
                inc count
        return intValue(count)
    else:
        fail("AttributeError", "'list' object has no attribute '" & name & "'")

# ---- dict --------------------------------------------------------------------

proc dictLookup*(receiver: Value, key: Value): tuple[found: bool, value: Value] =
    if not isHashable(key):
        fail("TypeError", "unhashable type: '" & typeName(key) & "'")
    let encoded = hashKey(key)
    if encoded in receiver.dictValue:
        return (true, receiver.dictValue[encoded])
    (false, noneValue())

proc dictGetOrSet*(receiver: Value, key: Value, default: Value): Value =
    let found = dictLookup(receiver, key)
    if found.found: found.value else: default

proc dictContains*(receiver: Value, key: Value): bool =
    dictLookup(receiver, key).found

proc dictKeys*(receiver: Value): seq[Value] =
    for key in receiver.dictValue.keys:
        result.add(originalKeyValue(receiver, key))

proc dictValues*(receiver: Value): seq[Value] =
    for _, item in receiver.dictValue:
        result.add(item)

proc dictItems*(receiver: Value): seq[Value] =
    for key, item in receiver.dictValue:
        result.add(tupleValue(@[originalKeyValue(receiver, key), item]))

proc dictMethod*(receiver: var Value, name: string,
                 arguments: seq[Value]): Value =
    case name
    of "keys":
        if arguments.len != 0: fail("TypeError", "keys() takes no arguments")
        return listValue(dictKeys(receiver))
    of "values":
        if arguments.len != 0: fail("TypeError", "values() takes no arguments")
        return listValue(dictValues(receiver))
    of "items":
        if arguments.len != 0: fail("TypeError", "items() takes no arguments")
        return listValue(dictItems(receiver))
    of "get":
        if arguments.len notin 1 .. 2:
            fail("TypeError", "get() takes one or two arguments")
        let found = dictLookup(receiver, arguments[0])
        if found.found:
            return found.value
        if arguments.len == 2:
            return arguments[1]
        return noneValue()
    of "setdefault":
        if arguments.len notin 1 .. 2:
            fail("TypeError", "setdefault() takes one or two arguments")
        let key = arguments[0]
        let found = dictLookup(receiver, key)
        if found.found:
            return found.value
        let defaultValue = if arguments.len == 2: arguments[1] else: noneValue()
        let encoded = hashKey(key)
        receiver.dictValue[encoded] = defaultValue
        receiver.dictData.originals[encoded] = key
        return defaultValue
    of "update":
        if arguments.len != 1:
            fail("TypeError", "update() takes exactly one argument")
        if arguments[0].kind != vkDict:
            fail("TypeError", "update() argument must be a dict")
        for key, item in arguments[0].dictValue:
            receiver.dictValue[key] = item
            if key in arguments[0].dictData.originals:
                receiver.dictData.originals[key] = arguments[0].dictData.originals[key]
        return noneValue()
    of "pop":
        if arguments.len notin 1 .. 2:
            fail("TypeError", "pop() takes one or two arguments")
        let found = dictLookup(receiver, arguments[0])
        if not found.found:
            if arguments.len == 2:
                return arguments[1]
            fail("KeyError", repr(arguments[0]))
        let encoded = hashKey(arguments[0])
        result = receiver.dictValue[encoded]
        receiver.dictValue.del(encoded)
        receiver.dictData.originals.del(encoded)
    of "clear":
        if arguments.len != 0: fail("TypeError", "clear() takes no arguments")
        receiver.dictValue.clear()
        receiver.dictData.originals.clear()
        return noneValue()
    of "copy":
        if arguments.len != 0: fail("TypeError", "copy() takes no arguments")
        return copyValue(receiver)
    else:
        fail("AttributeError", "'dict' object has no attribute '" & name & "'")

# ---- string ------------------------------------------------------------------

proc stripRunes(text: string, leading, trailing: bool,
                chars: seq[string] = @[]): string =
    ## Strips characters (code points) from the ends of `text`. When `chars`
    ## is empty, Unicode whitespace is stripped.
    let characters = runeStrings(text)
    proc strippable(c: string): bool =
        if chars.len == 0: return c.strip().len == 0
        c in chars
    var first = 0
    var last = characters.len - 1
    if leading:
        while first <= last and strippable(characters[first]): inc first
    if trailing:
        while last >= first and strippable(characters[last]): dec last
    if first > last: return ""
    characters[first .. last].join("")

proc stringMethod*(receiver: var Value, name: string,
                   arguments: seq[Value]): Value =
    let text = receiver.stringValue
    case name
    of "lower":
        if arguments.len != 0: fail("TypeError", "lower() takes no arguments")
        return stringValue(text.toLower)
    of "upper":
        if arguments.len != 0: fail("TypeError", "upper() takes no arguments")
        return stringValue(text.toUpper)
    of "strip":
        if arguments.len > 1: fail("TypeError", "strip() takes at most one argument")
        if arguments.len == 0:
            return stringValue(stripRunes(text, true, true))
        let characters = runeStrings(asString(arguments[0], "strip() characters"))
        return stringValue(stripRunes(text, true, true, characters))
    of "lstrip":
        if arguments.len > 1: fail("TypeError", "lstrip() takes at most one argument")
        if arguments.len == 0:
            return stringValue(stripRunes(text, true, false))
        return stringValue(stripRunes(text, true, false,
            runeStrings(asString(arguments[0], "lstrip() characters"))))
    of "rstrip":
        if arguments.len > 1: fail("TypeError", "rstrip() takes at most one argument")
        if arguments.len == 0:
            return stringValue(stripRunes(text, false, true))
        return stringValue(stripRunes(text, false, true,
            runeStrings(asString(arguments[0], "rstrip() characters"))))
    of "replace":
        if arguments.len notin 2 .. 3:
            fail("TypeError", "replace() takes two or three arguments")
        let oldValue = asString(arguments[0], "replace() old")
        let newValue = asString(arguments[1], "replace() new")
        if oldValue.len == 0:
            fail("ValueError", "empty search string in replace()")
        if arguments.len == 2:
            return stringValue(text.replace(oldValue, newValue))
        var remaining = asInt(arguments[2], "replace() count")
        if remaining < 0:
            return stringValue(text.replace(oldValue, newValue))
        # apply the limit manually to keep Python's count semantics
        var pieces: seq[string] = @[]
        var position = 0
        var applied = 0
        while applied < remaining:
            let found = text.find(oldValue, position)
            if found < 0:
                break
            pieces.add(text[position ..< found])
            pieces.add(newValue)
            position = found + oldValue.len
            inc applied
        pieces.add(text[position .. ^1])
        return stringValue(pieces.join(""))
    of "split":
        if arguments.len > 1:
            fail("TypeError", "split() takes at most one argument")
        var parts: seq[Value] = @[]
        if arguments.len == 0 or arguments[0].kind == vkNone:
            for part in text.splitWhitespace():
                parts.add(stringValue(part))
        else:
            let separator = asString(arguments[0], "split() separator")
            if separator.len == 0:
                fail("ValueError", "empty separator")
            for part in text.split(separator):
                parts.add(stringValue(part))
        return listValue(parts)
    of "join":
        if arguments.len != 1:
            fail("TypeError", "join() takes exactly one argument")
        var pieces: seq[string] = @[]
        case arguments[0].kind
        of vkList:
            for item in arguments[0].listValue:
                pieces.add(asString(item, "join() element"))
        of vkTuple:
            for item in arguments[0].tupleValue:
                pieces.add(asString(item, "join() element"))
        else:
            fail("TypeError", "join() argument must be a list or tuple of strings")
        return stringValue(pieces.join(text))
    of "find":
        if arguments.len notin 1 .. 2:
            fail("TypeError", "find() takes one or two arguments")
        let needle = asString(arguments[0], "find() argument")
        var start = 0
        let total = runeCount(text)
        if arguments.len == 2:
            start = asInt(arguments[1], "find() start")
            if start < 0: start = max(0, total + start)
        if start > total:
            return intValue(-1)
        let offsets = runeStartBytes(text)
        let byteStart = offsets[start]
        let found = text.find(needle, byteStart)
        if found < 0:
            return intValue(-1)
        return intValue(byteToRuneIndex(text, found))
    of "startswith":
        if arguments.len != 1: fail("TypeError", "startswith() takes exactly one argument")
        return boolValue(text.startsWith(asString(arguments[0], "startswith() argument")))
    of "endswith":
        if arguments.len != 1: fail("TypeError", "endswith() takes exactly one argument")
        return boolValue(text.endsWith(asString(arguments[0], "endswith() argument")))
    of "count":
        if arguments.len != 1:
            fail("TypeError", "count() takes exactly one argument")
        let needle = asString(arguments[0], "count() argument")
        if needle.len == 0:
            fail("ValueError", "empty substring")
        return intValue(text.count(needle))
    else:
        fail("AttributeError", "'str' object has no attribute '" & name & "'")

# ---- tuple -------------------------------------------------------------------

proc tupleMethod*(receiver: var Value, name: string, arguments: seq[Value]): Value =
    case name
    of "count":
        if arguments.len != 1:
            fail("TypeError", "count() takes exactly one argument")
        var count = 0
        for item in receiver.tupleValue:
            if valuesEqual(item, arguments[0]):
                inc count
        return intValue(count)
    of "index":
        if arguments.len != 1:
            fail("TypeError", "index() takes exactly one argument")
        for index, item in receiver.tupleValue:
            if valuesEqual(item, arguments[0]):
                return intValue(index)
        fail("ValueError", "tuple.index(x): x not in tuple")
    else:
        fail("AttributeError", "'tuple' object has no attribute '" & name & "'")

# ---- set ---------------------------------------------------------------------

proc setContains*(receiver: Value, item: Value): bool =
    for existing in receiver.setValue:
        if valuesEqual(existing, item):
            return true
    false

proc setAdd*(receiver: var Value, item: Value) =
    if not isHashable(item):
        fail("TypeError", "unhashable type: '" & typeName(item) & "'")
    if not receiver.setContains(item):
        receiver.setValue.add(item)

proc setMethod*(receiver: var Value, name: string, arguments: seq[Value]): Value =
    case name
    of "add":
        if arguments.len != 1:
            fail("TypeError", "add() takes exactly one argument")
        setAdd(receiver, arguments[0])
        return noneValue()
    of "remove", "discard":
        if arguments.len != 1:
            fail("TypeError", name & "() takes exactly one argument")
        for index, item in receiver.setValue:
            if valuesEqual(item, arguments[0]):
                receiver.setValue.delete(index)
                return noneValue()
        if name == "remove":
            fail("KeyError", repr(arguments[0]))
        return noneValue()
    of "clear":
        if arguments.len != 0: fail("TypeError", "clear() takes no arguments")
        receiver.setValue.setLen(0)
        return noneValue()
    of "copy":
        if arguments.len != 0: fail("TypeError", "copy() takes no arguments")
        return setValue(receiver.setValue)
    of "union", "intersection", "difference":
        var others: seq[Value] = @[]
        for argument in arguments:
            if argument.kind != vkSet:
                fail("TypeError", name & "() arguments must be sets")
            others.add(argument)
        var current = receiver.setValue
        for other in others:
            case name
            of "union":
                for item in other.setValue:
                    let temporary = setValue(current)
                    if not temporary.setContains(item):
                        current.add(item)
            of "intersection":
                var next: seq[Value] = @[]
                for item in current:
                    if other.setContains(item):
                        next.add(item)
                current = next
            else:
                var next: seq[Value] = @[]
                for item in current:
                    if not other.setContains(item):
                        next.add(item)
                current = next
        return setValue(current)
    else:
        fail("AttributeError", "'set' object has no attribute '" & name & "'")

# ---- dispatch ----------------------------------------------------------------

proc callMethod*(receiver: var Value, name: string, arguments: seq[Value]): Value =
    ## Dispatches a method on a built-in value. Class attributes, bound methods
    ## and properties are handled by the interpreter itself.
    case receiver.kind
    of vkList: listMethod(receiver, name, arguments)
    of vkDict: dictMethod(receiver, name, arguments)
    of vkString: stringMethod(receiver, name, arguments)
    of vkTuple: tupleMethod(receiver, name, arguments)
    of vkSet: setMethod(receiver, name, arguments)
    else:
        fail("AttributeError", "'" & typeName(receiver) &
             "' object has no attribute '" & name & "'")
