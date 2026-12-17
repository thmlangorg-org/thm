#
# Native module ABI for Thm.
#
# Native libraries (`.so` on Linux, `.dll` on Windows, `.dylib` on macOS)
# implement the C entry point declared in `thm.h`:
#
#     int thm_module_init(thm_module *module);
#
# The host passes a `thm_module` whose `api` field points at a table of C
# function pointers (`thm_api`). See create.native.extension.md.
#
import std/tables
import std/strutils

import ../parser/value
import ../runtime/values

const THM_ABI_VERSION* = 2
const THM_ABI_MINOR* = 0

# Feature bits reported through `api->features`.
const
    THM_FEATURE_BASE* = 1'u32
    THM_FEATURE_ERROR_CONTEXT* = 2'u32
    THM_FEATURE_VALUE_LIFECYCLE* = 4'u32
    THM_FEATURE_CONTAINERS* = 8'u32
    THM_FEATURE_BYTES* = 16'u32
    THM_FEATURE_FINALIZER* = 32'u32
    THM_FEATURE_ALL* = 1'u32 or 2'u32 or 4'u32 or 8'u32 or 16'u32 or 32'u32

const
    THM_STATUS_OK* = cint(0)
    THM_STATUS_ERROR* = cint(1)
    THM_STATUS_INVALID_ARGUMENT* = cint(2)
    THM_STATUS_TYPE_ERROR* = cint(3)
    THM_STATUS_OVERFLOW* = cint(4)
    THM_STATUS_INDEX_ERROR* = cint(5)
    THM_STATUS_KEY_ERROR* = cint(6)
    THM_STATUS_FORBIDDEN* = cint(7)

# ---- value kind constants (must match the `thm_kind` enum in thm.h) ---------
const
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

type
    # ---- C ABI types (must match thm.h) ------------------------------------
    ThmModuleC* = object
        api*: pointer
        host*: pointer

    ## Matches `struct thm_class { const thm_api *api; void *host; }` in thm.h.
    ThmClassC* = object
        api*: pointer
        host*: pointer

    ThmArgsC* = object
        host*: pointer

    ThmModuleHandle* = ptr ThmModuleC
    ThmArgsHandle* = ptr ThmArgsC
    ThmValueHandle* = pointer
    ThmClassHandle* = ptr ThmClassC

    # Callback signature: `thm_value *fn(thm_module *, thm_args *)`
    ThmCFunction* = proc(module: ThmModuleHandle, args: ThmArgsHandle): ThmValueHandle {.cdecl.}
    ThmModuleFinalizer* = proc(module: ThmModuleHandle) {.cdecl.}
    ThmModuleInitProc* = proc(module: ThmModuleHandle): cint {.cdecl.}

    # ---- per-call error context --------------------------------------------
    CallContext = ref object
        errorName: string
        errorMessage: string

    NativeArgsObj = ref object
        receiver: Value
        hasReceiver: bool
        arguments: seq[Value]
        keywords: seq[tuple[name: string, value: Value]]

    ValueSlot = ref object
        value: Value
        refs: int
        released: bool
        owner: ThmModuleBuilder   # module that created the handle (nil = host)
        reprCache: cstring
        typeCache: cstring

    NativeClassObj = ref object
        klass: ClassObj
        module: ThmModuleBuilder

    ThmModuleBuilder* = ref object
        ## One native module: its builder state, exports and lifecycle.
        name*: string
        path*: string
        exports*: OrderedTable[string, Value]
        classes*: seq[ClassObj]
        typeAliases*: OrderedTable[string, string]
        sources*: seq[string]
        ## Error recorded during `thm_module_init` (or an API call made
        ## outside any callback).
        pendingErrorName*: string
        pendingErrorMessage*: string
        lookup*: proc(name: string): Value
        ## The `thm_module` handle passed to `thm_module_init`.
        modulePtr: ThmModuleHandle
        ownerThread: int
        contexts: seq[CallContext]
        finalizer: ThmModuleFinalizer
        finalized: bool
        unloaded: bool
        ownedHandles: seq[ThmValueHandle]
        libHandle: pointer
        unloadLibProc: proc(lib: pointer)
        active: bool

    ThmApi* = object
        # ABI 1 prefix
        abi_version*: cint
        module_name*: proc(m: ThmModuleHandle): cstring {.cdecl.}
        set_error*: proc(m: ThmModuleHandle, exception_name, message: cstring) {.cdecl.}
        export_value*: proc(m: ThmModuleHandle, name: cstring, value: ThmValueHandle) {.cdecl.}
        export_function*: proc(m: ThmModuleHandle, name: cstring, fn: ThmCFunction,
                               min_args, max_args: cint) {.cdecl.}
        export_source*: proc(m: ThmModuleHandle, source: cstring) {.cdecl.}
        export_type*: proc(m: ThmModuleHandle, name, type_expression: cstring) {.cdecl.}
        class_new*: proc(m: ThmModuleHandle, name, base_name: cstring): ThmClassHandle {.cdecl.}
        class_method*: proc(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                            min_args, max_args: cint) {.cdecl.}
        class_static_method*: proc(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                                   min_args, max_args: cint) {.cdecl.}
        class_class_method*: proc(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                                  min_args, max_args: cint) {.cdecl.}
        class_property*: proc(cls: ThmClassHandle, name: cstring, getter, setter: ThmCFunction) {.cdecl.}
        class_attribute*: proc(cls: ThmClassHandle, name: cstring, value: ThmValueHandle) {.cdecl.}
        class_value*: proc(cls: ThmClassHandle): ThmValueHandle {.cdecl.}
        export_class*: proc(m: ThmModuleHandle, name: cstring, cls: ThmClassHandle) {.cdecl.}
        value_none*: proc(): ThmValueHandle {.cdecl.}
        value_bool*: proc(value: cint): ThmValueHandle {.cdecl.}
        value_int*: proc(value: int64): ThmValueHandle {.cdecl.}
        value_float*: proc(value: cdouble): ThmValueHandle {.cdecl.}
        value_string*: proc(value: cstring): ThmValueHandle {.cdecl.}
        value_list_new*: proc(): ThmValueHandle {.cdecl.}
        list_append*: proc(list, item: ThmValueHandle): cint {.cdecl.}
        value_dict_new*: proc(): ThmValueHandle {.cdecl.}
        dict_set*: proc(dict, key, value: ThmValueHandle): cint {.cdecl.}
        value_tuple_new*: proc(count: cint, items: ptr ThmValueHandle): ThmValueHandle {.cdecl.}
        value_kind*: proc(value: ThmValueHandle): cint {.cdecl.}
        value_as_int*: proc(value: ThmValueHandle, ok: ptr cint): int64 {.cdecl.}
        value_as_float*: proc(value: ThmValueHandle, ok: ptr cint): cdouble {.cdecl.}
        value_as_bool*: proc(value: ThmValueHandle, ok: ptr cint): cint {.cdecl.}
        value_as_string*: proc(value: ThmValueHandle, ok: ptr cint): cstring {.cdecl.}
        args_count*: proc(args: ThmArgsHandle): cint {.cdecl.}
        args_at*: proc(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.}
        args_receiver*: proc(args: ThmArgsHandle): ThmValueHandle {.cdecl.}
        args_keyword_count*: proc(args: ThmArgsHandle): cint {.cdecl.}
        args_keyword_name*: proc(args: ThmArgsHandle, index: cint): cstring {.cdecl.}
        args_keyword_value*: proc(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.}
        # ABI 2 additions
        abi_minor*: cint
        size*: csize_t
        features*: cuint
        clear_error*: proc(m: ThmModuleHandle) {.cdecl.}
        get_error*: proc(m: ThmModuleHandle, exception_name: ptr cstring,
                         message: ptr cstring): cint {.cdecl.}
        value_as_list*: proc(value: ThmValueHandle): ThmValueHandle {.cdecl.}
        value_as_dict*: proc(value: ThmValueHandle): ThmValueHandle {.cdecl.}
        list_get*: proc(list: ThmValueHandle, index: cint): ThmValueHandle {.cdecl.}
        list_set*: proc(list: ThmValueHandle, index: cint, item: ThmValueHandle): cint {.cdecl.}
        dict_get*: proc(dict, key: ThmValueHandle): ThmValueHandle {.cdecl.}
        dict_get_item*: proc(dict, key: ThmValueHandle): ThmValueHandle {.cdecl.}
        value_repr*: proc(value: ThmValueHandle): cstring {.cdecl.}
        value_type_name*: proc(value: ThmValueHandle): cstring {.cdecl.}
        value_compare*: proc(left, right: ThmValueHandle): cint {.cdecl.}
        value_retain*: proc(value: ThmValueHandle): cint {.cdecl.}
        value_release*: proc(value: ThmValueHandle): cint {.cdecl.}
        make_exception*: proc(m: ThmModuleHandle, exception_name, message: cstring): ThmValueHandle {.cdecl.}
        value_data*: proc(data: pointer, length: csize_t): ThmValueHandle {.cdecl.}
        value_bytes*: proc(value: ThmValueHandle, length: ptr csize_t): pointer {.cdecl.}
        set_finalizer*: proc(m: ThmModuleHandle, finalizer: ThmModuleFinalizer) {.cdecl.}
        module_unload*: proc(m: ThmModuleHandle): cint {.cdecl.}

