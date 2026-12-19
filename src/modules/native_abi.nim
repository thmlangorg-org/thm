#
# Native module ABI for Thm.
#
# Native libraries (`.so` on Linux, `.dll` on Windows, `.dylib` on macOS)
# implement the C entry point declared in `src/ABI/thm.h`:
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
const THM_ABI_MINOR* = 1

# Feature bits reported through `api->features`. This table is authoritative
# and MUST be mirrored exactly in thm.h (`THM_FEATURE_*` macros);
# tests/test_native_abi.nim compiles a C probe against thm.h and compares
# every value, so a change on one side alone fails the suite.
# Each bit is published only when the matching functions are implemented.
const
    THM_FEATURE_ERROR_CONTEXT* = 1'u32   # clear_error / get_error
    THM_FEATURE_HANDLE_REFS* = 2'u32     # value_retain / value_release
    THM_FEATURE_CONTAINERS* = 4'u32      # value_as_list/dict, list_get/set, dict_get/get_item
    THM_FEATURE_COMPARE* = 8'u32         # value_compare
    THM_FEATURE_EXCEPTIONS* = 16'u32     # make_exception
    THM_FEATURE_BINARY_DATA* = 32'u32    # value_data / value_bytes
    THM_FEATURE_FINALIZER* = 64'u32      # set_finalizer / module_unload
    THM_FEATURE_ALL* = THM_FEATURE_ERROR_CONTEXT or THM_FEATURE_HANDLE_REFS or
        THM_FEATURE_CONTAINERS or THM_FEATURE_COMPARE or THM_FEATURE_EXCEPTIONS or
        THM_FEATURE_BINARY_DATA or THM_FEATURE_FINALIZER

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
    THM_KIND_BYTES* = 14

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
        errorNameBuffer: string
        errorMessageBuffer: string

    ## Lifecycle states of a native module (see thm.h).
    ModuleState* = enum
        msInitializing  ## thm_module_init is running (or about to run).
        msActive        ## Initialized; callbacks may run, exports allowed.
        msFinalizing    ## Finalizer is running: no new exports/callbacks/unloads.
        msUnloaded      ## Fully unloaded: handle is stale and rejected.

    NativeArgsObj = ref object
        receiver: Value
        hasReceiver: bool
        arguments: seq[Value]
        keywords: seq[tuple[name: string, value: Value]]
        callBuilder: ThmModuleBuilder

    ValueSlot = ref object
        value: Value
        refs: int
        released: bool
        owner: ThmModuleBuilder   # module that created the handle (nil = host)
        stringCache: string
        stringCacheReady: bool
        reprCache: string
        typeCache: string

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
        pendingErrorNameBuffer: string
        pendingErrorMessageBuffer: string
        lookup*: proc(name: string): Value
        ## The `thm_module` handle passed to `thm_module_init`.
        modulePtr: ThmModuleHandle
        ownerThread: int
        contexts: seq[CallContext]
        finalizer: ThmModuleFinalizer
        finalized*: bool
        unloaded*: bool
        state*: ModuleState
        ## True when initialization failed (the loader runs the normal unload
        ## cleanup path for a failed module).
        failed*: bool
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
# because the inline helpers in thm.h read their `api` field; they are
# validated by pointer value through `classSlots` / `liveModules` before
# anything is read through them.

var valueSlots = initTable[ThmValueHandle, ValueSlot]()
var nextValueHandle: uint = 0x10000
var classSlots = initTable[ThmClassHandle, NativeClassObj]()
var liveClassPtrs: seq[ThmClassHandle] = @[]
## Module handles are validated by pointer value against this registry before
## anything is read through them (an unknown, stale or forged pointer is never
## dereferenced). Entries are removed when the module is unloaded; the
## allocation itself is kept for the process lifetime so a stale pointer can
## never be mistaken for a newly allocated handle.
var liveModules = initTable[ThmModuleHandle, ThmModuleBuilder]()
var liveBuilders: seq[ThmModuleBuilder] = @[]
var liveArgs = initTable[ThmArgsHandle, NativeArgsObj]()
var liveClasses: seq[NativeClassObj] = @[]
## Live class handles in creation order; released when the defining module is
## unloaded (the C struct is removed from `classSlots` and `liveClassPtrs`).
var classOrder: seq[ThmClassHandle] = @[]
var builderStack {.threadvar.}: seq[ThmModuleBuilder]

## Host-wide owner thread: the first thread that touches the ABI. Every
## exported entry point rejects calls from any other thread before touching
## shared state.
var abiHostThread: int = 0
var abiHostThreadSet: bool = false
const EmptyBorrowedByte = "\0"

