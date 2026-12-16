#
# Native module ABI for Thm.
#
# Native libraries (`.so` on Linux, `.dll` on Windows, `.dylib` on macOS)
# implement the C entry point declared in `thm.h`:
#
#     int thm_module_init(thm_module *module);
#
# The host passes a `thm_module` whose `api` field points at a table of C
# function pointers (`thm_api`). Native code uses those functions to export
# Thm functions (C callbacks), classes (with native methods, static/class
# methods, properties and attributes), type aliases (`typedef`), values and
# even extra Thm source, without linking against Thm itself. This keeps the
# ABI portable across C, C++, Nim and Zig and across platforms: the module
# only needs its own standard shared-library flags.
#
# All handles (`thm_value*`, `thm_class*`, `thm_args*`) are opaque pointers to
# Nim-managed objects. Handles live for the process lifetime so native code can
# retain them between calls; the module's init and every export keep their
# identity stable while the module is loaded.
#
# The legacy bootstrap entry point `const char *thm_init(void)` (returning a
# Thm source string) is still supported; see `loader.loadNativeSource`.
#
import std/tables

import ../parser/value
import ../runtime/values

type
    ThmModuleBuilder* = ref object
        ## One native module being initialized. Kept alive for the process
        ## lifetime because native code keeps its `thm_module*` pointer.
        name*: string
        path*: string
        exports*: OrderedTable[string, Value]
        classes*: seq[ClassObj]
        typeAliases*: OrderedTable[string, string]
        sources*: seq[string]
        pendingErrorName*: string
        pendingErrorMessage*: string
        lookup*: proc(name: string): Value

    NativeValueObj = ref object
        value: Value

    NativeClassObj = ref object
        klass: ClassObj
        module: ThmModuleBuilder

    NativeArgsObj = ref object
        receiver: Value
        hasReceiver: bool
        arguments: seq[Value]
        keywords: seq[tuple[name: string, value: Value]]
        errorName: string
        errorMessage: string

    # ---- C ABI types -------------------------------------------------------
    # `thm_module` and `thm_args` are defined in `thm.h` with a single opaque
    # `host` pointer; the Nim side passes a pointer to one of these structs.
    ThmModuleC* = object
        api*: pointer
        host*: pointer

    ## Matches `struct thm_class { const thm_api *api; void *host; }` in thm.h
    ## so inline helpers in the header can reach the API table from a class
    ## handle alone.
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

    ThmApi* = object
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

const THM_ABI_VERSION* = 1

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

# Keep every handle alive for the process lifetime. Native modules may store
# `thm_value*` pointers indefinitely (class attributes, module constants), so
# nothing is collected while the process lives.
var liveValues: seq[NativeValueObj] = @[]
var liveClasses: seq[NativeClassObj] = @[]
var liveBuilders: seq[ThmModuleBuilder] = @[]
var liveModulePtrs: seq[ThmModuleHandle] = @[]
var liveClassPtrs: seq[ThmClassHandle] = @[]

proc newValueHandle(value: Value): ThmValueHandle =
    let handle = NativeValueObj(value: value)
    liveValues.add(handle)
    cast[ThmValueHandle](handle)

proc valueOf(handle: ThmValueHandle): Value =
    if handle == nil:
        return noneValue()
    cast[NativeValueObj](handle).value

proc moduleOf(m: ThmModuleHandle): ThmModuleBuilder =
    if m == nil or m.host == nil:
        raise newException(ValueError, "invalid thm_module handle")
    cast[ThmModuleBuilder](m.host)

proc classOf(cls: ThmClassHandle): NativeClassObj =
    if cls == nil or cls.host == nil:
        raise newException(ValueError, "invalid thm_class handle")
    cast[NativeClassObj](cls.host)

proc argsContext(args: ThmArgsHandle): NativeArgsObj =
    if args == nil or args.host == nil:
        return nil
    cast[NativeArgsObj](args.host)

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

proc clearPendingError(builder: ThmModuleBuilder) =
    builder.pendingErrorName = ""
    builder.pendingErrorMessage = ""

proc takePendingError(builder: ThmModuleBuilder): tuple[name, message: string] =
    let errorName =
        if builder.pendingErrorName.len > 0: builder.pendingErrorName
        else: "RuntimeError"
    let errorMessage =
        if builder.pendingErrorMessage.len > 0: builder.pendingErrorMessage
        else: "native module error"
    builder.clearPendingError()
    (errorName, errorMessage)

