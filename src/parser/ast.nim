#
# Abstract syntax tree for Thm.
#
# Every node is a `ref object` derived from `Expr`. `sourceLoc` records the
# position of the first token of the node so runtime errors can point at the
# real source line. The interpreter is a `Visitor`: dispatch happens through
# `accept`, and every concrete node has a `visit*` method plus an `accept`
# method (see the bottom of this file).
#
# Value representation lives here as well because the runtime, the module
# loader and the environment all need it. Composite values are passed around
# by reference (`seq`/`OrderedTable` are GC-managed shared cells in Nim), so a
# list stored in two variables is one object, as in Python.
#

# Runtime values are declared in `value.nim` and re-exported here.

import std/tables
import token
import value

export value

type
    # ---- expressions -------------------------------------------------------

    Expr* = ref object of ExprDef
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

    CompareExpr* = ref object of Expr
        ## Chained comparison: `operands[i] op[i] operands[i+1]`; each operand
        ## after the first is evaluated at most once.
        operands*: seq[Expr]
        operators*: seq[Token]

    AssignmentExpr* = ref object of Expr
        ## `target = value`, or `name = value` when `target` is nil.
        ## For augmented assignment (`+=`, ...) `operatorKind` is the compound
        ## operator and the target is evaluated and read exactly once.
        name*: string
        value*: Expr
        typeName*: string
        operatorKind*: Token
        target*: Expr
        ## `global a, b`: names that assignment writes into the module scope
        globalNames*: seq[string]

    TargetExpr* = ref object of Expr
        ## Tuple/list unpacking target: `a, b = ...` or `for a, b in ...`
        elements*: seq[Expr]
        rest*: Expr
        kind*: TokenKind ## LBracket for list patterns, else tuple

    RestTargetExpr* = ref object of Expr
        ## The starred target of an unpacking pattern: `*rest`, `*obj.attr`,
        ## `*items[0]`.  At most one per unpacking level.
        target*: Expr

    CallArgKind* = enum
        argPositional, argKeyword, argStar, argStarStar

    CallArgument* = object
        kind*: CallArgKind
        name*: string
        value*: Expr

    CallExpr* = ref object of Expr
        callee*: Expr
        argumentList*: seq[CallArgument]
        ## Convenience views kept in sync by the parser: positional arguments
        ## (including *spread and except keywords) and name/value pairs.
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

    SliceExpr* = ref object of Expr
        objectExpr*: Expr
        start*: Expr
        stop*: Expr
        step*: Expr

    AttributeExpr* = ref object of Expr
        objectExpr*: Expr
        attribute*: string

    BlockExpr* = ref object of Expr
        statements*: seq[Expr]

    FunctionExpr* = ref object of Expr
        name*: string
        parameters*: seq[Parameter]
        returnType*: string
        generics*: seq[string]
        body*: seq[Expr]
        isAsync*: bool
        decorators*: seq[Expr]
        ## implicit `self` for methods declared inside a class body
        isMethod*: bool

    IfExpr* = ref object of Expr
        condition*: Expr
        thenBranch*: seq[Expr]
        elifBranches*: seq[tuple[condition: Expr, body: seq[Expr]]]
        elseBranch*: seq[Expr]

    WhileExpr* = ref object of Expr
        condition*: Expr
        body*: seq[Expr]
        elseBody*: seq[Expr]

    ForExpr* = ref object of Expr
        target*: string
        targetExpr*: Expr
        iterable*: Expr
        body*: seq[Expr]
        elseBody*: seq[Expr]
        isAsync*: bool

    ReturnExpr* = ref object of Expr
        value*: Expr

    BreakExpr* = ref object of Expr

    ContinueExpr* = ref object of Expr

    PassExpr* = ref object of Expr

    RaiseExpr* = ref object of Expr
        ## `raise` with no name is a bare re-raise inside an except block.
        exceptionName*: string
        argument*: Expr

    ExceptClause* = object
        exceptionName*: string
        ## tuple-unpacking alias: `except ValueError as (a, b)`
        alias*: string
        body*: seq[Expr]

    TryExpr* = ref object of Expr
        tryBody*: seq[Expr]
        exceptClauses*: seq[ExceptClause]
        elseBody*: seq[Expr]
        finallyBody*: seq[Expr]

    SwitchClause* = object
        caseValue*: Expr
        body*: seq[Expr]
        isDefault*: bool

    SwitchExpr* = ref object of Expr
        controllingExpr*: Expr
        clauses*: seq[SwitchClause]

    ClassExpr* = ref object of Expr
        name*: string
        generics*: seq[string]
        bases*: seq[Expr]
        body*: seq[Expr]
        decorators*: seq[Expr]

    TypeDefExpr* = ref object of Expr
        name*: string
        unionTypes*: seq[string]

    GlobalExpr* = ref object of Expr
        names*: seq[string]

    NonlocalExpr* = ref object of Expr
        names*: seq[string]

    ImportExpr* = ref object of Expr
        ## Relative imports use leading dots: `.` (current package) / `..`.
        moduleName*: string
        names*: seq[string]
        aliases*: seq[string]
        isFrom*: bool
        level*: int
        ## `import a, b`
        extraModules*: seq[tuple[moduleName: string, alias: string]]

    AwaitExpr* = ref object of Expr
        value*: Expr

    YieldExpr* = ref object of Expr
        ## `yield value` (value may be nil) or `yield from iterable`
        value*: Expr
        isFrom*: bool

    ComprehensionClause* = object
        ## one `for target in iterable [if condition]` clause
        target*: string
        targetExpr*: Expr
        iterable*: Expr
        condition*: Expr

    ComprehensionKind* = enum
        ckList, ckSet, ckDict, ckGenerator

    ComprehensionExpr* = ref object of Expr
        ## `[expr for x in xs if cond]`, `{expr for ...}`, `{k: v for ...}`,
        ## `(expr for ...)`; multiple `for`/`if` clauses are supported.
        kind*: ComprehensionKind
        elementExpr*: Expr
        valueExpr*: Expr
        clauses*: seq[ComprehensionClause]

    TernaryExpr* = ref object of Expr
        thenExpr*: Expr
        condition*: Expr
        elseExpr*: Expr

    # ---- compiler-only phase support --------------------------------------

    Visitor* = ref object of RootObj

    Programs* = object
        statements*: seq[Expr]

