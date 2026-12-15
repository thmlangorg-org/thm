from builtins import registerBuiltinModule, registerBuiltinValue

import std/os
import ../parser/value

proc registerSysModule*() =
    registerBuiltinModule("sys")
    registerBuiltinValue("sys", "version", stringValue("0.1.0"))
    # Fake command line arguments for now; replace with interpreter startup
    # arguments when THM exposes them to backend modules.
    let params = commandLineParams()
    var argv: seq[Value] = @[]
    for param in params:
        argv.add(stringValue(param))
    registerBuiltinValue("sys", "argv", listValue(argv))