proc failThm(exceptionName, message: string) {.noreturn.} =
    ## Tagged ValueError: the interpreter turns it into a Thm exception with
    ## the given class name (`rethrow` in interpreter/core.nim).
    raise newException(ValueError, exceptionName & '\0' & message)

# ---- callback plumbing -------------------------------------------------------
#
# Every exported C callback (module function, class method, static/class
# method, property getter/setter) is a `NativeObj` whose Nim `fn` closes over
# a `NativeCallbackContext`. The receiver for method callbacks is stored in
# the interpreter-side `currentNativeReceiver` slot set by `invokeNativeMethod`
# (see interpreter/core.nim) right before invoking the wrapper; plain functions
# and static methods see no receiver.

type
    NativeCallbackContext* = ref object
        builder: ThmModuleBuilder
        modulePtr: ThmModuleHandle
        callback: ThmCFunction
        name: string
        minArgs, maxArgs: int
        isMethod, isStatic, isClassMethod: bool

var currentNativeReceiver* {.threadvar.}: Value
var hasCurrentNativeReceiver* {.threadvar.}: bool

proc setNativeReceiver*(receiver: Value, active: bool) =
    ## Called by the interpreter around `invokeNativeMethod`.
    currentNativeReceiver = receiver
    hasCurrentNativeReceiver = active

proc apiTablePointer(): pointer

proc makeCallbackObject(builder: ThmModuleBuilder, name: string, fn: ThmCFunction,
                        minArgs, maxArgs: int,
                        isMethod, isStatic, isClassMethod: bool): Value =
    let modulePtr = cast[ThmModuleHandle](alloc0(sizeof(ThmModuleC)))
    modulePtr.api = apiTablePointer()
    modulePtr.host = cast[pointer](builder)
    liveModulePtrs.add(modulePtr)
    let context = NativeCallbackContext(builder: builder, modulePtr: modulePtr,
        callback: fn, name: name, minArgs: minArgs, maxArgs: maxArgs,
        isMethod: isMethod, isStatic: isStatic, isClassMethod: isClassMethod)
    proc wrapper(interpreter: RootRef, arguments: seq[Value],
                 keywords: seq[tuple[name: string, value: Value]]): Value =
        let argCount = arguments.len
        if context.minArgs >= 0 and argCount < context.minArgs:
            failThm("TypeError", context.name & "() expects at least " &
                    $context.minArgs & " argument(s), got " & $argCount)
        if context.maxArgs >= 0 and argCount > context.maxArgs:
            failThm("TypeError", context.name & "() expects at most " &
                    $context.maxArgs & " argument(s), got " & $argCount)
        var nativeArgs = NativeArgsObj(arguments: arguments, keywords: keywords)
        if context.isMethod and hasCurrentNativeReceiver:
            nativeArgs.receiver = currentNativeReceiver
            nativeArgs.hasReceiver = true
        var argsC = ThmArgsC(host: cast[pointer](nativeArgs))
        let savedReceiver = currentNativeReceiver
        let savedHasReceiver = hasCurrentNativeReceiver
        currentNativeReceiver = noneValue()
        hasCurrentNativeReceiver = false
        var returned: ThmValueHandle
        try:
            returned = context.callback(context.modulePtr, addr argsC)
        finally:
            currentNativeReceiver = savedReceiver
            hasCurrentNativeReceiver = savedHasReceiver
        if nativeArgs.errorName.len > 0 or nativeArgs.errorMessage.len > 0:
            let exceptionName = if nativeArgs.errorName.len > 0: nativeArgs.errorName
                                else: "RuntimeError"
            failThm(exceptionName, nativeArgs.errorMessage)
        if context.builder.pendingErrorMessage.len > 0:
            let pending = takePendingError(context.builder)
            failThm(pending[0], pending[1])
        if returned == nil:
            failThm("RuntimeError", "native function '" & context.name &
                    "' returned NULL without setting an error")
        valueOf(returned)
    nativeValue(NativeObj(name: name, fn: wrapper, isMethod: isMethod,
                          isStatic: isStatic, isClassMethod: isClassMethod))

# ---- ABI function implementations --------------------------------------------
# Function pointer field order here MUST match the `thm_api` struct in thm.h.

proc apiModuleName(m: ThmModuleHandle): cstring {.cdecl.} =
    if m == nil or m.host == nil: return cstring("")
    cstring(moduleOf(m).name)

proc apiSetError(m: ThmModuleHandle, exceptionName, message: cstring) {.cdecl.} =
    ## Records a module-level error (used from `thm_module_init`) or the error
    ## for the current callback when called with the callback's module handle.
    let builder = moduleOf(m)
    builder.pendingErrorName = if exceptionName == nil: "" else: $exceptionName
    builder.pendingErrorMessage = if message == nil: "" else: $message

