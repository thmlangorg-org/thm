
## File access is intentionally not exposed as a THM built-in.

from builtins import registerBuiltinModule,registerBuiltinValue,registerBuiltinFunction

import ../parser/value
import ../runtime/values

registerBuiltinModule("fs")


registerBuiltinFunction("fs","read_file",proc(
    api:RootRef,
    args:seq[Value],
    kwargs:seq[tuple[name:string,value:Value]]): Value=

    if args.len < 1:
        raise newException(ValueError,"read_file except 1 argument but 0 given") 
    var text = readFile(valueToString(args[0]))

    return stringValue(text)   
)


registerBuiltinFunction("fs","write_file",proc(
    api:RootRef,
    args:seq[Value],
    kwargs:seq[tuple[name:string,value:Value]]): Value=

    if args.len < 2 and args.len > 0:
        raise newException(ValueError,"read_file except 2 argument but 1 given")
    if args.len < 1 :
        raise newException(ValueError,"read_file except 2 argument but 0 given")

    var file = valueToString(args[0])
    var content = valueToString(args[1])

    return stringValue("")   
)