proc nodeKind*(expr: Expr): string =
    ## Static type name of an AST node, used for dispatch.
    ## ('of' checks work for ref types; 'case' does not.)
    if expr of StringExpr: return "StringExpr"
    elif expr of FStringExpr: return "FStringExpr"
    elif expr of IntegerExpr: return "IntegerExpr"
    elif expr of FloatExpr: return "FloatExpr"
    elif expr of BoolExpr: return "BoolExpr"
    elif expr of NoneExpr: return "NoneExpr"
    elif expr of IdentifierExpr: return "IdentifierExpr"
    elif expr of BinaryExpr: return "BinaryExpr"
    elif expr of UnaryExpr: return "UnaryExpr"
    elif expr of CompareExpr: return "CompareExpr"
    elif expr of AssignmentExpr: return "AssignmentExpr"
    elif expr of TargetExpr: return "TargetExpr"
    elif expr of RestTargetExpr: return "RestTargetExpr"
    elif expr of CallExpr: return "CallExpr"
    elif expr of ListExpr: return "ListExpr"
    elif expr of DictExpr: return "DictExpr"
    elif expr of TupleExpr: return "TupleExpr"
    elif expr of SetExpr: return "SetExpr"
    elif expr of IndexExpr: return "IndexExpr"
    elif expr of SliceExpr: return "SliceExpr"
    elif expr of AttributeExpr: return "AttributeExpr"
    elif expr of BlockExpr: return "BlockExpr"
    elif expr of FunctionExpr: return "FunctionExpr"
    elif expr of IfExpr: return "IfExpr"
    elif expr of WhileExpr: return "WhileExpr"
    elif expr of ForExpr: return "ForExpr"
    elif expr of ReturnExpr: return "ReturnExpr"
    elif expr of BreakExpr: return "BreakExpr"
    elif expr of ContinueExpr: return "ContinueExpr"
    elif expr of PassExpr: return "PassExpr"
    elif expr of RaiseExpr: return "RaiseExpr"
    elif expr of TryExpr: return "TryExpr"
    elif expr of SwitchExpr: return "SwitchExpr"
    elif expr of ClassExpr: return "ClassExpr"
    elif expr of TypeDefExpr: return "TypeDefExpr"
    elif expr of GlobalExpr: return "GlobalExpr"
    elif expr of NonlocalExpr: return "NonlocalExpr"
    elif expr of ImportExpr: return "ImportExpr"
    elif expr of AwaitExpr: return "AwaitExpr"
    elif expr of YieldExpr: return "YieldExpr"
    elif expr of ComprehensionExpr: return "ComprehensionExpr"
    elif expr of TernaryExpr: return "TernaryExpr"
    else: return "Expr"