proc bindHostThread() = 
    if not abiHostThreadSet:
        abiHostThread = getThreadId()
        abiHostThreadSet = true

proc hostThreadMatches(): bool =
    not abiHostThreadSet or getThreadId() == abiHostThread

## Module whose callback (or init) is running on this thread; lets API
## functions without a module handle report errors in the right context.
var currentModuleBuilder {.threadvar.}: ThmModuleBuilder

## Hook installed by the interpreter so native code can create exception
## values backed by the real built-in exception classes.
var exceptionLookup* {.threadvar.}: proc(name: string): Value

proc moduleOf(m: ThmModuleHandle): ThmModuleBuilder

proc currentApiBuilder(): ThmModuleBuilder =
    ## The module whose callback/init is currently running on this thread
    ## (used by API functions that do not take a module handle).
    if builderStack.len > 0:
        return builderStack[^1]
    currentModuleBuilder

proc canCreateHandles(builder: ThmModuleBuilder): bool =
    ## A module may create value handles while it initializes, is active, or
    ## inside its own finalizer (to release or inspect what it owns).
    builder == nil or builder.state in {msInitializing, msActive, msFinalizing}

proc valueSlot(handle: ThmValueHandle): ValueSlot =
    if handle != nil and valueSlots.hasKey(handle):
        let slot = valueSlots[handle]
        if not slot.released:
            return slot
    nil

proc ownerForNewHandle(): ThmModuleBuilder =
    let builder = currentApiBuilder()
    if builder != nil and canCreateHandles(builder):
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

proc newValueHandle(value: Value, owner: ThmModuleBuilder = nil): ThmValueHandle =
    let actualOwner = if owner != nil: owner else: ownerForNewHandle()
    let handle = cast[ThmValueHandle](nextValueHandle)
    nextValueHandle += 8
    valueSlots[handle] = ValueSlot(value: value, refs: 1, released: false,
                                   owner: actualOwner)
    if actualOwner != nil and canCreateHandles(actualOwner):
        actualOwner.ownedHandles.add(handle)
    handle

proc moduleOf(m: ThmModuleHandle): ThmModuleBuilder =
    ## Registry lookup only: the candidate pointer is used as a key and is
    ## never dereferenced unless it is a live module handle.
    if not hostThreadMatches() or m == nil or not liveModules.hasKey(m):
        return nil
    let builder = liveModules[m]
    if builder == nil or builder.state == msUnloaded:
        return nil
    builder

proc classOf(cls: ThmClassHandle): NativeClassObj =
    ## Registry lookup. The class handle is a real struct, but it is only
    ## read after it is confirmed in `classSlots`.
    if cls == nil or not classSlots.hasKey(cls):
        return nil
    let holder = classSlots[cls]
    if holder == nil or holder.module == nil or
            holder.module.state notin {msInitializing, msActive, msFinalizing}:
        return nil
    holder

proc argsContext(args: ThmArgsHandle): NativeArgsObj =
    if args == nil or not liveArgs.hasKey(args):
        return nil
    liveArgs[args]

proc threadMatches(builder: ThmModuleBuilder): bool =
    ## Single-threaded runtime contract: only the importing thread may call in.
    if not hostThreadMatches():
        return false
    builder == nil or getThreadId() == builder.ownerThread

proc currentContext(builder: ThmModuleBuilder): CallContext =
    ## The innermost call context of `builder` (one per callback invocation).
    if builder != nil and builder.contexts.len > 0:
        return builder.contexts[^1]
    nil

proc reportError(builder: ThmModuleBuilder, exceptionName, message: string) =
    ## Records an error without touching shared state from a wrong thread:
    ## on a wrong thread the error is kept in the host-level diagnostic list.
    if builder != nil:
        if not threadMatches(builder):
            return
        let context = currentContext(builder)
        if context != nil:
            context.errorName = exceptionName
            context.errorMessage = message
        else:
            builder.pendingErrorName = exceptionName
            builder.pendingErrorMessage = message

# ---- error context -----------------------------------------------------------
#
# Each callback invocation pushes its own CallContext. `thm_error` writes to
# the top context, so nested callbacks never clobber each other and a failed
# call never leaks its error into a later call. Outside any callback (during
# `thm_module_init`) errors go to the builder's pending error fields.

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
    let builder = if m != nil and liveModules.hasKey(m): liveModules[m] else: nil
    let (name, message) = errorFromException(error)
    reportError(builder, name, message)

proc recordCurrentException(error: ref Exception) =
    ## Used by module-less entry points: the error goes to the module whose
    ## callback/init is running on this thread, if any.
    let (name, message) = errorFromException(error)
    reportError(currentApiBuilder(), name, message)