# ---- host registries -----------------------------------------------------------
#
# Handles are opaque, monotonically numbered tokens (never dereferenced by the
# host) validated through these tables, so a stale, foreign or double-released
# handle can never be dereferenced. Class and module handles are real C structs
# because the inline helpers in thm.h read their `api` field; they are kept
# alive for the process lifetime and validated through `liveClassPtrs` /
# `liveModulePtrs`.

var valueSlots = initTable[ThmValueHandle, ValueSlot]()
var nextValueHandle: uint = 0x10000
var classSlots = initTable[ThmClassHandle, NativeClassObj]()
var liveClassPtrs: seq[ThmClassHandle] = @[]
var liveModulePtrs: seq[ThmModuleHandle] = @[]
var liveBuilders: seq[ThmModuleBuilder] = @[]
var liveArgs = initTable[ThmArgsHandle, NativeArgsObj]()
var liveStrings: seq[string] = @[]
var liveClasses: seq[NativeClassObj] = @[]
var builderStack {.threadvar.}: seq[ThmModuleBuilder]

## Module whose callback (or init) is running on this thread; lets API
## functions without a module handle report errors in the right context.
var currentModuleBuilder {.threadvar.}: ThmModuleBuilder

## Hook installed by the interpreter so native code can create exception
## values backed by the real built-in exception classes.
var exceptionLookup*: proc(name: string): Value = nil

proc moduleOf(m: ThmModuleHandle): ThmModuleBuilder

proc currentApiBuilder(): ThmModuleBuilder =
    ## The module whose callback/init is currently running on this thread
    ## (used by API functions that do not take a module handle).
    if builderStack.len > 0:
        return builderStack[^1]
    currentModuleBuilder

proc valueSlot(handle: ThmValueHandle): ValueSlot =
    if handle != nil and valueSlots.hasKey(handle):
        let slot = valueSlots[handle]
        if not slot.released:
            return slot
    nil

proc ownerForNewHandle(): ThmModuleBuilder =
    let builder = currentApiBuilder()
    if builder != nil and not builder.unloaded:
        builder
    else:
        nil

proc valueOf(handle: ThmValueHandle): Value =
    let slot = valueSlot(handle)
    if slot == nil:
        return noneValue()
    slot.value

proc isValidValue(handle: ThmValueHandle): bool =
    valueSlot(handle) != nil

proc internString(text: string): cstring =
    ## Keeps a host-owned C string alive for the process lifetime (used for
    ## repr/type-name caches and error messages).
    liveStrings.add(text)
    cstring(liveStrings[^1])

proc newValueHandle(value: Value, owner: ThmModuleBuilder = nil): ThmValueHandle =
    let actualOwner = if owner != nil: owner else: ownerForNewHandle()
    let handle = cast[ThmValueHandle](nextValueHandle)
    nextValueHandle += 8
    valueSlots[handle] = ValueSlot(value: value, refs: 1, released: false,
                                   owner: actualOwner)
    if actualOwner != nil and not actualOwner.unloaded:
        actualOwner.ownedHandles.add(handle)
    handle

proc moduleOf(m: ThmModuleHandle): ThmModuleBuilder =
    if m == nil or m.host == nil:
        return nil
    cast[ThmModuleBuilder](m.host)

proc classOf(cls: ThmClassHandle): NativeClassObj =
    if cls == nil or not classSlots.hasKey(cls):
        return nil
    classSlots[cls]

