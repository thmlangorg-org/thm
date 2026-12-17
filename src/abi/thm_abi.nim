{.emit: "#include \"thm.h\"".}

type
    ThmModule* {.importc:"thm_module", header:"thm.h",incompleteStruct.} = object
    ThmArgs* {.importc:"thm_args", header:"thm.h",incompleteStruct.} = object
    ThmValue* {.importc:"thm_value", header:"thm.h",incompleteStruct.} = object

    ThmCallBack = proc(
        module: ptr ThmModule,
        args: ptr ThmArgs
        
    ): ptr ThmValue {.cdecl.}

proc ThmFunction*(
    module:ThmModule,
    name: cstring,
    callback:ThmCallBack,
    minArgs,maxArgs: ThmArgs
): ptr ThmValue {.importc:"thm_function",nodecl.}

proc ThmInt(
    module: ptr ThmModule,
    value: clonglong
): ptr ThmValue {.importc :"thm_int",nodecl.}

proc ThmString(
    module: ptr ThmModule,
    value: cstring
): ptr ThmValue {.importc :"thm_string",nodecl.}

proc ThmArgInt(
    module: ptr ThmModule,
    args: ptr ThmArgs,
    index:cint,
    ok: ptr cint
): clonglong {.importc: "thm_arg_int",nodecl.}

proc ThmArgString(
    module: ptr ThmModule,
    args: ptr ThmArgs,
    index: cint,
    ok: ptr cint
): cstring {.importc:"thm_arg_string",nodecl.}

proc ThmError(
    module: ptr ThmModule,
    exceptionName,message: cstring
) {.importc:"thm_error",nodecl.}