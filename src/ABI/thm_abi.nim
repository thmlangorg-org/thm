##
## Nim declarations for the public THM native-module ABI.
##
## Build a module from the repository root with:
##
##   nim c --app:lib --noMain:on --nimMainPrefix:greet \
##     --passC:-Isrc/ABI --out:greet.so greet.nim
##
## This module is intended to be imported by native Nim modules. It supplies
## opaque C handles, ABI constants, inline-helper declarations, callback types,
## and `thm_module_init` / version symbols.
##

{.emit: "#include \"src/ABI/thm.h\"".}
{.passC: "-I.".}
{.passC: "-Isrc/ABI".}

type
    ThmModule* {.importc: "thm_module", header: "src/ABI/thm.h",
                 incompleteStruct.} = object
    ThmArgs* {.importc: "thm_args", header: "src/ABI/thm.h",
               incompleteStruct.} = object
    ThmValue* {.importc: "thm_value", header: "src/ABI/thm.h",
                incompleteStruct.} = object
    ThmClass* {.importc: "thm_class", header: "src/ABI/thm.h",
                incompleteStruct.} = object

    ThmCallback* = proc(module: ptr ThmModule,
                        args: ptr ThmArgs): ptr ThmValue {.cdecl.}
    ThmModuleFinalizer* = proc(module: ptr ThmModule) {.cdecl.}

const
    THM_ABI_VERSION* = 2
    THM_ABI_MINOR* = 1

    THM_LEGACY_ABI_SUPPORTED* = 1

    THM_STATUS_OK* = 0
    THM_STATUS_ERROR* = 1
    THM_STATUS_INVALID_ARGUMENT* = 2
    THM_STATUS_TYPE_ERROR* = 3
    THM_STATUS_OVERFLOW* = 4
    THM_STATUS_INDEX_ERROR* = 5
    THM_STATUS_KEY_ERROR* = 6
    THM_STATUS_FORBIDDEN* = 7

    THM_FEATURE_ERROR_CONTEXT* = 1'u32
    THM_FEATURE_HANDLE_REFS* = 2'u32
    THM_FEATURE_CONTAINERS* = 4'u32
    THM_FEATURE_COMPARE* = 8'u32
    THM_FEATURE_EXCEPTIONS* = 16'u32
    THM_FEATURE_BINARY_DATA* = 32'u32
    THM_FEATURE_FINALIZER* = 64'u32
    THM_FEATURE_ALL* = THM_FEATURE_ERROR_CONTEXT or
        THM_FEATURE_HANDLE_REFS or THM_FEATURE_CONTAINERS or
        THM_FEATURE_COMPARE or THM_FEATURE_EXCEPTIONS or
        THM_FEATURE_BINARY_DATA or THM_FEATURE_FINALIZER

    THM_KIND_NONE* = 0
    THM_KIND_BOOL* = 1
    THM_KIND_INT* = 2
    THM_KIND_FLOAT* = 3
    THM_KIND_STRING* = 4
    THM_KIND_LIST* = 5
    THM_KIND_DICT* = 6
    THM_KIND_TUPLE* = 7
    THM_KIND_SET* = 8
    THM_KIND_CLASS* = 9
    THM_KIND_INSTANCE* = 10
    THM_KIND_FUNCTION* = 11
    THM_KIND_MODULE* = 12
    THM_KIND_OTHER* = 13
    THM_KIND_BYTES* = 14

## These variables export the version symbols required by THM_MODULE_INIT.
## They may be imported once by a native module; do not declare them again.
var thmAbiVersionSymbol* {.exportc: "thm_abi_version", dynlib.}: cint =
    cint(THM_ABI_VERSION)
var thmAbiMinorSymbol* {.exportc: "thm_abi_minor", dynlib.}: cint =
    cint(THM_ABI_MINOR)

## Module, error, and lifecycle helpers
proc thmModuleName*(module: ptr ThmModule): cstring
    {.importc: "thm_module_name", nodecl.}
proc thmSetError*(module: ptr ThmModule, exceptionName, message: cstring)
    {.importc: "thm_error", nodecl.}
proc thmError*(module: ptr ThmModule, exceptionName, message: cstring)
    {.importc: "thm_error", nodecl.}
proc thmClearError*(module: ptr ThmModule)
    {.importc: "thm_clear_error", nodecl.}