proc argsContext(args: ThmArgsHandle): NativeArgsObj =
    if args == nil or not liveArgs.hasKey(args):
        return nil
    liveArgs[args]

proc threadMatches(builder: ThmModuleBuilder): bool =
    ## Single-threaded runtime contract: only the importing thread may call in.
    builder == nil or getThreadId() == builder.ownerThread

# ---- error context -----------------------------------------------------------
#
# Each callback invocation pushes its own CallContext. `thm_error` writes to
# the top context, so nested callbacks never clobber each other and a failed
# call never leaks its error into a later call. Outside any callback (during
# `thm_module_init`) errors go to the builder's pending error fields.

proc currentContext(builder: ThmModuleBuilder): CallContext =
    if builder != nil and builder.contexts.len > 0:
        return builder.contexts[^1]
    nil

proc setErrorRaw(builder: ThmModuleBuilder, exceptionName, message: string) =
    if builder == nil:
        return
    let context = currentContext(builder)
    if context != nil:
        context.errorName = exceptionName
        context.errorMessage = message
    else:
        builder.pendingErrorName = exceptionName
        builder.pendingErrorMessage = message

proc clearErrorRaw(builder: ThmModuleBuilder) =
    if builder == nil:
        return
    let context = currentContext(builder)
    if context != nil:
        context.errorName = ""
        context.errorMessage = ""
    else:
        builder.pendingErrorName = ""
        builder.pendingErrorMessage = ""

proc hasErrorRaw(builder: ThmModuleBuilder): bool =
    if builder == nil:
        return false
    let context = currentContext(builder)
    if context != nil:
        return context.errorName.len > 0 or context.errorMessage.len > 0
    builder.pendingErrorName.len > 0 or builder.pendingErrorMessage.len > 0

proc errorFromException(error: ref Exception): tuple[name, message: string] =
    ## Convert a Nim exception raised inside an ABI function into a Thm
    ## error name/message. Tagged ValueError ("Name\0message") keeps its name.
    if error of ValueError:
        let parts = error.msg.split('\0', maxsplit = 1)
        if parts.len == 2:
            return (parts[0], parts[1])
        return ("RuntimeError", error.msg)
    if error of IOError:
        return ("RuntimeError", error.msg)
    ("RuntimeError", error.msg)

proc recordException(m: ThmModuleHandle, error: ref Exception) =
    let builder = moduleOf(m)
    if builder == nil:
        return
    let (name, message) = errorFromException(error)
    setErrorRaw(builder, name, message)

proc failThm(exceptionName, message: string) {.noreturn.} =
    ## Tagged ValueError: the interpreter turns it into a Thm exception with
    ## the given class name (`rethrow` in interpreter/core.nim).
    raise newException(ValueError, exceptionName & '\0' & message)

template abiBody(m: ThmModuleHandle, body: untyped) =
    ## Exception boundary for every exported C ABI entry point that receives
    ## a module handle: no Nim exception may unwind through a C caller. Also
    ## enforces the single-thread rule and tracks the active module. The body
    ## assigns `result`; a C-level proc never falls through without one.
    let abiModule = m
    block:
        var abiBuilder: ThmModuleBuilder = nil
        var abiPushed = false
        try:
            if abiModule != nil:
                abiBuilder = moduleOf(abiModule)
                if abiBuilder != nil and not threadMatches(abiBuilder):
                    setErrorRaw(abiBuilder, "RuntimeError",
                        "native ABI called from a different thread")
                    return
                if abiBuilder != nil:
                    builderStack.add(abiBuilder)
                    abiPushed = true
            body
        except Exception as error:
            recordException(abiModule, error)
            return
        finally:
            if abiPushed and builderStack.len > 0 and
                    builderStack[^1] == abiBuilder:
                builderStack.setLen(builderStack.len - 1)

template abiVoid(body: untyped) =
    ## Boundary for exported functions returning void.
    try:
        body
    except Exception:
        discard

template abiBodyNoModule(body: untyped) =
    ## Boundary for functions that do not receive a module handle.
    try:
        body
    except Exception:
        return

# ---- value helpers -----------------------------------------------------------

proc valueKindOf(value: Value): cint =
    case value.kind
    of vkNone: cint(THM_KIND_NONE)
    of vkBool: cint(THM_KIND_BOOL)
    of vkInt: cint(THM_KIND_INT)
    of vkFloat: cint(THM_KIND_FLOAT)
    of vkString: cint(THM_KIND_STRING)
    of vkList: cint(THM_KIND_LIST)
    of vkDict: cint(THM_KIND_DICT)
    of vkTuple: cint(THM_KIND_TUPLE)
    of vkSet: cint(THM_KIND_SET)
    of vkClass: cint(THM_KIND_CLASS)
    of vkInstance: cint(THM_KIND_INSTANCE)
    of vkFunction, vkNative, vkBoundMethod, vkProperty: cint(THM_KIND_FUNCTION)
    of vkModule: cint(THM_KIND_MODULE)
    of vkGenerator: cint(THM_KIND_OTHER)

proc compareValues(left, right: Value): int =
    ## Total ordering exposed through thm_compare: kind order first
    ## (THM_KIND_* numbering), then natural comparison within a kind.
    let leftKind = valueKindOf(left)
    let rightKind = valueKindOf(right)
    if leftKind != rightKind:
        return cmp(leftKind, rightKind)
    case left.kind
    of vkNone: 0
    of vkBool: cmp(ord(left.boolValue), ord(right.boolValue))
    of vkInt: cmp(left.intValue, right.intValue)
    of vkFloat:
        if left.floatValue != left.floatValue: return (if right.floatValue != right.floatValue: 0 else: -1)
        if right.floatValue != right.floatValue: return 1
        cmp(left.floatValue, right.floatValue)
    of vkString: cmp(left.stringValue, right.stringValue)
    of vkList:
        let a = left.listValue
        let b = right.listValue
        for index in 0 ..< min(a.len, b.len):
            let order = compareValues(a[index], b[index])
            if order != 0: return order
        cmp(a.len, b.len)
    of vkTuple:
        let a = left.tupleValue
        let b = right.tupleValue
        for index in 0 ..< min(a.len, b.len):
            let order = compareValues(a[index], b[index])
            if order != 0: return order
        cmp(a.len, b.len)
    else:
        if sameIdentity(left, right): return 0
        cmp(repr(left), repr(right))