proc apiExportValue(m: ThmModuleHandle, name: cstring, value: ThmValueHandle) {.cdecl.} =
    if name == nil or m == nil or m.host == nil: return
    moduleOf(m).exports[$name] = valueOf(value)

proc apiExportFunction(m: ThmModuleHandle, name: cstring, fn: ThmCFunction,
                       minArgs, maxArgs: cint) {.cdecl.} =
    if name == nil or fn == nil or m == nil or m.host == nil: return
    let builder = moduleOf(m)
    builder.exports[$name] = makeCallbackObject(builder, $name, fn,
        int(minArgs), int(maxArgs), false, false, false)

proc apiExportSource(m: ThmModuleHandle, source: cstring) {.cdecl.} =
    if source == nil or m == nil or m.host == nil: return
    moduleOf(m).sources.add($source)

proc apiExportType(m: ThmModuleHandle, name, typeExpression: cstring) {.cdecl.} =
    if name == nil or typeExpression == nil or m == nil or m.host == nil: return
    moduleOf(m).typeAliases[$name] = $typeExpression

proc apiClassNew(m: ThmModuleHandle, name, baseName: cstring): ThmClassHandle {.cdecl.} =
    if name == nil or m == nil or m.host == nil: return nil
    let builder = moduleOf(m)
    let className = $name
    var bases: seq[Value] = @[]
    if baseName != nil and baseName.len > 0:
        let base = $baseName
        if base in builder.exports:
            bases.add(builder.exports[base])
        elif builder.lookup != nil:
            let found = builder.lookup(base)
            if found.kind == vkClass:
                bases.add(found)
        if bases.len == 0:
            builder.pendingErrorName = "TypeError"
            builder.pendingErrorMessage = "native class '" & className &
                "' has an unknown base class '" & base & "'"
            return nil
    var klass = ClassObj(name: className, bases: bases, generics: @[],
                         attrs: initTable[string, Value](),
                         properties: initTable[string, PropertyObj](),
                         mro: @[])
    var mro = @[classValue(klass)]
    for base in bases:
        for entry in base.classValue.mro:
            if entry.kind != vkClass or entry.classValue == klass:
                continue
            var present = false
            for existing in mro:
                if existing.kind == vkClass and existing.classValue == entry.classValue:
                    present = true
                    break
            if not present:
                mro.add(entry)
    klass.mro = mro
    builder.classes.add(klass)
    let handle = NativeClassObj(klass: klass, module: builder)
    liveClasses.add(handle)
    let classC = cast[ThmClassHandle](alloc0(sizeof(ThmClassC)))
    classC.api = apiTablePointer()
    classC.host = cast[pointer](handle)
    liveClassPtrs.add(classC)   # keep the allocation alive (never freed)
    classC

proc apiClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                    minArgs, maxArgs: cint) {.cdecl.} =
    if cls == nil or name == nil or fn == nil: return
    let holder = classOf(cls)
    holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
        int(minArgs), int(maxArgs), true, false, false)

proc apiClassStaticMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                          minArgs, maxArgs: cint) {.cdecl.} =
    if cls == nil or name == nil or fn == nil: return
    let holder = classOf(cls)
    holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
        int(minArgs), int(maxArgs), false, true, false)

proc apiClassClassMethod(cls: ThmClassHandle, name: cstring, fn: ThmCFunction,
                         minArgs, maxArgs: cint) {.cdecl.} =
    if cls == nil or name == nil or fn == nil: return
    let holder = classOf(cls)
    holder.klass.attrs[$name] = makeCallbackObject(holder.module, $name, fn,
        int(minArgs), int(maxArgs), true, false, true)