proc failThm(exceptionName, message: string) {.noreturn.} =
    ## Tagged ValueError: the interpreter turns it into a Thm exception with
    ## the given class name (`rethrow` in interpreter/core.nim).
    raise newException(ValueError, exceptionName & '\0' & message)

proc initHostThread*() =
    ## Called by the interpreter before loading/importing native modules so
    ## the host-wide owner thread is the importing thread even before the
    ## first ABI call.
    bindHostThread()

template abiBody(m: ThmModuleHandle, body: untyped) =
    ## Exception boundary for every exported C ABI entry point that receives
    ## a module handle: no Nim exception may unwind through a C caller. Also
    ## enforces the single-thread rule and tracks the active module. The body
    ## assigns `result`; a C-level proc never falls through without one.
    bindHostThread()
    let abiModule = m
    block:
        var abiBuilder: ThmModuleBuilder = nil
        var abiPushed = false
        try:
            if abiModule != nil:
                abiBuilder = moduleOf(abiModule)
                if abiBuilder == nil:
                    ## Unknown, stale or unloaded handle: rejected by the
                    ## registry without dereferencing it, before the body runs.
                    ## Status-returning entry points report
                    ## THM_STATUS_INVALID_ARGUMENT; handle/pointer and void
                    ## entry points report NULL/no-op (the documented failure
                    ## values).
                    when typeof(result) is int:
                        result = cint(THM_STATUS_INVALID_ARGUMENT)
                    return
                if not threadMatches(abiBuilder):
                    reportError(abiBuilder, "RuntimeError",
                        "native ABI called from a different thread")
                    return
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

template abiVoid(m: ThmModuleHandle, body: untyped) =
    ## Boundary for exported functions returning void. No exception escapes to
    ## C, and an internal failure is never discarded silently: it is recorded
    ## in the module's current error context (or the host-level diagnostic
    ## list when the handle is unknown) and can be read with thm_get_error.
    ## Also enforces the single-thread rule when a module handle is given.
    bindHostThread()
    let abiVoidModule = m
    block:
        var abiVoidBuilder: ThmModuleBuilder = nil
        var abiVoidPushed = false
        try:
            if abiVoidModule != nil:
                abiVoidBuilder = moduleOf(abiVoidModule)
                if abiVoidBuilder == nil:
                    return
                if not threadMatches(abiVoidBuilder):
                    reportError(abiVoidBuilder, "RuntimeError",
                        "native ABI called from a different thread")
                    return
                builderStack.add(abiVoidBuilder)
                abiVoidPushed = true
            body
        except Exception as error:
            if abiVoidModule != nil:
                let (name, message) = errorFromException(error)
                reportError(abiVoidBuilder, name, message)
            else:
                recordCurrentException(error)
        finally:
            if abiVoidPushed and builderStack.len > 0 and
                    builderStack[^1] == abiVoidBuilder:
                builderStack.setLen(builderStack.len - 1)

template abiVoidNoModule(body: untyped) =
    ## Void boundary for functions that do not receive a module handle.
    bindHostThread()
    if not hostThreadMatches():
        return
    block:
        try:
            body
        except Exception as error:
            recordCurrentException(error)

template abiBodyNoModule(body: untyped) =
    ## Boundary for functions that do not receive a module handle. Enforces
    ## the host-wide owner-thread rule before any shared state is touched and
    ## converts internal failures into a recorded error (no exception crosses
    ## the C boundary).
    bindHostThread()
    if not hostThreadMatches():
        result = default(typeof(result))
        when compiles(ok != nil):
            if ok != nil: ok[] = 0
        when compiles(length != nil):
            if length != nil: length[] = csize_t(0)
        return
    block:
        try:
            body
        except Exception as error:
            recordCurrentException(error)
            return

# ---- value helpers -----------------------------------------------------------

proc valueKindOf(value: Value): cint =
    case value.kind
    of vkNone: cint(THM_KIND_NONE)
    of vkBool: cint(THM_KIND_BOOL)
    of vkInt: cint(THM_KIND_INT)
    of vkFloat: cint(THM_KIND_FLOAT)
    of vkString: cint(THM_KIND_STRING)
    of vkBytes: cint(THM_KIND_BYTES)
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
    of vkBytes: cmp(left.bytesValue, right.bytesValue)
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

proc isCallable(builder: ThmModuleBuilder): bool =
    ## Callbacks may only enter a module that is fully initialized and not
    ## being torn down (msInitializing / msActive). Once finalization or
    ## unload starts no code in the module's library is entered again.
    builder != nil and builder.state in {msInitializing, msActive}

