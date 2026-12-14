from ../parser/ast import Value, ValueKind, intValue, floatValue, stringValue,
    boolValue, noneValue

proc builtinNames*(): seq[string] =
    @["write", "print", "len", "str", "isinstance", "range"]

proc builtinLen*(arguments: seq[Value]): Value =
    if arguments.len != 1:
        raise newException(ValueError, "len expects one argument")
    case arguments[0].kind
    of vkString:
        intValue(arguments[0].stringValue.len)
    of vkList:
        intValue(arguments[0].listValue.len)
    of vkDict:
        intValue(arguments[0].dictValue.len)
    of vkTuple:
        intValue(arguments[0].tupleValue.len)
    of vkSet:
        intValue(arguments[0].setValue.len)
    else:
        raise newException(ValueError, "len requires a sized value")

proc builtinIsInstance*(arguments: seq[Value]): Value =
    if arguments.len != 2:
        raise newException(ValueError, "isinstance expects two arguments")
    boolValue(arguments[0].kind == arguments[1].kind)