# ---- callback plumbing --------------------------------------------------------
#
# Every exported C callback (module function, class method, static/class
# method, property getter/setter) is a `NativeObj` whose Nim `fn` closes over
# a `NativeCallbackContext`. Normal function/method callbacks take their
# receiver from the interpreter-side `currentNativeReceiver` slot set by
# `invokeNativeMethod`; property callbacks have the instance as positional
# argument 0 and route it through the same dispatch helper.

type
    NativeCallbackContext* = ref object
        builder: ThmModuleBuilder
        modulePtr: ThmModuleHandle
        callback: ThmCFunction
        name: string
        minArgs, maxArgs: int
        isMethod, isStatic, isClassMethod: bool
        ## property callbacks: receiver comes from positional argument 0
        isProperty: bool

var currentNativeReceiver* {.threadvar.}: Value
var hasCurrentNativeReceiver* {.threadvar.}: bool

proc setNativeReceiver*(receiver: Value, active: bool) =
    ## Called by the interpreter around `invokeNativeMethod`.
    currentNativeReceiver = receiver
    hasCurrentNativeReceiver = active

proc apiTablePointer(): pointer

proc newModulePtr(builder: ThmModuleBuilder): ThmModuleHandle =
    let modulePtr = cast[ThmModuleHandle](alloc0(sizeof(ThmModuleC)))
    modulePtr.api = apiTablePointer()
    modulePtr.host = cast[pointer](builder)
    liveModulePtrs.add(modulePtr)
    modulePtr

proc dispatchNative(context: NativeCallbackContext, receiver: Value,
                    hasReceiver: bool, arguments: seq[Value],
                    keywords: seq[tuple[name: string, value: Value]]): Value =
    ## Shared dispatch path for functions, methods and properties: argument
    ## validation, per-call error context, receiver save/restore with
    ## try/finally, exception boundary and error propagation.
    let argCount = arguments.len
    if context.minArgs >= 0 and argCount < context.minArgs:
        failThm("TypeError", context.name & "() expects at least " &
                $context.minArgs & " argument(s), got " & $argCount)
    if context.maxArgs >= 0 and argCount > context.maxArgs:
        failThm("TypeError", context.name & "() expects at most " &
                $context.maxArgs & " argument(s), got " & $argCount)
    var nativeArgs = NativeArgsObj(arguments: arguments, keywords: keywords,
                                   receiver: receiver, hasReceiver: hasReceiver)
    var argsC = ThmArgsC(host: cast[pointer](nativeArgs))
    var argsHandle: ThmArgsHandle = addr argsC
    liveArgs[argsHandle] = nativeArgs
    let callContext = CallContext()
    let savedReceiver = currentNativeReceiver
    let savedHasReceiver = hasCurrentNativeReceiver
    currentNativeReceiver = noneValue()
    hasCurrentNativeReceiver = false
    var returned: ThmValueHandle = nil
    var callbackError: ref Exception = nil
    context.builder.contexts.add(callContext)
    let savedBuilder = currentModuleBuilder
    currentModuleBuilder = context.builder
    try:
        returned = context.callback(context.modulePtr, argsHandle)
    except Exception as error:
        ## Boundary: a Nim exception from the native callback never escapes.
        callbackError = error
    finally:
        if context.builder.contexts.len > 0 and
                context.builder.contexts[^1] == callContext:
            context.builder.contexts.setLen(context.builder.contexts.len - 1)
        currentNativeReceiver = savedReceiver
        hasCurrentNativeReceiver = savedHasReceiver
        currentModuleBuilder = savedBuilder
        liveArgs.del(argsHandle)
    if callbackError != nil:
        let (name, message) = errorFromException(callbackError)
        failThm(name, message)
    if callContext.errorName.len > 0 or callContext.errorMessage.len > 0:
        let exceptionName = if callContext.errorName.len > 0: callContext.errorName
                            else: "RuntimeError"
        let message = if callContext.errorMessage.len > 0: callContext.errorMessage
                      else: "native module error"
        failThm(exceptionName, message)
    if returned == nil:
        failThm("RuntimeError", "native function '" & context.name &
                "' returned NULL without setting an error")
    if not isValidValue(returned):
        failThm("RuntimeError", "native function '" & context.name &
                "' returned an invalid or released value handle")
    valueOf(returned)

proc makeCallbackObject(builder: ThmModuleBuilder, name: string, fn: ThmCFunction,
                        minArgs, maxArgs: int,
                        isMethod, isStatic, isClassMethod: bool): Value =
    let modulePtr = builder.modulePtr
    let context = NativeCallbackContext(builder: builder, modulePtr: modulePtr,
        callback: fn, name: name, minArgs: minArgs, maxArgs: maxArgs,
        isMethod: isMethod, isStatic: isStatic, isClassMethod: isClassMethod)
    proc wrapper(interpreter: RootRef, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]]): Value =
        var receiver = noneValue()
        var hasReceiver = false
        if context.isMethod and hasCurrentNativeReceiver:
            receiver = currentNativeReceiver
            hasReceiver = true
        dispatchNative(context, receiver, hasReceiver, arguments, keywords)
    nativeValue(NativeObj(name: name, fn: wrapper, isMethod: isMethod,
                          isStatic: isStatic, isClassMethod: isClassMethod))

proc makePropertyCallback(builder: ThmModuleBuilder, label: string,
                          fn: ThmCFunction, minArgs, maxArgs: int): Value =
    ## Property getter/setter follow the same dispatch and cleanup path as
    ## ordinary callbacks: receiver is positional argument 0, the remaining
    ## positional arguments are the user's, and keyword arguments are rejected.
    let context = NativeCallbackContext(builder: builder,
        modulePtr: builder.modulePtr, callback: fn, name: label,
        minArgs: minArgs, maxArgs: maxArgs, isMethod: true, isStatic: false,
        isClassMethod: false, isProperty: true)
    proc wrapper(interpreter: RootRef, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]]): Value =
        var receiver = noneValue()
        var hasReceiver = false
        var userArguments: seq[Value] = @[]
        if arguments.len > 0:
            receiver = arguments[0]
            hasReceiver = true
            if arguments.len > 1:
                userArguments = arguments[1 .. ^1]
        ## Properties accept no keyword arguments.
        if keywords.len > 0:
            let keyword = keywords[0].name
            failThm("TypeError", context.name & "() got an unexpected keyword argument '" &
                    keyword & "'")
        dispatchNative(context, receiver, hasReceiver, userArguments, @[])
    nativeValue(NativeObj(name: label, fn: wrapper, isMethod: false,
                          isStatic: false, isClassMethod: false))

