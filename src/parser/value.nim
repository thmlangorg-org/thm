#
# Core runtime value representation of Thm.
#
# `Value` is a tagged union covering every runtime value. Composite values hold
# Nim sequences / tables, which are GC-managed and shared between copies, so a
# list stored in two variables is one object (reference semantics, like
# Python). User-defined values (functions, classes, instances, modules) point
# at dedicated objects declared here as well.
#
# This module depends on nothing but std libraries so that both the AST and the
# environment can use it without an import cycle.
#

import std/tables

type
    ## Heap cells make mutable containers shared by reference: copying a Value
    ## copies the `ref`, never the elements.
    ListCell* = ref object
        items*: seq[Value]
    SeqCell* = ref object
        items*: seq[Value]
    DictCell* = ref object
        entries*: OrderedTable[string, Value]
        ## encoded key -> the original key value, for faithful repr/iteration
        originals*: Table[string, Value]

    SourceLocation* = object
        file*: string
        line*: int
        column*: int

    ## Base type of every AST node. Declared here so that executable objects
    ## below can hold AST references without importing the AST module.
    ExprDef* = ref object of RootObj

    ValueKind* = enum
        vkInt, vkFloat, vkString, vkBytes, vkBool, vkNone,
        vkList, vkDict, vkSet, vkTuple,
        vkFunction, vkNative, vkClass, vkInstance, vkBoundMethod, vkProperty,
        vkModule, vkGenerator

    Parameter* = object
        name*: string
        typeName*: string
        ## default value expression, evaluated at declaration time
        defaultValue*: ExprDef
        ## `*args`
        isVarargs*: bool
        ## `**kwargs`
        isKwargs*: bool
        ## may not be passed by name
        positionalOnly*: bool
        ## declared after a bare `*`; may only be passed by name
        keywordOnly*: bool

    FunctionObj* = ref object
        name*: string
        parameters*: seq[Parameter]
        returnType*: string
        generics*: seq[string]
        body*: seq[ExprDef]
        isAsync*: bool
        isGenerator*: bool
        ## methods declared in a class body receive the instance first
        isMethod*: bool
        ## method declared without an explicit leading `self` parameter:
        ## `func greet(name: str)` inside a class body receives an implicit
        ## `self` (like Python's `self`-less method style in this language)
        injectSelf*: bool
        ## class whose body declares the method (used by `super`)
        ownerClass*: Value
        source*: SourceLocation
        ## environment captured at declaration time (closures)
        closureEnvironment*: RootRef
        ## default values, evaluated at declaration time
        defaults*: seq[Value]
        decorators*: seq[ExprDef]

    NativeFn* = proc(interpreter: RootRef, arguments: seq[Value],
                     keywords: seq[tuple[name: string, value: Value]]): Value

    NativeObj* = ref object
        name*: string
        fn*: NativeFn
        receiver*: Value
        ## native functions installed as class methods receive the receiver
        ## (instance, or class for `@classmethod`) separately from the
        ## positional arguments. See `modules/native_abi`.
        isMethod*: bool
        isStatic*: bool
        isClassMethod*: bool

    ClassObj* = ref object
        name*: string
        generics*: seq[string]
        bases*: seq[Value]
        attrs*: Table[string, Value]
        properties*: Table[string, PropertyObj]
        mro*: seq[Value]
        isException*: bool
        parentException*: string
        source*: SourceLocation

    InstanceObj* = ref object
        klass*: Value
        fields*: Table[string, Value]
        ## set on a `super(...)` proxy: the real receiver to bind methods to
        superReceiver*: Value

    BoundMethodObj* = ref object
        function*: Value
        receiver*: Value
        ## `@staticmethod`: do not inject the receiver
        isStatic*: bool
        ## `@classmethod`: the receiver is the class
        isClassMethod*: bool

    PropertyObj* = ref object
        getter*: Value
        setter*: Value
        deleter*: Value

    ModuleObj* = ref object
        name*: string
        path*: string
        namespace*: Table[string, Value]
    GeneratorObj* = ref object
        ## A suspended generator frame: the interpreter-owned state lives in a
        ## hook object (`state`) so this module stays free of interpreter types.
        ## It is created suspended at the first statement and resumes lazily
        ## on every `next()` / `for` iteration; nothing is eagerly collected.
        state*: RootRef
        ## user-visible generator name for repr / errors
        name*: string
        owner*: RootRef
        ## true once the generator can never yield again (finished/closed)
        exhausted*: bool

    Value* = object
        case kind*: ValueKind
        of vkInt:
            intValue*: int
        of vkFloat:
            floatValue*: float
        of vkString:
            stringValue*: string
        of vkBytes:
            bytesValue*: string
        of vkBool:
            boolValue*: bool
        of vkNone:
            discard
        of vkList:
            listData*: ListCell
        of vkDict:
            dictData*: DictCell
        of vkTuple:
            tupleData*: SeqCell
        of vkSet:
            setData*: SeqCell
        of vkFunction:
            functionValue*: FunctionObj
        of vkNative:
            nativeValue*: NativeObj
        of vkClass:
            classValue*: ClassObj
        of vkInstance:
            instanceValue*: InstanceObj
        of vkBoundMethod:
            boundValue*: BoundMethodObj
        of vkProperty:
            propertyValue*: PropertyObj
        of vkModule:
            moduleValue*: ModuleObj
        of vkGenerator:
            generatorValue*: GeneratorObj