proc newModulePtr(builder: ThmModuleBuilder): ThmModuleHandle =
    let modulePtr = cast[ThmModuleHandle](alloc0(sizeof(ThmModuleC)))
    modulePtr.api = apiTablePointer()
    modulePtr.host = cast[pointer](builder)
    liveModules[modulePtr] = builder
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
    ## A module that is being finalized or was unloaded must never re-enter
    ## native code from its (possibly closed) shared library.
    if context.builder == nil:
        failThm("RuntimeError", "native callback '" & context.name &
                "' has no owning module")
    if not isCallable(context.builder):
        if context.builder.unloaded:
            failThm("RuntimeError", "native callback '" & context.name &
                    "' belongs to an unloaded module")
        failThm("RuntimeError", "native callback '" & context.name &
                "' belongs to a module that is being finalized")
    var nativeArgs = NativeArgsObj(arguments: arguments, keywords: keywords,
                                   receiver: receiver, hasReceiver: hasReceiver,
                                   callBuilder: context.builder)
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
        ## A callback may also return NULL after a nested API call (e.g.
        ## thm_list_get on a bad index) recorded an error in this context.
        if callContext.errorName.len > 0 or callContext.errorMessage.len > 0:
            let exceptionName = if callContext.errorName.len > 0: callContext.errorName
                                else: "RuntimeError"
            let message = if callContext.errorMessage.len > 0: callContext.errorMessage
                          else: "native module error"
            failThm(exceptionName, message)
        failThm("RuntimeError", "native function '" & context.name &
                "' returned NULL without setting an error")
    if not isValidValue(returned):
        failThm("RuntimeError", "native function '" & context.name &
                "' returned an invalid or released value handle")
    let produced = valueOf(returned)
    ## The returned handle transfers its reference to the host. The host keeps
    ## the Thm value itself (copied below), so that reference is consumed here
    ## by dropping it from the value-handle accounting. The value is still
    ## alive while `produced` is reachable from the interpreter.
    if valueSlots.hasKey(returned):
        let returnedSlot = valueSlots[returned]
        returnedSlot.refs -= 1
        if returnedSlot.refs <= 0:
            returnedSlot.released = true
            returnedSlot.value = noneValue()
            valueSlots.del(returned)
    produced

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
proc unloadModule*(builder: ThmModuleBuilder)

proc canDefine(builder: ThmModuleBuilder): bool =
    ## Exports, class definitions and callbacks may only be added while the
    ## module is initializing or active - not during finalization/unload.
    builder != nil and builder.state in {msInitializing, msActive}

proc rejectDuringTeardown(builder: ThmModuleBuilder, what: string) =
    if builder != nil and builder.state in {msFinalizing, msUnloaded}:
        reportError(builder, "RuntimeError",
            what & ": module is finalizing or unloaded")

proc apiModuleName(m: ThmModuleHandle): cstring {.cdecl.} =
    abiBody(m):
        result = nil
        let builder = moduleOf(m)
        if builder != nil:
            result = cstring(builder.name)

proc apiSetError(m: ThmModuleHandle, exceptionName, message: cstring) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder != nil:
            setErrorRaw(builder,
                        if exceptionName == nil: "" else: $exceptionName,
                        if message == nil: "" else: $message)

proc apiClearError(m: ThmModuleHandle) {.cdecl.} =
    abiVoid(m):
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
            if name.len == 0:
                exceptionName[] = nil
            elif context != nil:
                context.errorNameBuffer = name
                exceptionName[] = cstring(context.errorNameBuffer)
            else:
                builder.pendingErrorNameBuffer = name
                exceptionName[] = cstring(builder.pendingErrorNameBuffer)
        if message != nil:
            if text.len == 0:
                message[] = nil
            elif context != nil:
                context.errorMessageBuffer = text
                message[] = cstring(context.errorMessageBuffer)
            else:
                builder.pendingErrorMessageBuffer = text
                message[] = cstring(builder.pendingErrorMessageBuffer)
        result = if name.len > 0 or text.len > 0: cint(1) else: cint(0)

proc apiExportValue(m: ThmModuleHandle, name: cstring, value: ThmValueHandle) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "export_value")
            return
        if name == nil:
            reportError(builder, "ValueError", "export_value: name is NULL")
            return
        if value != nil and not isValidValue(value):
            reportError(builder, "ValueError",
                        "export_value: invalid or released value handle")
            return
        ## Storing copies the Thm value; the handle stays owned by the caller.
        builder.exports[$name] = valueOf(value)