proc apiClassProperty(cls: ThmClassHandle, name: cstring, getter, setter: ThmCFunction) {.cdecl.} =
    if cls == nil or name == nil: return
    let holder = classOf(cls)
    var prop = PropertyObj(getter: noneValue(), setter: noneValue(), deleter: noneValue())
    let propertyName = $name
    # Properties are invoked by the interpreter as
    #   getter(instance) / setter(instance, value)
    # with the instance as positional argument 0. Adapt that to the native
    # callback convention (receiver via thm_args_receiver, value arguments
    # separate) with a plain wrapper around each native callback.
    proc propertyWrapper(builder: ThmModuleBuilder, label: string,
                         fn: ThmCFunction, minArgs, maxArgs: int): Value =
        let modulePtr = cast[ThmModuleHandle](alloc0(sizeof(ThmModuleC)))
        modulePtr.api = apiTablePointer()
        modulePtr.host = cast[pointer](builder)
        liveModulePtrs.add(modulePtr)
        let callback = fn
        let callbackName = label
        let low = minArgs
        let high = maxArgs
        proc wrapper(interpreter: RootRef, arguments: seq[Value],
                     keywords: seq[tuple[name: string, value: Value]]): Value =
            var receiver = noneValue()
            var userArguments: seq[Value] = @[]
            if arguments.len > 0:
                receiver = arguments[0]
                if arguments.len > 1:
                    userArguments = arguments[1 .. ^1]
            let argCount = userArguments.len
            if low >= 0 and argCount < low:
                failThm("TypeError", callbackName & "() expects at least " &
                        $low & " argument(s), got " & $argCount)
            if high >= 0 and argCount > high:
                failThm("TypeError", callbackName & "() expects at most " &
                        $high & " argument(s), got " & $argCount)
            var nativeArgs = NativeArgsObj(receiver: receiver,
                hasReceiver: receiver.kind != vkNone, arguments: userArguments)
            var argsC = ThmArgsC(host: cast[pointer](nativeArgs))
            let returned = callback(modulePtr, addr argsC)
            if nativeArgs.errorName.len > 0 or nativeArgs.errorMessage.len > 0:
                let exceptionName = if nativeArgs.errorName.len > 0: nativeArgs.errorName
                                    else: "RuntimeError"
                failThm(exceptionName, nativeArgs.errorMessage)
            if builder.pendingErrorMessage.len > 0:
                let pending = takePendingError(builder)
                failThm(pending[0], pending[1])
            if returned == nil:
                failThm("RuntimeError", "native property '" & callbackName &
                        "' returned NULL without setting an error")
            valueOf(returned)
        nativeValue(NativeObj(name: label, fn: wrapper))
    if getter != nil:
        prop.getter = propertyWrapper(holder.module, propertyName & ".get",
                                      getter, 0, 0)
    if setter != nil:
        prop.setter = propertyWrapper(holder.module, propertyName & ".set",
                                      setter, 1, 1)
    holder.klass.properties[propertyName] = prop

proc apiClassAttribute(cls: ThmClassHandle, name: cstring, value: ThmValueHandle) {.cdecl.} =
    if cls == nil or name == nil: return
    classOf(cls).klass.attrs[$name] = valueOf(value)

proc apiClassValue(cls: ThmClassHandle): ThmValueHandle {.cdecl.} =
    if cls == nil: return nil
    newValueHandle(classValue(classOf(cls).klass))

proc apiExportClass(m: ThmModuleHandle, name: cstring, cls: ThmClassHandle) {.cdecl.} =
    if cls == nil or m == nil or m.host == nil: return
    let holder = classOf(cls)
    let exportName =
        if name != nil and name.len > 0: $name else: holder.klass.name
    if exportName.len == 0: return
    moduleOf(m).exports[exportName] = classValue(holder.klass)

proc apiValueNone(): ThmValueHandle {.cdecl.} =
    newValueHandle(noneValue())

proc apiValueBool(value: cint): ThmValueHandle {.cdecl.} =
    newValueHandle(boolValue(value != 0))

proc apiValueInt(value: int64): ThmValueHandle {.cdecl.} =
    newValueHandle(intValue(int(value)))

proc apiValueFloat(value: cdouble): ThmValueHandle {.cdecl.} =
    newValueHandle(floatValue(float(value)))

proc apiValueString(value: cstring): ThmValueHandle {.cdecl.} =
    newValueHandle(stringValue(if value == nil: "" else: $value))

proc apiValueListNew(): ThmValueHandle {.cdecl.} =
    newValueHandle(listValue(newSeq[Value]()))

proc apiListAppend(list, item: ThmValueHandle): cint {.cdecl.} =
    if list == nil: return 0
    let value = valueOf(list)
    if value.kind != vkList: return 0
    value.listValue.add(valueOf(item))
    1

proc apiValueDictNew(): ThmValueHandle {.cdecl.} =
    newValueHandle(dictValue(initOrderedTable[string, Value]()))

proc apiDictSet(dict, key, value: ThmValueHandle): cint {.cdecl.} =
    if dict == nil: return 0
    let dictValueObj = valueOf(dict)
    if dictValueObj.kind != vkDict: return 0
    let keyValue = valueOf(key)
    let encoded = hashKey(keyValue)
    dictValueObj.dictValue[encoded] = valueOf(value)
    dictValueObj.dictData.originals[encoded] = keyValue
    1