# ---- container accessors -----------------------------------------------------

proc dictValue*(value: Value): var OrderedTable[string, Value] =
    ## The shared entry storage of a dict.
    value.dictData.entries

proc listValue*(value: Value): var seq[Value] =
    ## The shared element storage of a list.
    value.listData.items

proc setList*(value: Value, items: seq[Value]) =
    value.listData.items = items

proc tupleValue*(value: Value): var seq[Value] =
    value.tupleData.items

proc setTuple*(value: Value, items: seq[Value]) =
    value.tupleData.items = items

proc setValue*(value: Value): var seq[Value] =
    value.setData.items

proc setSet*(value: Value, items: seq[Value]) =
    value.setData.items = items

# ---- reference sharing -------------------------------------------------------

proc share*(value: Value): Value =
    ## Containers are shared through their heap cell, so a plain copy already
    ## shares them; this helper documents intent at lookup sites.
    value

# ---- constructors ------------------------------------------------------------

proc intValue*(value: int): Value = Value(kind: vkInt, intValue: value)
proc floatValue*(value: float): Value = Value(kind: vkFloat, floatValue: value)
proc stringValue*(value: string): Value = Value(kind: vkString,
        stringValue: value)
proc bytesValue*(value: string): Value = Value(kind: vkBytes,
        bytesValue: value)
proc boolValue*(value: bool): Value = Value(kind: vkBool, boolValue: value)
proc noneValue*(): Value = Value(kind: vkNone)
proc listValue*(values: seq[Value]): Value =
    Value(kind: vkList, listData: ListCell(items: values))
proc dictValue*(values: OrderedTable[string, Value]): Value =
    Value(kind: vkDict, dictData: DictCell(entries: values))
proc tupleValue*(values: seq[Value]): Value =
    Value(kind: vkTuple, tupleData: SeqCell(items: values))
proc setValue*(values: seq[Value]): Value =
    Value(kind: vkSet, setData: SeqCell(items: values))
proc functionValue*(function: FunctionObj): Value =
    Value(kind: vkFunction, functionValue: function)
proc nativeValue*(native: NativeObj): Value =
    Value(kind: vkNative, nativeValue: native)
proc classValue*(klass: ClassObj): Value = Value(kind: vkClass,
        classValue: klass)
proc instanceValue*(instance: InstanceObj): Value =
    Value(kind: vkInstance, instanceValue: instance)
proc boundValue*(bound: BoundMethodObj): Value =
    Value(kind: vkBoundMethod, boundValue: bound)
proc propertyValue*(propertyObj: PropertyObj): Value =
    Value(kind: vkProperty, propertyValue: propertyObj)
proc moduleValue*(module: ModuleObj): Value =
    Value(kind: vkModule, moduleValue: module)
proc generatorValue*(generator: GeneratorObj): Value =
    Value(kind: vkGenerator, generatorValue: generator)

