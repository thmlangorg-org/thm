#
# Semantic validation between parsing and execution.
#
# The parser accepts syntax; this pass rejects programs that are syntactically
# fine but meaningless, with a precise source location instead of a confusing
# runtime failure:
#   * `break` / `continue` outside a loop
#   * `await` outside an async function
#   * async/await and `yield`, which are parsed but not executed yet - the
#     program fails with a clear SyntaxError instead of silently behaving as a
#     normal function
#
# Contexts propagate into nested declarations, so `break` inside a function
# defined in a loop is still rejected.
#

import std/tables
import ../parser/ast
from ../errors/error import NoStackError, newSyntaxError, sourceLineAt

type
    Context = object
        file: string
        loopDepth: int
        switchDepth: int
        functionDepth: int
        asyncDepth: int
        source: string

proc fail(context: Context, message: string,
        location: SourceLocation) {.noreturn.} =
    raise newSyntaxError(context.file, message, location.line, location.column,
                         sourceLineAt(context.source, location.line))

proc checkExpression(context: Context, expr: Expr)

proc checkBlock(context: Context, statements: seq[Expr]) =
    for statement in statements:
        checkExpression(context, statement)

proc checkExpression(context: Context, expr: Expr) =
    if expr.isNil:
        return
    case nodeKind(expr)
    of "StringExpr", "IntegerExpr", "FloatExpr", "BoolExpr", "NoneExpr",
       "IdentifierExpr", "PassExpr", "BreakExpr", "ContinueExpr", "ImportExpr",
       "TypeDefExpr":
        case nodeKind(expr)
        of "BreakExpr":
            if context.loopDepth == 0 and context.switchDepth == 0:
                fail(context, "'break' outside loop", expr.sourceLoc)
        of "ContinueExpr":
            if context.loopDepth == 0:
                fail(context, "'continue' not properly in loop", expr.sourceLoc)
        else:
            discard
    of "TargetExpr":
        let target = TargetExpr(expr)
        for element in target.elements:
            checkExpression(context, element)
        checkExpression(context, target.rest)
    of "RaiseExpr":
        let raised = RaiseExpr(expr)
        if raised.argument != nil:
            checkExpression(context, raised.argument)
    of "FStringExpr":
        for part in FStringExpr(expr).parts:
            checkExpression(context, part)
    of "ListExpr":
        checkBlock(context, ListExpr(expr).elements)
    of "TupleExpr":
        checkBlock(context, TupleExpr(expr).elements)
    of "SetExpr":
        checkBlock(context, SetExpr(expr).elements)
    of "DictExpr":
        let dictionary = DictExpr(expr)
        checkBlock(context, dictionary.keys)
        checkBlock(context, dictionary.values)
    of "UnaryExpr":
        checkExpression(context, UnaryExpr(expr).operand)
    of "AwaitExpr":
        if context.asyncDepth == 0:
            fail(context, "'await' outside async function", expr.sourceLoc)
        checkExpression(context, AwaitExpr(expr).value)
    of "BinaryExpr":
        let binary = BinaryExpr(expr)
        checkExpression(context, binary.left)
        checkExpression(context, binary.right)
    of "CompareExpr":
        for operand in CompareExpr(expr).operands:
            checkExpression(context, operand)
    of "TernaryExpr":
        let ternary = TernaryExpr(expr)
        checkExpression(context, ternary.condition)
        checkExpression(context, ternary.thenExpr)
        checkExpression(context, ternary.elseExpr)
    of "LambdaExpr":
        let lambda = LambdaExpr(expr)
        var nested = context
        inc nested.functionDepth
        nested.loopDepth = 0
        nested.switchDepth = 0
        nested.asyncDepth = 0
        for parameter in lambda.parameters:
            if parameter.defaultValue != nil:
                checkExpression(nested, Expr(parameter.defaultValue))
        checkExpression(nested, lambda.body)
    of "AssignmentExpr":
        let assignment = AssignmentExpr(expr)
        checkExpression(context, assignment.value)
        if assignment.target != nil:
            checkExpression(context, assignment.target)
    of "CallExpr":
        let call = CallExpr(expr)
        checkExpression(context, call.callee)
        for argument in call.argumentList:
            checkExpression(context, argument.value)
    of "IndexExpr":
        checkExpression(context, IndexExpr(expr).objectExpr)
        checkExpression(context, IndexExpr(expr).index)
    of "SliceExpr":
        let slice = SliceExpr(expr)
        checkExpression(context, slice.objectExpr)
        checkExpression(context, slice.start)
        checkExpression(context, slice.stop)
        checkExpression(context, slice.step)
    of "AttributeExpr":
        checkExpression(context, AttributeExpr(expr).objectExpr)
    of "BlockExpr":
        checkBlock(context, BlockExpr(expr).statements)
    of "FunctionExpr":
        let function = FunctionExpr(expr)
        for decorator in function.decorators:
            checkExpression(context, decorator)
        var nested = context
        inc nested.functionDepth
        nested.loopDepth = 0
        nested.switchDepth = 0
        nested.switchDepth = 0
        if function.isAsync:
            inc nested.asyncDepth
        for parameter in function.parameters:
            if parameter.defaultValue != nil:
                checkExpression(context, Expr(parameter.defaultValue))
        if function.isAsync:
            fail(context, "async functions are declared but not implemented yet; " &
                 "remove 'async' or await in a later version", expr.sourceLoc)
        for statement in function.body:
            checkExpression(nested, statement)
    of "IfExpr":
        let ifExpr = IfExpr(expr)
        checkExpression(context, ifExpr.condition)
        checkBlock(context, ifExpr.thenBranch)
        for branch in ifExpr.elifBranches:
            checkExpression(context, branch.condition)
            checkBlock(context, branch.body)
        checkBlock(context, ifExpr.elseBranch)
    of "WhileExpr":
        let whileExpr = WhileExpr(expr)
        checkExpression(context, whileExpr.condition)
        var loopContext = context
        inc loopContext.loopDepth
        checkBlock(loopContext, whileExpr.body)
        checkBlock(context, whileExpr.elseBody)
    of "ForExpr":
        let forExpr = ForExpr(expr)
        if forExpr.isAsync:
            fail(context, "async for loops are not implemented yet",
                    expr.sourceLoc)
        checkExpression(context, forExpr.iterable)
        checkExpression(context, forExpr.targetExpr)
        var loopContext = context
        inc loopContext.loopDepth
        checkBlock(loopContext, forExpr.body)
        checkBlock(context, forExpr.elseBody)
    of "ReturnExpr":
        if context.functionDepth == 0:
            fail(context, "'return' outside function", expr.sourceLoc)
        checkExpression(context, ReturnExpr(expr).value)
    of "TryExpr":
        let tryExpr = TryExpr(expr)
        checkBlock(context, tryExpr.tryBody)
        for clause in tryExpr.exceptClauses:
            checkBlock(context, clause.body)
        checkBlock(context, tryExpr.elseBody)
        checkBlock(context, tryExpr.finallyBody)
    of "GlobalExpr":
        var seen = initTable[string, bool]()
        for name in GlobalExpr(expr).names:
            if seen.hasKey(name):
                fail(context, "Duplicate global declaration '" & name & "'", expr.sourceLoc)
            seen[name] = true
    of "NonlocalExpr":
        if context.functionDepth == 0:
            fail(context, "'nonlocal' is only allowed inside a function",
                 expr.sourceLoc)
        var seen = initTable[string, bool]()
        for name in NonlocalExpr(expr).names:
            if seen.hasKey(name):
                fail(context, "Duplicate nonlocal declaration '" & name & "'", expr.sourceLoc)
            seen[name] = true
    of "SwitchExpr":
        let switchExpr = SwitchExpr(expr)
        checkExpression(context, switchExpr.controllingExpr)
        var switchContext = context
        inc switchContext.switchDepth
        for clause in switchExpr.clauses:
            if clause.caseValue != nil:
                checkExpression(switchContext, clause.caseValue)
            checkBlock(switchContext, clause.body)
    of "ClassExpr":
        let classExpr = ClassExpr(expr)
        for decorator in classExpr.decorators:
            checkExpression(context, decorator)
        checkBlock(context, classExpr.bases)
        ## A class body is NOT a function: `return` directly inside a class
        ## body must be rejected. It is not a loop either: `break`/`continue`
        ## and loop context do not leak into class statements.
        var classContext = context
        classContext.functionDepth = 0
        classContext.loopDepth = 0
        classContext.switchDepth = 0
        classContext.asyncDepth = 0
        for statement in classExpr.body:
            checkExpression(classContext, statement)
    of "YieldExpr":
        ## Generators: `yield` and `yield from` are only legal inside a function.
        if context.functionDepth == 0:
            fail(context, "'yield' outside function", expr.sourceLoc)
        checkExpression(context, YieldExpr(expr).value)
    of "ComprehensionExpr":
        ## Comprehension variables do not leak into the enclosing scope, and
        ## generators are iterables, so only their expressions are checked.
        let comprehension = ComprehensionExpr(expr)
        checkExpression(context, comprehension.elementExpr)
        if comprehension.valueExpr != nil:
            checkExpression(context, comprehension.valueExpr)
        for clause in comprehension.clauses:
            checkExpression(context, clause.iterable)
            if clause.condition != nil:
                checkExpression(context, clause.condition)
    else:
        fail(context, "semantic validator does not support AST node kind '" &
             nodeKind(expr) & "'", expr.sourceLoc)

proc validate*(programs: Programs, filePath: string, source = "") =
    ## Raises `NoStackError` (SyntaxError) for the first invalid construct.
    let context = Context(file: filePath, loopDepth: 0, switchDepth: 0, functionDepth: 0,
                          asyncDepth: 0, source: source)
    checkBlock(context, programs.statements)