proc apiValueTupleNew(count: cint, items: ptr ThmValueHandle): ThmValueHandle {.cdecl.} =
    var values: seq[Value] = @[]
    if count > 0 and items != nil:
        let array = cast[ptr UncheckedArray[ThmValueHandle]](items)
        for index in 0 ..< int(count):
            values.add(valueOf(array[index]))
    newValueHandle(tupleValue(values))

proc apiValueKind(value: ThmValueHandle): cint {.cdecl.} =
    if value == nil: return cint(THM_KIND_NONE)
    valueKindOf(valueOf(value))

proc apiValueAsInt(value: ThmValueHandle, ok: ptr cint): int64 {.cdecl.} =
    if ok != nil: ok[] = 0
    if value == nil: return 0
    let v = valueOf(value)
    case v.kind
    of vkInt:
        if ok != nil: ok[] = 1
        return int64(v.intValue)
    of vkBool:
        if ok != nil: ok[] = 1
        return int64(if v.boolValue: 1 else: 0)
    else: return 0

proc apiValueAsFloat(value: ThmValueHandle, ok: ptr cint): cdouble {.cdecl.} =
    if ok != nil: ok[] = 0
    if value == nil: return 0
    let v = valueOf(value)
    case v.kind
    of vkFloat:
        if ok != nil: ok[] = 1
        return cdouble(v.floatValue)
    of vkInt:
        if ok != nil: ok[] = 1
        return cdouble(v.intValue)
    else: return 0

proc apiValueAsBool(value: ThmValueHandle, ok: ptr cint): cint {.cdecl.} =
    if ok != nil: ok[] = 0
    if value == nil: return 0
    let v = valueOf(value)
    if v.kind != vkBool: return 0
    if ok != nil: ok[] = 1
    if v.boolValue: 1 else: 0

proc apiValueAsString(value: ThmValueHandle, ok: ptr cint): cstring {.cdecl.} =
    if ok != nil: ok[] = 0
    if value == nil: return nil
    let v = valueOf(value)
    if v.kind != vkString: return nil
    if ok != nil: ok[] = 1
    cstring(v.stringValue)

proc apiArgsCount(args: ThmArgsHandle): cint {.cdecl.} =
    let context = argsContext(args)
    if context == nil: return 0
    cint(context.arguments.len)

proc apiArgsAt(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.} =
    let context = argsContext(args)
    if context == nil: return nil
    if index < 0 or int(index) >= context.arguments.len: return nil
    newValueHandle(context.arguments[int(index)])

proc apiArgsReceiver(args: ThmArgsHandle): ThmValueHandle {.cdecl.} =
    let context = argsContext(args)
    if context == nil or not context.hasReceiver: return nil
    newValueHandle(context.receiver)

proc apiArgsKeywordCount(args: ThmArgsHandle): cint {.cdecl.} =
    let context = argsContext(args)
    if context == nil: return 0
    cint(context.keywords.len)

proc apiArgsKeywordName(args: ThmArgsHandle, index: cint): cstring {.cdecl.} =
    let context = argsContext(args)
    if context == nil: return nil
    if index < 0 or int(index) >= context.keywords.len: return nil
    cstring(context.keywords[int(index)].name)

proc apiArgsKeywordValue(args: ThmArgsHandle, index: cint): ThmValueHandle {.cdecl.} =
    let context = argsContext(args)
    if context == nil: return nil
    if index < 0 or int(index) >= context.keywords.len: return nil
    newValueHandle(context.keywords[int(index)].value)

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
)

proc apiTablePointer(): pointer = addr nativeApiInstance

proc newModuleBuilder*(name, path: string,
                       lookup: proc(name: string): Value = nil): ThmModuleBuilder =
    ThmModuleBuilder(name: name, path: path,
                     exports: initOrderedTable[string, Value](),
                     classes: @[], typeAliases: initOrderedTable[string, string](),
                     sources: @[], pendingErrorName: "", pendingErrorMessage: "",
                     lookup: lookup)

proc callModuleInit*(builder: ThmModuleBuilder,
                     initProc: proc(module: ThmModuleHandle): cint {.cdecl.}): cint =
    ## Calls `thm_module_init(thm_module*)`. The builder stays registered so
    ## callbacks made later through the module handle remain valid.
    liveBuilders.add(builder)
    let modulePtr = cast[ThmModuleHandle](alloc0(sizeof(ThmModuleC)))
    modulePtr.api = apiTablePointer()
    modulePtr.host = cast[pointer](builder)
    liveModulePtrs.add(modulePtr)
    builder.clearPendingError()
    result = initProc(modulePtr)