proc thmGetError*(module: ptr ThmModule, exceptionName,
                  message: ptr cstring): cint
    {.importc: "thm_get_error", nodecl.}
proc thmException*(module: ptr ThmModule, exceptionName,
                   message: cstring): ptr ThmValue
    {.importc: "thm_exception", nodecl.}
proc thmSetFinalizer*(module: ptr ThmModule, finalizer: ThmModuleFinalizer)
    {.importc: "thm_set_finalizer", nodecl.}
proc thmModuleUnload*(module: ptr ThmModule): cint
    {.importc: "thm_module_unload", nodecl.}

## Export helpers
proc thmExport*(module: ptr ThmModule, name: cstring, value: ptr ThmValue)
    {.importc: "thm_export", nodecl.}
proc thmFunction*(module: ptr ThmModule, name: cstring,
                  callback: ThmCallback, minArgs, maxArgs: cint)
    {.importc: "thm_function", nodecl.}
proc thmSource*(module: ptr ThmModule, source: cstring)
    {.importc: "thm_source", nodecl.}
proc thmTypedef*(module: ptr ThmModule, name, typeExpression: cstring)
    {.importc: "thm_typedef", nodecl.}

## Class helpers
proc thmClassNew*(module: ptr ThmModule, name, baseName: cstring): ptr ThmClass
    {.importc: "thm_class_new", nodecl.}
proc thmClassMethod*(cls: ptr ThmClass, name: cstring,
                     callback: ThmCallback, minArgs, maxArgs: cint)
    {.importc: "thm_class_method", nodecl.}
proc thmClassStaticMethod*(cls: ptr ThmClass, name: cstring,
                           callback: ThmCallback, minArgs, maxArgs: cint)
    {.importc: "thm_class_static_method", nodecl.}
proc thmClassClassMethod*(cls: ptr ThmClass, name: cstring,
                          callback: ThmCallback, minArgs, maxArgs: cint)
    {.importc: "thm_class_class_method", nodecl.}
proc thmClassProperty*(cls: ptr ThmClass, name: cstring,
                       getter, setter: ThmCallback)
    {.importc: "thm_class_property", nodecl.}
proc thmClassAttr*(cls: ptr ThmClass, name: cstring, value: ptr ThmValue)
    {.importc: "thm_class_attr", nodecl.}
proc thmClassAsValue*(cls: ptr ThmClass): ptr ThmValue
    {.importc: "thm_class_as_value", nodecl.}
proc thmExportClass*(module: ptr ThmModule, name: cstring,
                     cls: ptr ThmClass)
    {.importc: "thm_export_class", nodecl.}

## Value constructors
proc thmNone*(module: ptr ThmModule): ptr ThmValue
    {.importc: "thm_none", nodecl.}
proc thmBool*(module: ptr ThmModule, value: cint): ptr ThmValue
    {.importc: "thm_bool", nodecl.}
proc thmInt*(module: ptr ThmModule, value: clonglong): ptr ThmValue
    {.importc: "thm_int", nodecl.}
proc thmFloat*(module: ptr ThmModule, value: cdouble): ptr ThmValue
    {.importc: "thm_float", nodecl.}
proc thmString*(module: ptr ThmModule, value: cstring): ptr ThmValue
    {.importc: "thm_string", nodecl.}
proc thmData*(module: ptr ThmModule, data: pointer,
              length: csize_t): ptr ThmValue
    {.importc: "thm_data", nodecl.}
proc thmBytes*(module: ptr ThmModule, value: ptr ThmValue,
               length: ptr csize_t): pointer
    {.importc: "thm_bytes", nodecl.}
proc thmList*(module: ptr ThmModule): ptr ThmValue
    {.importc: "thm_list", nodecl.}
proc thmListAppend*(module: ptr ThmModule, list,
                    item: ptr ThmValue): cint
    {.importc: "thm_list_append", nodecl.}
proc thmListGet*(module: ptr ThmModule, list: ptr ThmValue,
                 index: cint): ptr ThmValue
    {.importc: "thm_list_get", nodecl.}
proc thmListSet*(module: ptr ThmModule, list: ptr ThmValue,
                 index: cint, item: ptr ThmValue): cint
    {.importc: "thm_list_set", nodecl.}
proc thmDict*(module: ptr ThmModule): ptr ThmValue
    {.importc: "thm_dict", nodecl.}
