from builtins import registerBuiltinModule, registerBuiltinValue

import ../parser/value

proc registerSysModule*(arguments: openArray[string] = []) =
    registerBuiltinModule("sys")
    registerBuiltinValue("sys", "version", stringValue("0.1.0"))
    var argv: seq[Value] = @[]
    for argument in arguments:
        argv.add(stringValue(argument))
    registerBuiltinValue("sys", "argv", listValue(argv))



