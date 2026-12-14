
#[
    
    This module defines the abstract syntax tree (AST) for the parser.
    the thm structure is based on the visitor pattern, which allows for easy traversal and manipulation of the AST nodes.
]#

from token import Token
import std/tables

type
    ValueKind* = enum
        vkInt, vkFloat, vkString, vkBool, vkNone,
        vkList, vkDict, vkTuple, vkSet, vkFunction, vkClass, vkInstance

    Value* = object
        case kind*: ValueKind
        of vkInt:
            intValue*: int
        of vkFloat:
            floatValue*: float
        of vkString:
            stringValue*: string
        of vkBool:
            boolValue*:bool
        of vkNone:
            discard
        of vkList:
            listValue*: seq[Value]
        of vkDict:
            dictValue*: Table[string, Value]
        of vkTuple:
            tupleValue*: seq[Value]
        of vkSet:
            setValue*: seq[Value]
        of vkFunction:
            functionName*: string
        of vkClass:
            className*: string
        of vkInstance:
            instanceName*: string

    SourceLocation* = object
        line*: int
        column*: int

    Expr* = ref object of RootObj
        sourceLoc*: SourceLocation

    StringExpr* = ref object of Expr
        value*: string

    FStringExpr* = ref object of Expr
        parts*: seq[Expr]
    IntegerExpr* = ref object of Expr
        value*: int
    
    FloatExpr* = ref object of Expr
        value*: float
    BoolExpr* = ref object of Expr
        value*: bool
    NoneExpr* = ref object of Expr
    IdentifierExpr* = ref object of Expr
        name*: string
    BinaryExpr* = ref object of Expr
        left*: Expr
        right*: Expr
        opr*: Token
    UnaryExpr* = ref object of Expr
        operand*: Expr
        opr*: Token
    AssignmentExpr* = ref object of Expr
        name*: string
        value*: Expr
        typeName*: string
        operatorKind*: Token
        target*: Expr
    CallExpr* = ref object of Expr
        callee*: Expr
        arguments*: seq[Expr]
        keywordArguments*: seq[tuple[name: string, value: Expr]]

    ListExpr* = ref object of Expr
        elements*: seq[Expr]
    DictExpr* = ref object of Expr
        keys*: seq[Expr]
        values*: seq[Expr]
    TupleExpr* = ref object of Expr
        elements*: seq[Expr]
    SetExpr* = ref object of Expr
        elements*: seq[Expr]
    IndexExpr* = ref object of Expr
        objectExpr*: Expr
        index*: Expr
    AttributeExpr* = ref object of Expr
        objectExpr*: Expr
        attribute*: string
    BlockExpr* = ref object of Expr
        statements*: seq[Expr]

    Parameter* = object
        name*: string
        typeName*: string
        defaultValue*: Expr

    FunctionExpr* = ref object of Expr
        name*: string
        parameters*: seq[Parameter]
        returnType*: string
        generics*: seq[string]
        body*: seq[Expr]
        isAsync*: bool
        decorators*: seq[Expr]

    IfExpr* = ref object of Expr
        condition*: Expr
        thenBranch*: seq[Expr]
        elifBranches*: seq[tuple[condition: Expr, body: seq[Expr]]]
        elseBranch*: seq[Expr]
    WhileExpr* = ref object of Expr
        condition*: Expr
        body*: seq[Expr]
    ForExpr* = ref object of Expr
        target*: string
        iterable*: Expr
        body*: seq[Expr]
    ReturnExpr* = ref object of Expr
        value*: Expr
    BreakExpr* = ref object of Expr
    ContinueExpr* = ref object of Expr
    PassExpr* = ref object of Expr
    RaiseExpr* = ref object of Expr
        exceptionName*: string
        argument*: Expr
    ExceptClause* = object
        exceptionName*: string
        alias*: string
        body*: seq[Expr]
    TryExpr* = ref object of Expr
        tryBody*: seq[Expr]
        exceptClauses*: seq[ExceptClause]
        finallyBody*: seq[Expr]

    ClassExpr* = ref object of Expr
        name*: string
        bases*: seq[Expr]
        body*: seq[Expr]
    TypeDefExpr* = ref object of Expr
        name*: string
        unionTypes*: seq[string]
    ImportExpr* = ref object of Expr
        moduleName*: string
        names*: seq[string]
        aliases*: seq[string]
        isFrom*: bool
    LambdaExpr* = ref object of Expr
        parameters*: seq[Parameter]
        body*: Expr
    AwaitExpr* = ref object of Expr
        value*: Expr
    TernaryExpr* = ref object of Expr
        thenExpr*: Expr
        condition*: Expr
        elseExpr*: Expr
    
    

    Visitor* = ref object of RootObj


