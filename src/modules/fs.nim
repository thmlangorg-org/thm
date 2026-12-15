
from builtins import registerBuiltinModule, registerBuiltinValue,registerBuiltinFunction

import ../parser/value
import os

import ../runtime/values



registerBuiltinFunction("__read__file__",proc(
    api:RootRef,
    args:seq[Value],
    kwargs:seq[tuple[name:string,value:Value]]):Value=

    if args.len < 2:
        raise newException(ValueError,"__read__file__ require 2 argument 1 filename 2 encoding")

    var texts = readFile(valueToString(args[0]))

    return stringValue(texts)


)
    