# ---- visitor ---------------------------------------------------------------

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
method visitCompareExpr*(self: Visitor, expr: CompareExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement comparisons")
method visitAssignmentExpr*(self: Visitor, expr: AssignmentExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement assignment expressions")
method visitTargetExpr*(self: Visitor, expr: TargetExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement assignment targets")
method visitRestTargetExpr*(self: Visitor, expr: RestTargetExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement starred assignment targets")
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
method visitSliceExpr*(self: Visitor, expr: SliceExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement slice expressions")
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
method visitSwitchExpr*(self: Visitor, expr: SwitchExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement switch expressions")
method visitClassExpr*(self: Visitor, expr: ClassExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement class expressions")
method visitTypeDefExpr*(self: Visitor, expr: TypeDefExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement typedef expressions")
method visitGlobalExpr*(self: Visitor, expr: GlobalExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement global declarations")
method visitNonlocalExpr*(self: Visitor, expr: NonlocalExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement nonlocal declarations")
method visitImportExpr*(self: Visitor, expr: ImportExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement import expressions")
method visitAwaitExpr*(self: Visitor, expr: AwaitExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement await expressions")
method visitYieldExpr*(self: Visitor, expr: YieldExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement yield expressions")
method visitComprehensionExpr*(self: Visitor, expr: ComprehensionExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement comprehension expressions")
method visitTernaryExpr*(self: Visitor, expr: TernaryExpr): Value {.base.} =
    raise newException(ValueError, "Visitor does not implement ternary expressions")

# ---- accept ----------------------------------------------------------------

method accept*(self: Expr, visitor: Visitor): Value {.base.} =
    raise newException(ValueError, "Unsupported expression " & $self.type)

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
method accept*(self: CompareExpr, visitor: Visitor): Value =
    visitor.visitCompareExpr(self)
method accept*(self: AssignmentExpr, visitor: Visitor): Value =
    visitor.visitAssignmentExpr(self)
method accept*(self: TargetExpr, visitor: Visitor): Value =
    visitor.visitTargetExpr(self)
method accept*(self: RestTargetExpr, visitor: Visitor): Value =
    visitor.visitRestTargetExpr(self)
method accept*(self: CallExpr, visitor: Visitor): Value =
    visitor.visitCallExpr(self)
method accept*(self: ListExpr, visitor: Visitor): Value = visitor.visitListExpr(self)
method accept*(self: DictExpr, visitor: Visitor): Value = visitor.visitDictExpr(self)
method accept*(self: TupleExpr, visitor: Visitor): Value = visitor.visitTupleExpr(self)
method accept*(self: SetExpr, visitor: Visitor): Value = visitor.visitSetExpr(self)
method accept*(self: IndexExpr, visitor: Visitor): Value = visitor.visitIndexExpr(self)
method accept*(self: SliceExpr, visitor: Visitor): Value = visitor.visitSliceExpr(self)
method accept*(self: AttributeExpr, visitor: Visitor): Value =
    visitor.visitAttributeExpr(self)
method accept*(self: BlockExpr, visitor: Visitor): Value = visitor.visitBlockExpr(self)
method accept*(self: FunctionExpr, visitor: Visitor): Value =
    visitor.visitFunctionExpr(self)
method accept*(self: IfExpr, visitor: Visitor): Value = visitor.visitIfExpr(self)
method accept*(self: WhileExpr, visitor: Visitor): Value = visitor.visitWhileExpr(self)
method accept*(self: ForExpr, visitor: Visitor): Value = visitor.visitForExpr(self)
method accept*(self: ReturnExpr, visitor: Visitor): Value = visitor.visitReturnExpr(self)
method accept*(self: BreakExpr, visitor: Visitor): Value = visitor.visitBreakExpr(self)
method accept*(self: ContinueExpr, visitor: Visitor): Value =
    visitor.visitContinueExpr(self)
method accept*(self: PassExpr, visitor: Visitor): Value = visitor.visitPassExpr(self)
method accept*(self: RaiseExpr, visitor: Visitor): Value = visitor.visitRaiseExpr(self)
method accept*(self: TryExpr, visitor: Visitor): Value = visitor.visitTryExpr(self)
method accept*(self: SwitchExpr, visitor: Visitor): Value =
    visitor.visitSwitchExpr(self)
method accept*(self: ClassExpr, visitor: Visitor): Value = visitor.visitClassExpr(self)
method accept*(self: TypeDefExpr, visitor: Visitor): Value = visitor.visitTypeDefExpr(self)
method accept*(self: GlobalExpr, visitor: Visitor): Value =
    visitor.visitGlobalExpr(self)
method accept*(self: NonlocalExpr, visitor: Visitor): Value =
    visitor.visitNonlocalExpr(self)
method accept*(self: ImportExpr, visitor: Visitor): Value = visitor.visitImportExpr(self)
method accept*(self: AwaitExpr, visitor: Visitor): Value = visitor.visitAwaitExpr(self)
method accept*(self: YieldExpr, visitor: Visitor): Value = visitor.visitYieldExpr(self)
method accept*(self: ComprehensionExpr, visitor: Visitor): Value =
    visitor.visitComprehensionExpr(self)
method accept*(self: TernaryExpr, visitor: Visitor): Value = visitor.visitTernaryExpr(self)