proc apiExportFunction(m: ThmModuleHandle, name: cstring, fn: ThmCFunction,
                       minArgs, maxArgs: cint) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "export_function")
            return
        if name == nil or fn == nil:
            reportError(builder, "ValueError", "export_function: name or callback is NULL")
            return
        builder.exports[$name] = makeCallbackObject(builder, $name, fn,
            int(minArgs), int(maxArgs), false, false, false)

proc apiExportSource(m: ThmModuleHandle, source: cstring) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "export_source")
            return
        if source == nil:
            reportError(builder, "ValueError", "export_source: source is NULL")
            return
        builder.sources.add($source)

proc apiExportType(m: ThmModuleHandle, name, typeExpression: cstring) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "export_type")
            return
        if name == nil or typeExpression == nil:
            reportError(builder, "ValueError", "export_type: name or type expression is NULL")
            return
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
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "class_new")
            return
        if name == nil:
            reportError(builder, "ValueError", "class_new: name is NULL")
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
        classOrder.add(classC)
        classSlots[classC] = handle
        result = classC

proc classRegistrationGuard(cls: ThmClassHandle, what: string): NativeClassObj =
    ## Shared validation for class method/property/attribute registration:
    ## the class must belong to a module that is still initializing or active.
    let holder = classOf(cls)
    if holder == nil:
        return nil
    if not canDefine(holder.module):
        rejectDuringTeardown(holder.module, what)
        return nil
    holder

proc apiClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                    minArgs, maxArgs: cint) {.cdecl.} =
    abiVoidNoModule:
        let holder = classRegistrationGuard(cls, "class_method")
        if holder == nil:
            return
        if name == nil or fn == nil:
            reportError(holder.module, "ValueError", "class_method: name or callback is NULL")
            return
        holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
            int(minArgs), int(maxArgs), true, false, false)

proc apiClassStaticMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                          minArgs, maxArgs: cint) {.cdecl.} =
    abiVoidNoModule:
        let holder = classRegistrationGuard(cls, "class_static_method")
        if holder == nil:
            return
        if name == nil or fn == nil:
            reportError(holder.module, "ValueError", "class_static_method: name or callback is NULL")
            return
        holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
            int(minArgs), int(maxArgs), false, true, false)

proc apiClassClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                         minArgs, maxArgs: cint) {.cdecl.} =
    abiVoidNoModule:
        let holder = classRegistrationGuard(cls, "class_class_method")
        if holder == nil:
            return
        if name == nil or fn == nil:
            reportError(holder.module, "ValueError", "class_class_method: name or callback is NULL")
            return
        holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
            int(minArgs), int(maxArgs), true, false, true)

proc apiClassProperty(cls: ThmClassHandle, name: cstring, getter, setter: ThmCFunction) {.cdecl.} =
    abiVoidNoModule:
        let holder = classRegistrationGuard(cls, "class_property")
        if holder == nil:
            return
        if name == nil or (getter == nil and setter == nil):
            reportError(holder.module, "ValueError",
                        "class_property: name is NULL or both accessors are NULL")
            return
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
    abiVoidNoModule:
        let holder = classRegistrationGuard(cls, "class_attribute")
        if holder == nil:
            return
        if name == nil:
            reportError(holder.module, "ValueError", "class_attribute: name is NULL")
            return
        if value != nil and not isValidValue(value):
            reportError(holder.module, "ValueError",
                        "class_attribute: invalid or released value handle")
            return
        holder.klass.attrs[$name] = valueOf(value)

proc apiClassValue(cls: ThmClassHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let holder = classOf(cls)
        if holder != nil and canCreateHandles(holder.module):
            result = newValueHandle(classValue(holder.klass), holder.module)

proc apiExportClass(m: ThmModuleHandle, name: cstring, cls: ThmClassHandle) {.cdecl.} =
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "export_class")
            return
        let holder = classOf(cls)
        if holder == nil:
            reportError(builder, "ValueError", "export_class: invalid or unloaded class handle")
            return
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
        ## Validate the length before converting csize_t to int: a length that
        ## does not fit the host integer type is rejected, never truncated.
        if uint64(length) > uint64(high(int)):
            reportError(currentApiBuilder(), "OverflowError",
                "value_data: length does not fit the host integer type")
            return
        let size = int(length)
        if size > 0 and data == nil:
            reportError(currentApiBuilder(), "ValueError",
                "value_data: data is NULL with a non-zero length")
            return
        var text = newString(size)
        if size > 0:
            copyMem(addr text[0], data, size)
        result = newValueHandle(bytesValue(text))