#================================================================


type
    Programs* = object
        statements*: seq[Expr]

proc intValue*(value: int): Value =
    Value(kind: vkInt, intValue: value)

proc floatValue*(value: float): Value =
    Value(kind: vkFloat, floatValue: value)

proc stringValue*(value: string): Value =
    Value(kind: vkString, stringValue: value)

proc boolValue*(value: bool): Value =
    Value(kind: vkBool, boolValue: value)

proc noneValue*(): Value =
    Value(kind: vkNone)

proc listValue*(values: seq[Value]): Value =
    Value(kind: vkList, listValue: values)

proc dictValue*(values: Table[string, Value]): Value =
    Value(kind: vkDict, dictValue: values)

proc tupleValue*(values: seq[Value]): Value =
    Value(kind: vkTuple, tupleValue: values)

proc setValue*(values: seq[Value]): Value =
    Value(kind: vkSet, setValue: values)

proc functionValue*(name: string): Value =
    Value(kind: vkFunction, functionName: name)

proc classValue*(name: string): Value =
    Value(kind: vkClass, className: name)

proc instanceValue*(name: string): Value =
    Value(kind: vkInstance, instanceName: name)

method visitStringExpr*(self: Visitor, expr: StringExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement string expressions")

method visitFstringExpr*(self: Visitor, expr: FStringExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement f-string expressions")

method visitIntegerExpr*(self: Visitor, expr: IntegerExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement integer expressions")

method visitFloatExpr*(self: Visitor, expr: FloatExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement float expressions")

method visitBoolExpr*(self: Visitor, expr: BoolExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement boolean expressions")

method visitNoneExpr*(self: Visitor, expr: NoneExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement none expressions")

method visitIdentifierExpr*(self: Visitor, expr: IdentifierExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement identifier expressions")

method visitBinaryExpr*(self: Visitor, expr: BinaryExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement binary expressions")

method visitUnaryExpr*(self: Visitor, expr: UnaryExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement unary expressions")

method visitAssignmentExpr*(self: Visitor, expr: AssignmentExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement assignment expressions")

method visitCallExpr*(self: Visitor, expr: CallExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement call expressions")

method visitListExpr*(self: Visitor, expr: ListExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement list expressions")
method visitDictExpr*(self: Visitor, expr: DictExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement dictionary expressions")
method visitTupleExpr*(self: Visitor, expr: TupleExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement tuple expressions")
method visitSetExpr*(self: Visitor, expr: SetExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement set expressions")
method visitIndexExpr*(self: Visitor, expr: IndexExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement index expressions")
method visitAttributeExpr*(self: Visitor, expr: AttributeExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement attribute expressions")
method visitBlockExpr*(self: Visitor, expr: BlockExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement block expressions")
method visitFunctionExpr*(self: Visitor, expr: FunctionExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement function expressions")
method visitIfExpr*(self: Visitor, expr: IfExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement if expressions")
method visitWhileExpr*(self: Visitor, expr: WhileExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement while expressions")
method visitForExpr*(self: Visitor, expr: ForExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement for expressions")
method visitReturnExpr*(self: Visitor, expr: ReturnExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement return expressions")
method visitBreakExpr*(self: Visitor, expr: BreakExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement break expressions")
method visitContinueExpr*(self: Visitor, expr: ContinueExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement continue expressions")
method visitPassExpr*(self: Visitor, expr: PassExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement pass expressions")
method visitRaiseExpr*(self: Visitor, expr: RaiseExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement raise expressions")
method visitTryExpr*(self: Visitor, expr: TryExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement try expressions")
method visitClassExpr*(self: Visitor, expr: ClassExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement class expressions")
method visitTypeDefExpr*(self: Visitor, expr: TypeDefExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement typedef expressions")
method visitImportExpr*(self: Visitor, expr: ImportExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement import expressions")
method visitLambdaExpr*(self: Visitor, expr: LambdaExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement lambda expressions")
method visitAwaitExpr*(self: Visitor, expr: AwaitExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement await expressions")
method visitTernaryExpr*(self: Visitor, expr: TernaryExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement ternary expressions")


#========================================================




method accept*(self: Expr, visitor: Visitor): Value {.base.} =
    raise newException(ValueError, "Unsupported expression")

method accept*(self: StringExpr, visitor: Visitor): Value =
    visitor.visitStringExpr(self)

method accept*(self: FStringExpr, visitor: Visitor): Value =
    visitor.visitFstringExpr(self)

method accept*(self: IntegerExpr, visitor: Visitor): Value =
    visitor.visitIntegerExpr(self)

method accept*(self: FloatExpr, visitor: Visitor): Value =
    visitor.visitFloatExpr(self)

method accept*(self: BoolExpr, visitor: Visitor): Value =
    visitor.visitBoolExpr(self)

method accept*(self: NoneExpr, visitor: Visitor): Value =
    visitor.visitNoneExpr(self)

method accept*(self: IdentifierExpr, visitor: Visitor): Value =
    visitor.visitIdentifierExpr(self)

method accept*(self: BinaryExpr, visitor: Visitor): Value =
    visitor.visitBinaryExpr(self)

method accept*(self: UnaryExpr, visitor: Visitor): Value =
    visitor.visitUnaryExpr(self)

method accept*(self: AssignmentExpr, visitor: Visitor): Value =
    visitor.visitAssignmentExpr(self)

method accept*(self: CallExpr, visitor: Visitor): Value =
    visitor.visitCallExpr(self)

method accept*(self: ListExpr, visitor: Visitor): Value = visitor.visitListExpr(self)
method accept*(self: DictExpr, visitor: Visitor): Value = visitor.visitDictExpr(self)
method accept*(self: TupleExpr, visitor: Visitor): Value = visitor.visitTupleExpr(self)
method accept*(self: SetExpr, visitor: Visitor): Value = visitor.visitSetExpr(self)
method accept*(self: IndexExpr, visitor: Visitor): Value = visitor.visitIndexExpr(self)
method accept*(self: AttributeExpr, visitor: Visitor): Value = visitor.visitAttributeExpr(self)
method accept*(self: BlockExpr, visitor: Visitor): Value = visitor.visitBlockExpr(self)
method accept*(self: FunctionExpr, visitor: Visitor): Value = visitor.visitFunctionExpr(self)
method accept*(self: IfExpr, visitor: Visitor): Value = visitor.visitIfExpr(self)
method accept*(self: WhileExpr, visitor: Visitor): Value = visitor.visitWhileExpr(self)
method accept*(self: ForExpr, visitor: Visitor): Value = visitor.visitForExpr(self)
method accept*(self: ReturnExpr, visitor: Visitor): Value = visitor.visitReturnExpr(self)
method accept*(self: BreakExpr, visitor: Visitor): Value = visitor.visitBreakExpr(self)
method accept*(self: ContinueExpr, visitor: Visitor): Value = visitor.visitContinueExpr(self)
method accept*(self: PassExpr, visitor: Visitor): Value = visitor.visitPassExpr(self)
method accept*(self: RaiseExpr, visitor: Visitor): Value = visitor.visitRaiseExpr(self)
method accept*(self: TryExpr, visitor: Visitor): Value = visitor.visitTryExpr(self)
method accept*(self: ClassExpr, visitor: Visitor): Value = visitor.visitClassExpr(self)
method accept*(self: TypeDefExpr, visitor: Visitor): Value = visitor.visitTypeDefExpr(self)
method accept*(self: ImportExpr, visitor: Visitor): Value = visitor.visitImportExpr(self)
method accept*(self: LambdaExpr, visitor: Visitor): Value = visitor.visitLambdaExpr(self)
method accept*(self: AwaitExpr, visitor: Visitor): Value = visitor.visitAwaitExpr(self)
method accept*(self: TernaryExpr, visitor: Visitor): Value = visitor.visitTernaryExpr(self)