# ---- ABI function implementations --------------------------------------------
# Field order here MUST match the `thm_api` struct in thm.h.

proc runFinalizer(builder: ThmModuleBuilder)

proc apiModuleName(m: ThmModuleHandle): cstring {.cdecl.} =
    abiBody(m):
        let builder = moduleOf(m)
        result = if builder == nil: cstring("") else: cstring(builder.name)

proc apiSetError(m: ThmModuleHandle, exceptionName, message: cstring) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil:
            setErrorRaw(builder,
                        if exceptionName == nil: "" else: $exceptionName,
                        if message == nil: "" else: $message)

proc apiClearError(m: ThmModuleHandle) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil:
            clearErrorRaw(builder)

proc apiGetError(m: ThmModuleHandle, exceptionName, message: ptr cstring): cint {.cdecl.} =
    abiBody(m):
        result = cint(0)
        let builder = moduleOf(m)
        if builder == nil:
            return
        let context = currentContext(builder)
        var name, text: string
        if context != nil:
            name = context.errorName
            text = context.errorMessage
        else:
            name = builder.pendingErrorName
            text = builder.pendingErrorMessage
        if exceptionName != nil:
            exceptionName[] = if name.len > 0: internString(name) else: nil
        if message != nil:
            message[] = if text.len > 0: internString(text) else: nil
        result = if name.len > 0 or text.len > 0: cint(1) else: cint(0)

proc apiExportValue(m: ThmModuleHandle, name: cstring, value: ThmValueHandle) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil and name != nil and threadMatches(builder):
            if value != nil and not isValidValue(value):
                setErrorRaw(builder, "ValueError",
                            "export_value: invalid or released value handle")
                return
            builder.exports[$name] = valueOf(value)

proc apiExportFunction(m: ThmModuleHandle, name: cstring, fn: ThmCFunction,
                       minArgs, maxArgs: cint) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil and name != nil and fn != nil and threadMatches(builder):
            builder.exports[$name] = makeCallbackObject(builder, $name, fn,
                int(minArgs), int(maxArgs), false, false, false)

proc apiExportSource(m: ThmModuleHandle, source: cstring) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil and source != nil and threadMatches(builder):
            builder.sources.add($source)

proc apiExportType(m: ThmModuleHandle, name, typeExpression: cstring) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil and name != nil and typeExpression != nil and
                threadMatches(builder):
            builder.typeAliases[$name] = $typeExpression

proc resolveBase(builder: ThmModuleBuilder, baseName: string): Value =
    ## Base classes are resolved in the module's exports, then among classes
    ## already created by this module (so a base does not have to be exported
    ## before a derived class), then through the interpreter lookup.
    if baseName in builder.exports:
        let found = builder.exports[baseName]
        if found.kind == vkClass:
            return found
    for klass in builder.classes:
        if klass.name == baseName:
            return classValue(klass)
    if builder.lookup != nil:
        let found = builder.lookup(baseName)
        if found.kind == vkClass:
            return found
    noneValue()

proc apiClassNew(m: ThmModuleHandle, name, baseName: cstring): ThmClassHandle {.cdecl.} =
    abiBody(m):
        result = nil
        let builder = moduleOf(m)
        if builder == nil or name == nil:
            return
        let className = $name
        var bases: seq[Value] = @[]
        if baseName != nil and baseName.len > 0:
            for raw in ($baseName).split(','):
                let base = raw.strip()
                if base.len == 0:
                    continue
                let resolved = resolveBase(builder, base)
                if resolved.kind != vkClass:
                    setErrorRaw(builder, "TypeError",
                        "native class '" & className & "' has an unknown base class '" &
                        base & "'")
                    return
                bases.add(resolved)
        let classPlaceholder = ClassObj(name: className, bases: bases,
                                        generics: @[],
                                        attrs: initTable[string, Value](),
                                        properties: initTable[string, PropertyObj](),
                                        mro: @[])
        let classObject = classValue(classPlaceholder)
        ## Same C3 linearization as Thm source classes; an inconsistent
        ## hierarchy is rejected with a clear TypeError.
        let linearized = computeC3Mro(classObject, bases)
        if not linearized.ok:
            setErrorRaw(builder, "TypeError",
                "cannot create a consistent method resolution order for native class '" &
                className & "'")
            return
        classPlaceholder.mro = linearized.mro
        for base in bases:
            if base.classValue.isException:
                classPlaceholder.isException = true
                classPlaceholder.parentException = base.classValue.name
                break
        builder.classes.add(classPlaceholder)
        let handle = NativeClassObj(klass: classPlaceholder, module: builder)
        liveClasses.add(handle)
        let classC = cast[ThmClassHandle](alloc0(sizeof(ThmClassC)))
        classC.api = apiTablePointer()
        classC.host = cast[pointer](handle)
        liveClassPtrs.add(classC)
        classSlots[classC] = handle
        result = classC

proc apiClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                    minArgs, maxArgs: cint) {.cdecl.} =
    abiVoid:
        let holder = classOf(cls)
        if holder != nil and name != nil and fn != nil and
                threadMatches(holder.module):
            holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
                int(minArgs), int(maxArgs), true, false, false)

proc apiClassStaticMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                          minArgs, maxArgs: cint) {.cdecl.} =
    abiVoid:
        let holder = classOf(cls)
        if holder != nil and name != nil and fn != nil and
                threadMatches(holder.module):
            holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
                int(minArgs), int(maxArgs), false, true, false)

proc apiClassClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                         minArgs, maxArgs: cint) {.cdecl.} =
    abiVoid:
        let holder = classOf(cls)
        if holder != nil and name != nil and fn != nil and
                threadMatches(holder.module):
            holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
                int(minArgs), int(maxArgs), true, false, true)

proc apiClassProperty(cls: ThmClassHandle, name: cstring, getter, setter: ThmCFunction) {.cdecl.} =
    abiVoid:
        let holder = classOf(cls)
        if holder != nil and name != nil and threadMatches(holder.module):
            let propertyName = $name
            var prop = PropertyObj(getter: noneValue(), setter: noneValue(),
                                   deleter: noneValue())
            if getter != nil:
                prop.getter = makePropertyCallback(holder.module,
                    propertyName & ".get", getter, 0, 0)
            if setter != nil:
                prop.setter = makePropertyCallback(holder.module,
                    propertyName & ".set", setter, 1, 1)
            holder.klass.properties[propertyName] = prop