proc apiValueBytes(value: ThmValueHandle, length: ptr csize_t): pointer {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if length != nil: length[] = csize_t(0)
        let slot = valueSlot(value)
        if slot == nil or slot.value.kind notin {vkString, vkBytes}:
            return
        let text = if slot.value.kind == vkString: slot.value.stringValue
                   else: slot.value.bytesValue
        if length != nil: length[] = csize_t(text.len)
        ## Borrowed pointer, valid while the handle is alive. An empty string
        ## still returns a valid (non-NULL) pointer with length 0.
        ## `stringValue` may return an empty Nim string whose data pointer is
        ## NULL; running text from thm_data may be empty too. Build a safe
        ## borrowed pointer backed by static storage when empty.
        if text.len == 0:
            result = cast[pointer](cstring(EmptyBorrowedByte))
        else:
            result = cast[pointer](unsafeAddr text[0])

proc apiValueListNew(): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(listValue(newSeq[Value]()))

proc apiListAppend(list, item: ThmValueHandle): cint {.cdecl.} =
    if not hostThreadMatches():
        return cint(THM_STATUS_INVALID_ARGUMENT)
    abiBodyNoModule:
        result = cint(THM_STATUS_ERROR)
        let listSlot = valueSlot(list)
        if listSlot == nil or (item != nil and not isValidValue(item)):
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        if listSlot.value.kind != vkList:
            result = cint(THM_STATUS_TYPE_ERROR)
            return
        listSlot.value.listValue.add(valueOf(item))
        result = cint(THM_STATUS_OK)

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
    if not hostThreadMatches():
        return cint(THM_STATUS_INVALID_ARGUMENT)
    abiBodyNoModule:
        result = cint(THM_STATUS_ERROR)
        let listSlot = valueSlot(list)
        if listSlot == nil or (item != nil and not isValidValue(item)):
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        if listSlot.value.kind != vkList:
            result = cint(THM_STATUS_TYPE_ERROR)
            return
        let itemsLen = listSlot.value.listValue.len
        var actual = int(index)
        if actual < 0:
            actual += itemsLen
        if actual < 0 or actual >= itemsLen:
            setErrorRaw(currentApiBuilder(), "IndexError",
                "list assignment index out of range: " & $index)
            result = cint(THM_STATUS_INDEX_ERROR)
            return
        listSlot.value.listValue[actual] = valueOf(item)
        result = cint(THM_STATUS_OK)

proc apiValueDictNew(): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = newValueHandle(dictValue(initOrderedTable[string, Value]()))

proc apiDictSet(dict, key, value: ThmValueHandle): cint {.cdecl.} =
    if not hostThreadMatches():
        return cint(THM_STATUS_INVALID_ARGUMENT)
    abiBodyNoModule:
        result = cint(THM_STATUS_ERROR)
        let dictSlot = valueSlot(dict)
        if dictSlot == nil or (key != nil and not isValidValue(key)) or
                (value != nil and not isValidValue(value)):
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        if dictSlot.value.kind != vkDict:
            result = cint(THM_STATUS_TYPE_ERROR)
            return
        let keyValue = valueOf(key)
        if not isHashable(keyValue):
            setErrorRaw(currentApiBuilder(), "TypeError", "unhashable dict key")
            result = cint(THM_STATUS_TYPE_ERROR)
            return
        let encoded = hashKey(keyValue)
        dictSlot.value.dictValue[encoded] = valueOf(value)
        dictSlot.value.dictData.originals[encoded] = keyValue
        result = cint(THM_STATUS_OK)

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
        if dictSlot == nil or dictSlot.value.kind != vkDict or
                (key != nil and not isValidValue(key)):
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
        if dictSlot == nil or dictSlot.value.kind != vkDict or
                (key != nil and not isValidValue(key)):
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
                    reportError(currentApiBuilder(), "ValueError",
                        "value_tuple_new: invalid or released element handle")
                    return
                values.add(valueOf(handle))
        result = newValueHandle(tupleValue(values))

proc apiValueKind(value: ThmValueHandle): cint {.cdecl.} =
    if not hostThreadMatches():
        return cint(THM_KIND_OTHER)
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
        if slot == nil or slot.value.kind notin {vkString, vkBytes}: return
        if ok != nil: ok[] = 1
        if not slot.stringCacheReady:
            let text = if slot.value.kind == vkString:
                           slot.value.stringValue
                       else:
                           slot.value.bytesValue
            slot.stringCache = if text.len == 0: "\0" else: text
            slot.stringCacheReady = true
        result = cstring(slot.stringCache)

proc apiValueRepr(value: ThmValueHandle): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if value == nil:
            result = cstring("none")
            return
        let slot = valueSlot(value)
        if slot == nil:
            return
        if slot.reprCache.len == 0:
            slot.reprCache = repr(slot.value)
        result = cstring(slot.reprCache)

proc apiValueTypeName(value: ThmValueHandle): cstring {.cdecl.} =
    abiBodyNoModule:
        result = nil
        if value == nil:
            result = cstring("none")
            return
        let slot = valueSlot(value)
        if slot == nil:
            return
        if slot.typeCache.len == 0:
            slot.typeCache = typeName(slot.value)
        result = cstring(slot.typeCache)

proc apiValueCompare(left, right: ThmValueHandle): cint {.cdecl.} =
    abiBodyNoModule:
        result = cint(0)
        let leftSlot = valueSlot(left)
        let rightSlot = valueSlot(right)
        if leftSlot == nil or rightSlot == nil:
            return
        result = cint(compareValues(leftSlot.value, rightSlot.value))

proc apiValueRetain(value: ThmValueHandle): cint {.cdecl.} =
    if not hostThreadMatches():
        return cint(THM_STATUS_INVALID_ARGUMENT)
    abiBodyNoModule:
        result = cint(THM_STATUS_ERROR)
        let slot = valueSlot(value)
        if slot == nil:
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        slot.refs += 1
        result = cint(THM_STATUS_OK)

proc apiValueRelease(value: ThmValueHandle): cint {.cdecl.} =
    if not hostThreadMatches():
        return cint(THM_STATUS_INVALID_ARGUMENT)
    abiBodyNoModule:
        result = cint(THM_STATUS_ERROR)
        let slot = valueSlot(value)
        if slot == nil:
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        slot.refs -= 1
        if slot.refs <= 0:
            slot.released = true
            slot.value = noneValue()
            valueSlots.del(value)
            ## Remove the handle from its owner's bookkeeping so a later unload
            ## cannot double-release it (bookkeeping tolerates stale entries
            ## too; both sides are safe).
            if slot.owner != nil:
                let index = slot.owner.ownedHandles.find(value)
                if index >= 0:
                    slot.owner.ownedHandles.delete(index)
        result = cint(THM_STATUS_OK)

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
    abiVoid(m):
        let builder = moduleOf(m)
        if builder == nil:
            return
        if not canDefine(builder):
            rejectDuringTeardown(builder, "set_finalizer")
            return
        builder.finalizer = finalizer

proc apiModuleUnloadUnchecked(m: ThmModuleHandle): cint {.cdecl.} =
    ## Module-handle validation is done by the exported entry point (see
    ## `apiModuleUnload`): a stale or unknown handle reports
    ## THM_STATUS_INVALID_ARGUMENT without dereferencing it.
    ## Full unload: runs the finalizer (at most once), releases owned handles,
    ## drops exports, clears class registrations and closes the library.
    abiBody(m):
        result = cint(THM_STATUS_ERROR)
        let builder = moduleOf(m)
        if builder == nil:
            result = cint(THM_STATUS_INVALID_ARGUMENT)
            return
        if builder.state in {msFinalizing, msUnloaded}:
            reportError(builder, "RuntimeError",
                "module_unload: recursive or repeated unload rejected")
            result = cint(THM_STATUS_ERROR)
            return
        unloadModule(builder)
        result = cint(THM_STATUS_OK)

proc apiModuleUnload(m: ThmModuleHandle): cint {.cdecl.} =
    bindHostThread()
    if not hostThreadMatches():
        return cint(THM_STATUS_ERROR)
    if m == nil or not liveModules.hasKey(m):
        return cint(THM_STATUS_INVALID_ARGUMENT)
    let builder = liveModules[m]
    if builder.state == msUnloaded:
        return cint(THM_STATUS_INVALID_ARGUMENT)
    if not threadMatches(builder):
        reportError(builder, "RuntimeError",
            "native ABI called from a different thread")
        return cint(THM_STATUS_ERROR)
    apiModuleUnloadUnchecked(m)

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
        result = newValueHandle(context.arguments[int(index)], context.callBuilder)

proc apiArgsReceiver(args: ThmArgsHandle): ThmValueHandle {.cdecl.} =
    abiBodyNoModule:
        result = nil
        let context = argsContext(args)
        if context != nil and context.hasReceiver:
            result = newValueHandle(context.receiver, context.callBuilder)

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
        result = newValueHandle(context.keywords[int(index)].value, context.callBuilder)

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

proc releaseOwnedHandle(slot: ValueSlot, handle: ThmValueHandle) =
    ## Drops the host's one reference to a module-created handle (used by
    ## unload). A handle retained by native code keeps its extra references.
    if slot.released:
        return
    slot.refs -= 1
    if slot.refs <= 0:
        slot.released = true
        slot.value = noneValue()
        valueSlots.del(handle)

proc runFinalizer(builder: ThmModuleBuilder) =
    ## Runs the module's registered finalizer at most once. The module enters
    ## msFinalizing before user code runs: new exports, class registrations,
    ## callbacks and recursive unloads are rejected; error/context and value
    ## inspector APIs stay available so the finalizer can release its handles.
    if builder == nil or builder.state in {msFinalizing, msUnloaded}:
        return
    builder.finalized = true
    let finalizer = builder.finalizer
    builder.finalizer = nil
    builder.state = msFinalizing
    if finalizer != nil:
        let savedBuilder = currentModuleBuilder
        currentModuleBuilder = builder
        builderStack.add(builder)
        try:
            finalizer(builder.modulePtr)
        except Exception as error:
            ## Finalizer exceptions never cross the C boundary; they are kept
            ## as the module's pending error (observable through diagnostics).
            let (name, message) = errorFromException(error)
            builder.pendingErrorName = name
            builder.pendingErrorMessage = message
        finally:
            if builderStack.len > 0 and builderStack[^1] == builder:
                builderStack.setLen(builderStack.len - 1)
            currentModuleBuilder = savedBuilder

proc newModuleBuilder*(name, path: string,
                       lookup: proc(name: string): Value = nil): ThmModuleBuilder =
    bindHostThread()
    let builder = ThmModuleBuilder(name: name, path: path,
                     exports: initOrderedTable[string, Value](),
                     classes: @[], typeAliases: initOrderedTable[string, string](),
                     sources: @[], pendingErrorName: "", pendingErrorMessage: "",
                     lookup: lookup, ownerThread: getThreadId(), active: true,
                     state: msInitializing, failed: false)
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
    ## pending error fields (returned from `pendingError`). On success the
    ## module moves to msActive; on failure it is marked `failed` so the
    ## loader can run the single cleanup path.
    bindHostThread()
    liveBuilders.add(builder)
    if not threadMatches(builder):
        builder.setPendingError("RuntimeError",
            "native module initialized from a different thread")
        builder.failed = true
        return cint(1)
    builder.clearPendingError()
    builder.state = msInitializing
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
    if result != 0 or builder.pendingErrorName.len > 0 or
            builder.pendingErrorMessage.len > 0:
        builder.failed = true
    else:
        builder.state = msActive

proc unmarketFailedInit*(builder: ThmModuleBuilder) =
    ## Hook used by the loader when a module fails after init (e.g. missing
    ## legacy entry point) so it follows the same cleanup path.
    if builder != nil:
        builder.failed = true

proc unloadModule*(builder: ThmModuleBuilder) =
    ## Runs the module finalizer (once), releases the value handles it created
    ## that native code did not release, drops exports, invalidates class
    ## handles, removes the module from the live registry and closes the
    ## shared library. Safe to call repeatedly; the second call is a no-op.
    if builder == nil or builder.state == msUnloaded or builder.unloaded:
        return
    runFinalizer(builder)
    let savedStack = builderStack
    let savedBuilder = currentModuleBuilder
    builderStack = @[builder]
    currentModuleBuilder = builder
    try:
        for handle in builder.ownedHandles:
            if valueSlots.hasKey(handle):
                releaseOwnedHandle(valueSlots[handle], handle)
    finally:
        builderStack = savedStack
        currentModuleBuilder = savedBuilder
    builder.ownedHandles.setLen(0)
    builder.exports.clear()
    ## Invalidate class handles: a class value obtained earlier can still be
    ## used as a Thm value, but its methods cannot invoke code in the library
    ## that is about to be closed.
    var index = classOrder.len - 1
    while index >= 0:
        let classPtr = classOrder[index]
        let holder = classSlots.getOrDefault(classPtr, nil)
        if holder != nil and holder.module == builder:
            holder.klass.attrs.clear()
            holder.klass.properties.clear()
            classSlots.del(classPtr)
            let liveIndex = liveClassPtrs.find(classPtr)
            if liveIndex >= 0:
                liveClassPtrs.delete(liveIndex)
            classOrder.delete(index)
        dec index
    builder.state = msUnloaded
    builder.unloaded = true
    builder.active = false
    liveModules.del(builder.modulePtr)
    if builder.unloadLibProc != nil and builder.libHandle != nil:
        try:
            builder.unloadLibProc(builder.libHandle)
        except Exception:
            discard
        builder.unloadLibProc = nil
        builder.libHandle = nil