proc thmDictSet*(module: ptr ThmModule, dict, key,
                 value: ptr ThmValue): cint
    {.importc: "thm_dict_set", nodecl.}
proc thmDictGet*(module: ptr ThmModule, dict,
                 key: ptr ThmValue): ptr ThmValue
    {.importc: "thm_dict_get", nodecl.}
proc thmDictGetItem*(module: ptr ThmModule, dict,
                     key: ptr ThmValue): ptr ThmValue
    {.importc: "thm_dict_get_item", nodecl.}
proc thmTuple*(module: ptr ThmModule, count: cint,
               items: ptr ptr ThmValue): ptr ThmValue
    {.importc: "thm_tuple", nodecl.}

## Value inspection and lifecycle
proc thmKindOf*(module: ptr ThmModule,
                value: ptr ThmValue): cint
    {.importc: "thm_kind_of", nodecl.}
proc thmAsInt*(module: ptr ThmModule, value: ptr ThmValue,
               ok: ptr cint): clonglong
    {.importc: "thm_as_int", nodecl.}
proc thmAsFloat*(module: ptr ThmModule, value: ptr ThmValue,
                 ok: ptr cint): cdouble
    {.importc: "thm_as_float", nodecl.}
proc thmAsBool*(module: ptr ThmModule, value: ptr ThmValue,
                ok: ptr cint): cint
    {.importc: "thm_as_bool", nodecl.}
proc thmAsString*(module: ptr ThmModule, value: ptr ThmValue,
                  ok: ptr cint): cstring
    {.importc: "thm_as_string", nodecl.}
proc thmRepr*(module: ptr ThmModule, value: ptr ThmValue): cstring
    {.importc: "thm_repr", nodecl.}
proc thmTypeName*(module: ptr ThmModule, value: ptr ThmValue): cstring
    {.importc: "thm_type_name", nodecl.}
proc thmCompare*(module: ptr ThmModule, left,
                 right: ptr ThmValue): cint
    {.importc: "thm_compare", nodecl.}
proc thmAsList*(module: ptr ThmModule, value: ptr ThmValue): ptr ThmValue
    {.importc: "thm_as_list", nodecl.}
proc thmAsDict*(module: ptr ThmModule, value: ptr ThmValue): ptr ThmValue
    {.importc: "thm_as_dict", nodecl.}
proc thmValueRetain*(module: ptr ThmModule,
                     value: ptr ThmValue): cint
    {.importc: "thm_value_retain", nodecl.}
proc thmValueRelease*(module: ptr ThmModule,
                      value: ptr ThmValue): cint
    {.importc: "thm_value_release", nodecl.}

## Callback arguments
proc thmArgsCount*(module: ptr ThmModule, args: ptr ThmArgs): cint
    {.importc: "thm_args_count", nodecl.}
proc thmArgsAt*(module: ptr ThmModule, args: ptr ThmArgs,
                index: cint): ptr ThmValue
    {.importc: "thm_args_at", nodecl.}
proc thmArgsReceiver*(module: ptr ThmModule,
                      args: ptr ThmArgs): ptr ThmValue
    {.importc: "thm_args_receiver", nodecl.}
proc thmArgsKeywordCount*(module: ptr ThmModule,
                          args: ptr ThmArgs): cint
    {.importc: "thm_args_keyword_count", nodecl.}
proc thmArgsKeywordName*(module: ptr ThmModule, args: ptr ThmArgs,
                         index: cint): cstring
    {.importc: "thm_args_keyword_name", nodecl.}
proc thmArgsKeywordValue*(module: ptr ThmModule, args: ptr ThmArgs,
                          index: cint): ptr ThmValue
    {.importc: "thm_args_keyword_value", nodecl.}

## Convenience argument accessors
proc thmArgInt*(module: ptr ThmModule, args: ptr ThmArgs,
                index: cint, ok: ptr cint): clonglong
    {.importc: "thm_arg_int", nodecl.}
proc thmArgFloat*(module: ptr ThmModule, args: ptr ThmArgs,
                  index: cint, ok: ptr cint): cdouble
    {.importc: "thm_arg_float", nodecl.}
proc thmArgString*(module: ptr ThmModule, args: ptr ThmArgs,
                   index: cint, ok: ptr cint): cstring
    {.importc: "thm_arg_string", nodecl.}