proc apiClassAttribute(cls: ThmClassHandle, name: cstring, value: ThmValueHandle) {.cdecl.} =
    abiVoid:
        let holder = classOf(cls)
        if holder != nil and name != nil and threadMatches(holder.module):
            if value != nil and not isValidValue(value):
                setErrorRaw(holder.module, "ValueError",
                            "class_attribute: invalid or released value handle")
                return
            holder.klass.attrs[$name] = valueOf(value)

proc apiClassValue(cls: ThmClassHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let holder = classOf(cls)
        if holder != nil:
            result = newValueHandle(classValue(holder.klass), holder.module)

proc apiExportClass(m: ThmModuleHandle, name: cstring, cls: ThmClassHandle) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        let holder = classOf(cls)
        if builder != nil and holder != nil and threadMatches(builder):
            let exportName =
                if name != nil and name.len > 0: $name else: holder.klass.name
            if exportName.len > 0:
                builder.exports[exportName] = classValue(holder.klass)

proc apiValueNone(): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(noneValue())

proc apiValueBool(value: cint): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(boolValue(value != 0))

proc apiValueInt(value: int64): ThmValueHandle {.cdecl.} =
    ## Thm integers are platform-sized. On a 32-bit host an int64 outside the
    ## int32 range is rejected instead of being silently truncated.
    abiBodyNoModule:
        result = nil
        when sizeof(int) < sizeof(int64):
            if value < int64(low(int)) or value > int64(high(int)):
                let builder = currentApiBuilder()
                setErrorRaw(builder, "OverflowError",
                    "integer " & $value & " does not fit the " &
                    $(sizeof(int) * 8) & "-bit Thm int")
                return
        result = newValueHandle(intValue(int(value)))

proc apiValueFloat(value: cdouble): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(floatValue(float(value)))

proc apiValueString(value: cstring): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(stringValue(if value == nil: "" else: $value))

proc apiValueData(data: pointer, length: csize_t): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if int(length) < 0 or (int(length) > 0 and data == nil):
            return
        var text = newString(int(length))
        if int(length) > 0:
            copyMem(addr text[0], data, int(length))
        result = newValueHandle(stringValue(text))

proc apiValueBytes(value: ThmValueHandle, length: ptr csize_t): pointer {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if length != nil: length[] = 0
        let slot = valueSlot(value)
        if slot == nil or slot.value.kind != vkString:
            return
        if length != nil: length[] = csize_t(slot.value.stringValue.len)
        if slot.value.stringValue.len > 0:
            result = cast[pointer](unsafeAddr slot.value.stringValue[0])

proc apiValueListNew(): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(listValue(newSeq[Value]()))

proc apiListAppend(list, item: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = THM_STATUS_ERROR
        let listSlot = valueSlot(list)
        if listSlot == nil or item == nil or not isValidValue(item):
            result = THM_STATUS_INVALID_ARGUMENT
            return
        if listSlot.value.kind != vkList:
            result = THM_STATUS_TYPE_ERROR
            return
        listSlot.value.listValue.add(valueOf(item))
        result = THM_STATUS_OK

proc apiValueAsList(value: ThmValueHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let slot = valueSlot(value)
        if slot != nil and slot.value.kind == vkList:
            result = newValueHandle(slot.value)

proc apiListGet(list: ThmValueHandle, index: cint): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let listSlot = valueSlot(list)
        if listSlot == nil or listSlot.value.kind != vkList:
            return
        let items = listSlot.value.listValue
        var actual = int(index)
        if actual < 0:
            actual += items.len
        if actual < 0 or actual >= items.len:
            setErrorRaw(currentApiBuilder(), "IndexError",
                "list index out of range: " & $index)
            return
        result = newValueHandle(items[actual])

proc apiListSet(list: ThmValueHandle, index: cint, item: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = THM_STATUS_ERROR
        let listSlot = valueSlot(list)
        if listSlot == nil or item == nil or not isValidValue(item):
            result = THM_STATUS_INVALID_ARGUMENT
            return
        if listSlot.value.kind != vkList:
            result = THM_STATUS_TYPE_ERROR
            return
        let itemsLen = listSlot.value.listValue.len
        var actual = int(index)
        if actual < 0:
            actual += itemsLen
        if actual < 0 or actual >= itemsLen:
            setErrorRaw(currentApiBuilder(), "IndexError",
                "list assignment index out of range: " & $index)
            result = THM_STATUS_INDEX_ERROR
            return
        listSlot.value.listValue[actual] = valueOf(item)
        result = THM_STATUS_OK

proc apiValueDictNew(): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(dictValue(initOrderedTable[string, Value]()))

proc apiDictSet(dict, key, value: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = THM_STATUS_ERROR
        let dictSlot = valueSlot(dict)
        if dictSlot == nil or key == nil or value == nil or
                not isValidValue(key) or not isValidValue(value):
            result = THM_STATUS_INVALID_ARGUMENT
            return
        if dictSlot.value.kind != vkDict:
            result = THM_STATUS_TYPE_ERROR
            return
        let keyValue = valueOf(key)
        if not isHashable(keyValue):
            setErrorRaw(currentApiBuilder(), "TypeError", "unhashable dict key")
            result = THM_STATUS_TYPE_ERROR
            return
        let encoded = hashKey(keyValue)
        dictSlot.value.dictValue[encoded] = valueOf(value)
        dictSlot.value.dictData.originals[encoded] = keyValue
        result = THM_STATUS_OK

proc apiValueAsDict(value: ThmValueHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let slot = valueSlot(value)
        if slot != nil and slot.value.kind == vkDict:
            result = newValueHandle(slot.value)

proc apiDictGet(dict, key: ThmValueHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let dictSlot = valueSlot(dict)
        if dictSlot == nil or dictSlot.value.kind != vkDict or key == nil or
                not isValidValue(key):
            return
        let keyValue = valueOf(key)
        if not isHashable(keyValue):
            return
        let encoded = hashKey(keyValue)
        if dictSlot.value.dictValue.hasKey(encoded):
            result = newValueHandle(dictSlot.value.dictValue[encoded])

proc apiDictGetItem(dict, key: ThmValueHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let dictSlot = valueSlot(dict)
        if dictSlot == nil or dictSlot.value.kind != vkDict or key == nil or
                not isValidValue(key):
            return
        let keyValue = valueOf(key)
        if not isHashable(keyValue):
            setErrorRaw(currentApiBuilder(), "TypeError", "unhashable dict key")
            return
        let encoded = hashKey(keyValue)
        if not dictSlot.value.dictValue.hasKey(encoded):
            setErrorRaw(currentApiBuilder(), "KeyError", repr(keyValue))
            return
        result = newValueHandle(dictSlot.value.dictValue[encoded])

proc apiValueTupleNew(count: cint, items: ptr ThmValueHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if count < 0 or (count > 0 and items == nil):
            return
        var values: seq[Value] = @[]
        if count > 0:
            let array = cast[ptr UncheckedArray[ThmValueHandle]](items)
            for index in 0 ..< int(count):
                let handle = array[index]
                if handle != nil and not isValidValue(handle):
                    return
                values.add(valueOf(handle))
        result = newValueHandle(tupleValue(values))

proc apiValueKind(value: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(THM_KIND_OTHER)
        if value == nil:
            result = cint(THM_KIND_NONE)
            return
        let slot = valueSlot(value)
        if slot != nil:
            result = valueKindOf(slot.value)

proc apiValueAsInt(value: ThmValueHandle, ok: ptr cint): int64 {.cdecl.} =
    abiBodyNoModule:
        result = 0
        if ok != nil: ok[] = 0
        let slot = valueSlot(value)
        if slot == nil: return
        let v = slot.value
        case v.kind
        of vkInt:
            if ok != nil: ok[] = 1
            result = int64(v.intValue)
        of vkBool:
            if ok != nil: ok[] = 1
            result = int64(if v.boolValue: 1 else: 0)
        else:
            discard

proc apiValueAsFloat(value: ThmValueHandle, ok: ptr cint): cdouble {.cdecl.} =
    abiBodyNoModule:
        result = 0.0
        if ok != nil: ok[] = 0
        let slot = valueSlot(value)
        if slot == nil: return
        let v = slot.value
        case v.kind
        of vkFloat:
            if ok != nil: ok[] = 1
            result = cdouble(v.floatValue)
        of vkInt:
            if ok != nil: ok[] = 1
            result = cdouble(v.intValue)
        else:
            discard

proc apiValueAsBool(value: ThmValueHandle, ok: ptr cint): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(0)
        if ok != nil: ok[] = 0
        let slot = valueSlot(value)
        if slot == nil or slot.value.kind != vkBool: return
        if ok != nil: ok[] = 1
        result = if slot.value.boolValue: cint(1) else: cint(0)

proc apiValueAsString(value: ThmValueHandle, ok: ptr cint): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if ok != nil: ok[] = 0
        let slot = valueSlot(value)
        if slot == nil or slot.value.kind != vkString: return
        if ok != nil: ok[] = 1
        result = cstring(slot.value.stringValue)

proc apiValueRepr(value: ThmValueHandle): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if value == nil:
            result = cstring("none")
            return
        let slot = valueSlot(value)
        if slot == nil:
            return
        if slot.reprCache == nil:
            slot.reprCache = internString(repr(slot.value))
        result = slot.reprCache

proc apiValueTypeName(value: ThmValueHandle): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if value == nil:
            result = cstring("none")
            return
        let slot = valueSlot(value)
        if slot == nil:
            return
        if slot.typeCache == nil:
            slot.typeCache = internString(typeName(slot.value))
        result = slot.typeCache

proc apiValueCompare(left, right: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(0)
        let leftSlot = valueSlot(left)
        let rightSlot = valueSlot(right)
        if leftSlot == nil or rightSlot == nil:
            return
        result = cint(compareValues(leftSlot.value, rightSlot.value))

proc apiValueRetain(value: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = THM_STATUS_ERROR
        let slot = valueSlot(value)
        if slot == nil:
            result = THM_STATUS_INVALID_ARGUMENT
            return
        slot.refs += 1
        result = THM_STATUS_OK

proc apiValueRelease(value: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = THM_STATUS_ERROR
        let slot = valueSlot(value)
        if slot == nil:
            result = THM_STATUS_INVALID_ARGUMENT
            return
        slot.refs -= 1
        if slot.refs <= 0:
            slot.released = true
            slot.value = noneValue()
            valueSlots.del(value)
        result = THM_STATUS_OK

proc apiMakeException(m: ThmModuleHandle, exceptionName, message: cstring): ThmValueHandle {.cdecl.} =
    abiBody(m):
        result = nil
        let name = if exceptionName == nil: "" else: $exceptionName
        let text = if message == nil: "" else: $message
        let effectiveName = if name.len > 0: name else: "RuntimeError"
        let lookup = exceptionLookup
        var exceptionClass =
            if lookup != nil: lookup(effectiveName)
            else: noneValue()
        if exceptionClass.kind != vkClass:
            let synthetic = ClassObj(name: effectiveName, isException: true,
                                     parentException: "Exception", mro: @[])
            exceptionClass = classValue(synthetic)
            synthetic.mro = @[exceptionClass]
        var fields = initTable[string, Value]()
        fields["message"] = stringValue(text)
        let instance = InstanceObj(klass: exceptionClass, fields: fields)
        result = newValueHandle(instanceValue(instance))

proc apiSetFinalizer(m: ThmModuleHandle, finalizer: ThmModuleFinalizer) {.cdecl.} =
    abiVoid:
        let builder = moduleOf(m)
        if builder != nil and threadMatches(builder):
            builder.finalizer = finalizer

proc apiModuleUnload(m: ThmModuleHandle): cint {.cdecl.} =
    abiBody(m):
        result = THM_STATUS_ERROR
        let builder = moduleOf(m)
        if builder == nil:
            result = THM_STATUS_INVALID_ARGUMENT
            return
        runFinalizer(builder)
        result = THM_STATUS_OK

proc apiArgsCount(args: ThmArgsHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(0)
        let context = argsContext(args)
        if context != nil:
            result = cint(context.arguments.len)

proc apiArgsAt(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let context = argsContext(args)
        if context == nil or index < 0 or int(index) >= context.arguments.len:
            return
        result = newValueHandle(context.arguments[int(index)])

proc apiArgsReceiver(args: ThmArgsHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let context = argsContext(args)
        if context != nil and context.hasReceiver:
            result = newValueHandle(context.receiver)

proc apiArgsKeywordCount(args: ThmArgsHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(0)
        let context = argsContext(args)
        if context != nil:
            result = cint(context.keywords.len)

proc apiArgsKeywordName(args: ThmArgsHandle, index: cint): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let context = argsContext(args)
        if context == nil or index < 0 or int(index) >= context.keywords.len:
            return
        result = cstring(context.keywords[int(index)].name)

proc apiArgsKeywordValue(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let context = argsContext(args)
        if context == nil or index < 0 or int(index) >= context.keywords.len:
            return
        result = newValueHandle(context.keywords[int(index)].value)

var nativeApiInstance*: ThmApi = ThmApi(
    abi_version: cint(THM_ABI_VERSION),
    module_name: apiModuleName,
    set_error: apiSetError,
    export_value: apiExportValue,
    export_function: apiExportFunction,
    export_source: apiExportSource,
    export_type: apiExportType,
    class_new: apiClassNew,
    class_method: apiClassMethod,
    class_static_method: apiClassStaticMethod,
    class_class_method: apiClassClassMethod,
    class_property: apiClassProperty,
    class_attribute: apiClassAttribute,
    class_value: apiClassValue,
    export_class: apiExportClass,
    value_none: apiValueNone,
    value_bool: apiValueBool,
    value_int: apiValueInt,
    value_float: apiValueFloat,
    value_string: apiValueString,
    value_list_new: apiValueListNew,
    list_append: apiListAppend,
    value_dict_new: apiValueDictNew,
    dict_set: apiDictSet,
    value_tuple_new: apiValueTupleNew,
    value_kind: apiValueKind,
    value_as_int: apiValueAsInt,
    value_as_float: apiValueAsFloat,
    value_as_bool: apiValueAsBool,
    value_as_string: apiValueAsString,
    args_count: apiArgsCount,
    args_at: apiArgsAt,
    args_receiver: apiArgsReceiver,
    args_keyword_count: apiArgsKeywordCount,
    args_keyword_name: apiArgsKeywordName,
    args_keyword_value: apiArgsKeywordValue,
    abi_minor: cint(THM_ABI_MINOR),
    size: csize_t(sizeof(ThmApi)),
    features: cuint(THM_FEATURE_ALL),
    clear_error: apiClearError,
    get_error: apiGetError,
    value_as_list: apiValueAsList,
    value_as_dict: apiValueAsDict,
    list_get: apiListGet,
    list_set: apiListSet,
    dict_get: apiDictGet,
    dict_get_item: apiDictGetItem,
    value_repr: apiValueRepr,
    value_type_name: apiValueTypeName,
    value_compare: apiValueCompare,
    value_retain: apiValueRetain,
    value_release: apiValueRelease,
    make_exception: apiMakeException,
    value_data: apiValueData,
    value_bytes: apiValueBytes,
    set_finalizer: apiSetFinalizer,
    module_unload: apiModuleUnload,
)

proc apiTablePointer(): pointer = addr nativeApiInstance

proc apiTableSize*(): int = sizeof(ThmApi)

proc runFinalizer(builder: ThmModuleBuilder) =
    ## Runs the module's registered finalizer once (if any).
    if builder == nil or builder.finalized:
        return
    builder.finalized = true
    if builder.finalizer != nil:
        let finalizer = builder.finalizer
        builder.finalizer = nil
        try:
            finalizer(builder.modulePtr)
        except Exception:
            discard

proc newModuleBuilder*(name, path: string,
                       lookup: proc(name: string): Value = nil): ThmModuleBuilder =
    let builder = ThmModuleBuilder(name: name, path: path,
                     exports: initOrderedTable[string, Value](),
                     classes: @[], typeAliases: initOrderedTable[string, string](),
                     sources: @[], pendingErrorName: "", pendingErrorMessage: "",
                     lookup: lookup, ownerThread: getThreadId(), active: true)
    builder.modulePtr = newModulePtr(builder)
    builder

proc moduleHandle*(builder: ThmModuleBuilder): ThmModuleHandle =
    builder.modulePtr

proc pendingError*(builder: ThmModuleBuilder): tuple[name, message: string] =
    (builder.pendingErrorName, builder.pendingErrorMessage)

proc clearPendingError*(builder: ThmModuleBuilder) =
    builder.pendingErrorName = ""
    builder.pendingErrorMessage = ""

proc setPendingError*(builder: ThmModuleBuilder, name, message: string) =
    builder.pendingErrorName = name
    builder.pendingErrorMessage = message

proc attachLibrary*(builder: ThmModuleBuilder, libHandle: pointer,
                    unloadProc: proc(lib: pointer)) =
    builder.libHandle = libHandle
    builder.unloadLibProc = unloadProc

proc callModuleInit*(builder: ThmModuleBuilder,
                     initProc: ThmModuleInitProc): cint =
    ## Calls `thm_module_init(thm_module*)` inside an exception and thread
    ## boundary. Errors recorded by the module end up in the builder's
    ## pending error fields (returned from `pendingError`).
    liveBuilders.add(builder)
    if not threadMatches(builder):
        builder.setPendingError("RuntimeError",
            "native module initialized from a different thread")
        return cint(1)
    builder.clearPendingError()
    builderStack.add(builder)
    let savedBuilder = currentModuleBuilder
    currentModuleBuilder = builder
    try:
        result = initProc(builder.modulePtr)
    except Exception as error:
        let (name, message) = errorFromException(error)
        builder.setPendingError(name, message)
        result = cint(1)
    finally:
        currentModuleBuilder = savedBuilder
        if builderStack.len > 0 and builderStack[^1] == builder:
            builderStack.setLen(builderStack.len - 1)

proc unloadModule*(builder: ThmModuleBuilder) =
    ## Runs the module finalizer, releases the value handles it created that
    ## native code did not retain, and drops the module's exports.
    if builder == nil or builder.unloaded:
        return
    runFinalizer(builder)
    builder.unloaded = true
    let savedStack = builderStack
    builderStack = @[builder]
    try:
        for handle in builder.ownedHandles:
            if valueSlots.hasKey(handle):
                let slot = valueSlots[handle]
                if not slot.released:
                    slot.refs -= 1
                    if slot.refs <= 0:
                        slot.released = true
                        slot.value = noneValue()
                        valueSlots.del(handle)
    finally:
        builderStack = savedStack
    builder.ownedHandles.setLen(0)
    builder.exports.clear()
    if builder.unloadLibProc != nil and builder.libHandle != nil:
        try:
            builder.unloadLibProc(builder.libHandle)
        except Exception:
            discard
        builder.unloadLibProc = nil
        builder.libHandle = nil
