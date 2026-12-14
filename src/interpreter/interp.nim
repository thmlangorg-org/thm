

import ../parser/ast
import ../parser/token
import std/tables
import std/strutils
import std/math
import std/os
from ../errors/error import NoStackError, formatNoneStackError
from ../parser/lexer import Lexer, newLexer, tokenize
from ../parser/parser import Parser, newParser, parse

type
    Interpreter* = ref object of Visitor
        filePath*: string
        environment*: Table[string, Value]
        builtins*: Table[string, proc(arguments: seq[Value]): Value]
        functions*: Table[string, FunctionExpr]
        classes*: Table[string, ClassExpr]
        instances*: Table[string, Table[string, Value]]
        typeAliases*: Table[string, seq[string]]
        moduleSearchPaths*: seq[string]
        importsLoaded*: Table[string, bool]

    ThmReturn* = ref object of CatchableError
        value*: Value
    ThmBreak* = ref object of CatchableError
    ThmContinue* = ref object of CatchableError
    ThmRaise* = ref object of CatchableError
        exceptionName*: string
        argument*: Value
        file*: string
        line*: int
        column*: int
        source*: string

proc valueToString*(value: Value): string
proc typeName(value: Value): string
proc normalizedTypeName(typeName: string): string
proc executeStatements*(self: Interpreter, statements: seq[Expr]): Value
proc truthy*(value: Value): bool
proc executeInstanceMethod*(self: Interpreter, instanceId: string,
                           function: FunctionExpr, arguments: seq[Expr]): Value
proc interpret*(self: Interpreter, programs: Programs): seq[Value]

proc newInterpreter*(filePath = "", moduleSearchPaths: openArray[string] = []): Interpreter =
    var interpreter = Interpreter(
        filePath: filePath,
        environment: initTable[string, Value](),
        builtins: initTable[string, proc(arguments: seq[Value]): Value](),
        functions: initTable[string, FunctionExpr](),
        classes: initTable[string, ClassExpr](),
        instances: initTable[string, Table[string, Value]](),
        typeAliases: initTable[string, seq[string]](),
        moduleSearchPaths: @[],
        importsLoaded: initTable[string, bool]()
    )
    for searchPath in moduleSearchPaths:
        interpreter.moduleSearchPaths.add(searchPath)
    interpreter.builtins["write"] = proc(arguments: seq[Value]): Value =
        var output = ""
        for index, argument in arguments:
            if index > 0:
                output.add(" ")
            output.add(valueToString(argument))
        echo output
        noneValue()
    interpreter.builtins["print"] = interpreter.builtins["write"]
    interpreter.builtins["len"] = proc(arguments: seq[Value]): Value =
        if arguments.len != 1:
            raise newException(ValueError, "len expects one argument")
        case arguments[0].kind
        of vkString:
            intValue(arguments[0].stringValue.len)
        of vkList:
            intValue(arguments[0].listValue.len)
        of vkDict:
            intValue(arguments[0].dictValue.len)
        of vkTuple:
            intValue(arguments[0].tupleValue.len)
        of vkSet:
            intValue(arguments[0].setValue.len)
        else:
            raise newException(ValueError, "len requires a sized value")
    interpreter.builtins["str"] = proc(arguments: seq[Value]): Value =
        if arguments.len != 1:
            raise newException(ValueError, "str expects one argument")
        stringValue(valueToString(arguments[0]))
    interpreter.builtins["isinstance"] = proc(arguments: seq[Value]): Value =
        if arguments.len != 2:
            raise newException(ValueError, "isinstance expects two arguments")
        if arguments[1].kind == vkString:
            boolValue(normalizedTypeName(typeName(arguments[0])) ==
                      normalizedTypeName(arguments[1].stringValue))
        else:
            boolValue(arguments[0].kind == arguments[1].kind)
    interpreter.builtins["range"] = proc(arguments: seq[Value]): Value =
        var start = 0
        var stop = 0
        var step = 1
        if arguments.len == 1:
            stop = if arguments[0].kind == vkInt: arguments[0].intValue else: 0
        elif arguments.len >= 2:
            start = if arguments[0].kind == vkInt: arguments[0].intValue else: 0
            stop = if arguments[1].kind == vkInt: arguments[1].intValue else: 0
            if arguments.len == 3:
                step = if arguments[2].kind == vkInt: arguments[2].intValue else: 1
        else:
            raise newException(ValueError, "range expects 1 to 3 arguments")
        if step == 0:
            raise newException(ValueError, "range step cannot be zero")
        var values: seq[Value] = @[]
        var current = start
        while (step > 0 and current < stop) or (step < 0 and current > stop):
            values.add(intValue(current))
            current += step
        listValue(values)
    interpreter.environment["true"] = boolValue(true)
    interpreter.environment["false"] = boolValue(false)
    interpreter.environment["none"] = noneValue()
    interpreter.environment["সত্য"] = boolValue(true)
    interpreter.environment["মিথ্যা"] = boolValue(false)
    interpreter.environment["শূন্য"] = noneValue()
    interpreter.environment["শুন্য"] = noneValue()
    result = interpreter

proc valueToString(value: Value): string =
    case value.kind
    of vkInt:
        $value.intValue
    of vkFloat:
        $value.floatValue
    of vkString:
        value.stringValue
    of vkBool:
        $value.boolValue
    of vkNone:
        "none"
    of vkList:
        "[list]"
    of vkDict:
        "{dict}"
    of vkTuple:
        "(tuple)"
    of vkSet:
        "{set}"
    of vkFunction:
        "<function " & value.functionName & ">"
    of vkClass:
        "<class " & value.className & ">"
    of vkInstance:
        "<" & value.instanceName & " instance>"

proc typeName(value: Value): string =
    case value.kind
    of vkInt:
        "int"
    of vkFloat:
        "float"
    of vkString:
        "str"
    of vkBool:
        "bool"
    of vkNone:
        "none"
    of vkList:
        "list"
    of vkDict:
        "dict"
    of vkTuple:
        "tuple"
    of vkSet:
        "set"
    of vkFunction:
        "function"
    of vkClass:
        "type"
    of vkInstance:
        "object"

proc normalizedTypeName(typeName: string): string =
    case typeName
    of "string", "str":
        "str"
    of "boolean", "bool":
        "bool"
    of "none", "None":
        "none"
    else:
        typeName

method visitStringExpr*(self: Interpreter, expr: StringExpr): Value =
    stringValue(expr.value)

method visitFstringExpr*(self: Interpreter, expr: FStringExpr): Value =
    var text = ""
    for part in expr.parts:
        let value = part.accept(self)
        case value.kind
        of vkInt:
            text.add($value.intValue)
        of vkFloat:
            text.add($value.floatValue)
        of vkString:
            text.add(value.stringValue)
        of vkBool:
            text.add($value.boolValue)
        of vkNone:
            text.add("none")
        of vkList:
            text.add("[list]")
        of vkDict:
            text.add("{dict}")
        of vkTuple:
            text.add("(tuple)")
        of vkSet:
            text.add("{set}")
        of vkFunction:
            text.add("<function " & value.functionName & ">")
        of vkClass:
            text.add("<class " & value.className & ">")
        of vkInstance:
            text.add("<" & value.instanceName & " instance>")
    stringValue(text)

method visitIntegerExpr*(self: Interpreter, expr: IntegerExpr): Value =
    intValue(expr.value)

method visitFloatExpr*(self: Interpreter, expr: FloatExpr): Value =
    floatValue(expr.value)

method visitBoolExpr*(self: Interpreter, expr: BoolExpr): Value =
    boolValue(expr.value)

method visitNoneExpr*(self: Interpreter, expr: NoneExpr): Value =
    noneValue()

method visitListExpr*(self: Interpreter, expr: ListExpr): Value =
    var values: seq[Value] = @[]
    for element in expr.elements:
        values.add(element.accept(self))
    listValue(values)

method visitDictExpr*(self: Interpreter, expr: DictExpr): Value =
    var values = initTable[string, Value]()
    for index, key in expr.keys:
        let keyValue = key.accept(self)
        values[valueToString(keyValue)] = expr.values[index].accept(self)
    dictValue(values)

method visitTupleExpr*(self: Interpreter, expr: TupleExpr): Value =
    var values: seq[Value] = @[]
    for element in expr.elements:
        values.add(element.accept(self))
    tupleValue(values)

method visitSetExpr*(self: Interpreter, expr: SetExpr): Value =
    var values: seq[Value] = @[]
    for element in expr.elements:
        let value = element.accept(self)
        var found = false
        for existing in values:
            if valueToString(existing) == valueToString(value):
                found = true
                break
        if not found:
            values.add(value)
    setValue(values)

method visitIndexExpr*(self: Interpreter, expr: IndexExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    let indexValue = expr.index.accept(self)
    case objectValue.kind
    of vkList:
        if indexValue.kind != vkInt:
            raise newException(ValueError, "List index requires an integer")
        let index = indexValue.intValue
        if index < 0 or index >= objectValue.listValue.len:
            raise newException(IndexDefect, "List index out of range")
        objectValue.listValue[index]
    of vkDict:
        let key = valueToString(indexValue)
        if key notin objectValue.dictValue:
            raise newException(KeyError, "Dictionary key not found: " & key)
        objectValue.dictValue[key]
    of vkTuple:
        if indexValue.kind != vkInt:
            raise newException(ValueError, "Tuple index requires an integer")
        let index = indexValue.intValue
        if index < 0 or index >= objectValue.tupleValue.len:
            raise newException(IndexDefect, "Tuple index out of range")
        objectValue.tupleValue[index]
    of vkString:
        if indexValue.kind != vkInt:
            raise newException(ValueError, "String index requires an integer")
        let index = indexValue.intValue
        if index < 0 or index >= objectValue.stringValue.len:
            raise newException(IndexDefect, "String index out of range")
        stringValue($objectValue.stringValue[index])
    else:
        raise newException(ValueError, "Value does not support indexing")

method visitAttributeExpr*(self: Interpreter, expr: AttributeExpr): Value =
    let objectValue = expr.objectExpr.accept(self)
    if objectValue.kind == vkDict:
        if expr.attribute in objectValue.dictValue:
            return objectValue.dictValue[expr.attribute]
        raise newException(KeyError, "Dictionary attribute not found: " & expr.attribute)
    if objectValue.kind == vkInstance:
        let instanceId = objectValue.instanceName
        if instanceId in self.instances and expr.attribute in self.instances[instanceId]:
            return self.instances[instanceId][expr.attribute]
        raise newException(ValueError, "Instance attribute not found: " & expr.attribute)
    raise newException(ValueError, "Value does not support attribute access")

method visitBlockExpr*(self: Interpreter, expr: BlockExpr): Value =
    executeStatements(self, expr.statements)

method visitFunctionExpr*(self: Interpreter, expr: FunctionExpr): Value =
    if expr.name.len == 0:
        raise newException(ValueError, "Anonymous named function is not supported")
    self.functions[expr.name] = expr
    functionValue(expr.name)

method visitIfExpr*(self: Interpreter, expr: IfExpr): Value =
    if truthy(expr.condition.accept(self)):
        return executeStatements(self, expr.thenBranch)
    for branch in expr.elifBranches:
        if truthy(branch.condition.accept(self)):
            return executeStatements(self, branch.body)
    executeStatements(self, expr.elseBranch)

method visitWhileExpr*(self: Interpreter, expr: WhileExpr): Value =
    var resultValue = noneValue()
    while truthy(expr.condition.accept(self)):
        try:
            resultValue = executeStatements(self, expr.body)
        except ThmBreak:
            break
        except ThmContinue:
            continue
    resultValue

method visitForExpr*(self: Interpreter, expr: ForExpr): Value =
    let iterable = expr.iterable.accept(self)
    var values: seq[Value] = @[]
    case iterable.kind
    of vkList:
        values = iterable.listValue
    of vkTuple:
        values = iterable.tupleValue
    of vkSet:
        values = iterable.setValue
    of vkDict:
        for key in iterable.dictValue.keys:
            values.add(stringValue(key))
    else:
        raise newException(ValueError, "Value is not iterable")
    var resultValue = noneValue()
    for value in values:
        self.environment[expr.target] = value
        try:
            resultValue = executeStatements(self, expr.body)
        except ThmBreak:
            break
        except ThmContinue:
            continue
    resultValue

method visitReturnExpr*(self: Interpreter, expr: ReturnExpr): Value =
    var value = noneValue()
    if expr.value != nil:
        value = expr.value.accept(self)
    raise ThmReturn(value: value)

method visitBreakExpr*(self: Interpreter, expr: BreakExpr): Value =
    raise ThmBreak()

method visitContinueExpr*(self: Interpreter, expr: ContinueExpr): Value =
    raise ThmContinue()

method visitPassExpr*(self: Interpreter, expr: PassExpr): Value =
    noneValue()

method visitRaiseExpr*(self: Interpreter, expr: RaiseExpr): Value =
    var argument = noneValue()
    if expr.argument != nil:
        argument = expr.argument.accept(self)
    raise ThmRaise(exceptionName: expr.exceptionName, argument: argument)

method visitTryExpr*(self: Interpreter, expr: TryExpr): Value =
    var raisedName = ""
    var raisedArgument = noneValue()
    var runtimeCaught = false
    try:
        return executeStatements(self, expr.tryBody)
    except ThmRaise as raised:
        runtimeCaught = true
        raisedName = raised.exceptionName
        raisedArgument = raised.argument
    except ValueError as raised:
        runtimeCaught = true
        raisedName = "ValueError"
        raisedArgument = stringValue(raised.msg)
    except IndexDefect as raised:
        runtimeCaught = true
        raisedName = "IndexError"
        raisedArgument = stringValue(raised.msg)
    except KeyError as raised:
        runtimeCaught = true
        raisedName = "KeyError"
        raisedArgument = stringValue(raised.msg)
    except CatchableError as raised:
        runtimeCaught = true
        raisedName = "RuntimeError"
        raisedArgument = stringValue(raised.msg)
    if runtimeCaught:
        var handled = false
        for clause in expr.exceptClauses:
            if clause.exceptionName.len == 0 or
               clause.exceptionName == raisedName:
                handled = true
                if clause.alias.len > 0:
                    self.environment[clause.alias] = raisedArgument
                discard executeStatements(self, clause.body)
                break
        if not handled:
            raise ThmRaise(exceptionName: raisedName, argument: raisedArgument)
    if expr.finallyBody.len > 0:
        discard executeStatements(self, expr.finallyBody)
    noneValue()

method visitClassExpr*(self: Interpreter, expr: ClassExpr): Value =
    self.classes[expr.name] = expr
    classValue(expr.name)

method visitTypeDefExpr*(self: Interpreter, expr: TypeDefExpr): Value =
    self.typeAliases[expr.name] = expr.unionTypes
    noneValue()

method visitImportExpr*(self: Interpreter, expr: ImportExpr): Value =
    let relativePath = expr.moduleName.replace(".", $DirSep) & ".thm"
    var candidates: seq[string] = @[]
    if self.filePath.len > 0:
        candidates.add(parentDir(self.filePath) / relativePath)
    for searchPath in self.moduleSearchPaths:
        candidates.add(searchPath / relativePath)
    var modulePath = ""
    for candidate in candidates:
        if fileExists(candidate):
            modulePath = candidate
            break
    if modulePath.len == 0:
        raise ThmRaise(
            exceptionName: "ImportError",
            argument: stringValue("Module not found: " & expr.moduleName)
        )
    if expr.moduleName in self.importsLoaded:
        return noneValue()
    self.importsLoaded[expr.moduleName] = true
    try:
        let source = readFile(modulePath)
        var lexer = newLexer(source, modulePath)
        var parser = newParser(tokenize(lexer), modulePath)
        let programs = parse(parser)
        var moduleInterpreter = newInterpreter(modulePath, self.moduleSearchPaths)
        for name, value in self.environment:
            moduleInterpreter.environment[name] = value
        discard moduleInterpreter.interpret(programs)
        if expr.isFrom:
            for index, name in expr.names:
                if name in moduleInterpreter.environment:
                    let alias =
                        if index < expr.aliases.len and expr.aliases[index].len > 0:
                            expr.aliases[index]
                        else:
                            name
                    self.environment[alias] = moduleInterpreter.environment[name]
        else:
            var alias = expr.moduleName
            if expr.aliases.len > 0 and expr.aliases[0].len > 0:
                alias = expr.aliases[0]
            self.environment[alias] = noneValue()
        return noneValue()
    except NoStackError as error:
        raise ThmRaise(
            exceptionName: "SyntaxError",
            argument: stringValue(formatNoneStackError(error))
        )

method visitLambdaExpr*(self: Interpreter, expr: LambdaExpr): Value =
    let name = "__lambda_" & $self.functions.len
    var function = FunctionExpr(
        name: name,
        parameters: expr.parameters,
        body: @[Expr(ReturnExpr(value: expr.body))]
    )
    self.functions[name] = function
    functionValue(name)

method visitAwaitExpr*(self: Interpreter, expr: AwaitExpr): Value =
    expr.value.accept(self)

method visitTernaryExpr*(self: Interpreter, expr: TernaryExpr): Value =
    if truthy(expr.condition.accept(self)):
        expr.thenExpr.accept(self)
    else:
        expr.elseExpr.accept(self)

method visitIdentifierExpr*(self: Interpreter, expr: IdentifierExpr): Value =
    if expr.name in self.environment:
        self.environment[expr.name]
    else:
        raise ThmRaise(
            exceptionName: "NameError",
            argument: stringValue("Identifier \"" & expr.name & "\" is not defined"),
            file: self.filePath,
            line: expr.sourceLoc.line,
            column: expr.sourceLoc.column,
            source: expr.name
        )

method visitAssignmentExpr*(self: Interpreter, expr: AssignmentExpr): Value =
    var value = expr.value.accept(self)
    if expr.target != nil:
        if expr.target of IndexExpr:
            let target = IndexExpr(expr.target)
            let objectValue = target.objectExpr.accept(self)
            let indexValue = target.index.accept(self)
            if objectValue.kind == vkList:
                if indexValue.kind != vkInt:
                    raise newException(ValueError, "List index requires an integer")
                var mutableObject = objectValue
                mutableObject.listValue[indexValue.intValue] = value
                if target.objectExpr of IdentifierExpr:
                    self.environment[IdentifierExpr(target.objectExpr).name] = mutableObject
                return value
            if objectValue.kind == vkDict:
                var mutableObject = objectValue
                mutableObject.dictValue[valueToString(indexValue)] = value
                if target.objectExpr of IdentifierExpr:
                    self.environment[IdentifierExpr(target.objectExpr).name] = mutableObject
                return value
        if expr.target of AttributeExpr:
            let target = AttributeExpr(expr.target)
            let objectValue = target.objectExpr.accept(self)
            if objectValue.kind == vkDict:
                var mutableObject = objectValue
                mutableObject.dictValue[target.attribute] = value
                if target.objectExpr of IdentifierExpr:
                    self.environment[IdentifierExpr(target.objectExpr).name] = mutableObject
                return value
    if expr.operatorKind.kind != TokenKind.Eof:
        if expr.operatorKind.kind != TokenKind.Assign:
            if expr.name notin self.environment:
                raise newException(ValueError, "Undefined variable " & expr.name)
            var synthetic = BinaryExpr(left: IdentifierExpr(name: expr.name),
                                       right: expr.value, opr: expr.operatorKind)
            value = synthetic.accept(self)
    if expr.typeName.len > 0:
        if expr.typeName notin self.typeAliases:
            let actual = typeName(value)
            if actual != normalizedTypeName(expr.typeName):
                raise newException(ValueError,
                    "Type annotation mismatch for " & expr.name & ": expected " & expr.typeName &
                    ", got " & actual)
        else:
            if expr.typeName in self.typeAliases:
                var matched = false
                for allowed in self.typeAliases[expr.typeName]:
                    if typeName(value) == allowed:
                        matched = true
                        break
                if not matched:
                    raise newException(ValueError,
                        "Type annotation mismatch for " & expr.typeName)
    self.environment[expr.name] = value
    value

method visitCallExpr*(self: Interpreter, expr: CallExpr): Value =
    if expr.callee of IdentifierExpr:
        let name = IdentifierExpr(expr.callee).name
        if name in self.builtins:
            var arguments: seq[Value] = @[]
            for argument in expr.arguments:
                if name == "isinstance" and argument of IdentifierExpr:
                    arguments.add(stringValue(IdentifierExpr(argument).name))
                else:
                    arguments.add(argument.accept(self))
            return self.builtins[name](arguments)
        if name in self.functions:
            let function = self.functions[name]
            if expr.arguments.len > function.parameters.len:
                raise newException(ValueError, "Too many arguments for " & name)
            var callEnvironment = self.environment
            for index, parameter in function.parameters:
                if index < expr.arguments.len:
                    let argument = expr.arguments[index].accept(self)
                    if parameter.typeName.len > 0:
                        let actual = typeName(argument)
                        if actual != normalizedTypeName(parameter.typeName):
                            raise newException(ValueError,
                                "Argument " & parameter.name & " expects " &
                                parameter.typeName & ", got " & actual)
                    callEnvironment[parameter.name] = argument
                elif parameter.defaultValue != nil:
                    callEnvironment[parameter.name] = parameter.defaultValue.accept(self)
                else:
                    raise newException(ValueError, "Missing argument " & parameter.name)
            var savedEnvironment = self.environment
            self.environment = callEnvironment
            try:
                var resultValue = noneValue()
                for statement in function.body:
                    resultValue = statement.accept(self)
                self.environment = savedEnvironment
                return resultValue
            except ThmReturn as returned:
                self.environment = savedEnvironment
                return returned.value
        if name in self.classes:
            let classExpr = self.classes[name]
            let instanceId = name & "#" & $self.instances.len
            var fields = initTable[string, Value]()
            self.instances[instanceId] = fields
            var instance = instanceValue(instanceId)
            for statement in classExpr.body:
                if statement of FunctionExpr:
                    let function = FunctionExpr(statement)
                    if function.name == "__init__":
                        var arguments: seq[Expr] = @[]
                        arguments.add(Expr(IdentifierExpr(name: "__this_instance__")))
                        for argument in expr.arguments:
                            arguments.add(argument)
                        discard self.executeInstanceMethod(instanceId, function, arguments)
            return instance
    raise newException(ValueError, "Cannot call non-function or undefined function")

method visitUnaryExpr*(self: Interpreter, expr: UnaryExpr): Value =
    let operand = expr.operand.accept(self)
    case expr.opr.kind
    of TokenKind.Add:
        operand
    of TokenKind.Sub:
        case operand.kind
        of vkInt:
            intValue(-operand.intValue)
        of vkFloat:
            floatValue(-operand.floatValue)
        of vkString:
            raise newException(ValueError, "Unary minus requires a number")
        of vkBool:
            raise newException(ValueError, "Unary minus requires a number")
        of vkNone:
            raise newException(ValueError, "Unary minus requires a number")
        else:
            raise newException(ValueError, "Unary minus requires a number")
    of TokenKind.Not:
        case operand.kind
        of vkBool:
            boolValue(not operand.boolValue)
        of vkNone:
            boolValue(true)
        else:
            boolValue(false)
    else:
        raise newException(ValueError, "Unsupported unary operator")

method visitBinaryExpr*(self: Interpreter, expr: BinaryExpr): Value =
    let leftValue = expr.left.accept(self)
    let rightValue = expr.right.accept(self)
    case expr.opr.kind
    of TokenKind.Add:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue + rightValue.intValue)
        if leftValue.kind == vkFloat and rightValue.kind == vkFloat:
            return floatValue(leftValue.floatValue + rightValue.floatValue)
        if leftValue.kind == vkString and rightValue.kind == vkString:
            return stringValue(leftValue.stringValue & rightValue.stringValue)
        raise newException(ValueError, "Invalid operands for addition")
    of TokenKind.BitwiseAnd:
        if leftValue.kind == vkString and rightValue.kind == vkString:
            return stringValue(leftValue.stringValue & rightValue.stringValue)
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue and rightValue.intValue)
        raise newException(ValueError, "Invalid operands for bitwise AND")
    of TokenKind.Sub:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue - rightValue.intValue)
        if leftValue.kind == vkFloat and rightValue.kind == vkFloat:
            return floatValue(leftValue.floatValue - rightValue.floatValue)
        raise newException(ValueError, "Invalid operands for subtraction")
    of TokenKind.Mul:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue * rightValue.intValue)
        if leftValue.kind == vkFloat and rightValue.kind == vkFloat:
            return floatValue(leftValue.floatValue * rightValue.floatValue)
        raise newException(ValueError, "Invalid operands for multiplication")
    of TokenKind.Div:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return floatValue(float(leftValue.intValue) / float(rightValue.intValue))
        if leftValue.kind == vkFloat and rightValue.kind == vkFloat:
            return floatValue(leftValue.floatValue / rightValue.floatValue)
        raise newException(ValueError, "Invalid operands for division")
    of TokenKind.AddAssign:
        var addExpr = BinaryExpr(left: expr.left, right: expr.right,
                                 opr: Token(kind: TokenKind.Add))
        return addExpr.accept(self)
    of TokenKind.SubAssign:
        var subExpr = BinaryExpr(left: expr.left, right: expr.right,
                                 opr: Token(kind: TokenKind.Sub))
        return subExpr.accept(self)
    of TokenKind.MulAssign:
        var mulExpr = BinaryExpr(left: expr.left, right: expr.right,
                                 opr: Token(kind: TokenKind.Mul))
        return mulExpr.accept(self)
    of TokenKind.DivAssign:
        var divExpr = BinaryExpr(left: expr.left, right: expr.right,
                                 opr: Token(kind: TokenKind.Div))
        return divExpr.accept(self)
    of TokenKind.Mod:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue mod rightValue.intValue)
        raise newException(ValueError, "Invalid operands for modulo")
    of TokenKind.FloorDiv:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue div rightValue.intValue)
        raise newException(ValueError, "Invalid operands for floor division")
    of TokenKind.Power:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            var powerResult = 1
            var exponent = rightValue.intValue
            if exponent < 0:
                return floatValue(pow(float(leftValue.intValue), float(exponent)))
            for ignored in 0 ..< exponent:
                powerResult *= leftValue.intValue
            return intValue(powerResult)
        if leftValue.kind == vkFloat and rightValue.kind == vkFloat:
            return floatValue(pow(leftValue.floatValue, rightValue.floatValue))
        raise newException(ValueError, "Invalid operands for power")
    of TokenKind.EqEq:
        return boolValue(valueToString(leftValue) == valueToString(rightValue))
    of TokenKind.Neq:
        return boolValue(valueToString(leftValue) != valueToString(rightValue))
    of TokenKind.Gt:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return boolValue(leftValue.intValue > rightValue.intValue)
        raise newException(ValueError, "Comparison requires integers")
    of TokenKind.GtEq:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return boolValue(leftValue.intValue >= rightValue.intValue)
        raise newException(ValueError, "Comparison requires integers")
    of TokenKind.Lt:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return boolValue(leftValue.intValue < rightValue.intValue)
        raise newException(ValueError, "Comparison requires integers")
    of TokenKind.LtEq:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return boolValue(leftValue.intValue <= rightValue.intValue)
        raise newException(ValueError, "Comparison requires integers")
    of TokenKind.BitwiseOr:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue or rightValue.intValue)
        raise newException(ValueError, "Bitwise OR requires integers")
    of TokenKind.BitwiseXor:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue xor rightValue.intValue)
        raise newException(ValueError, "Bitwise XOR requires integers")
    of TokenKind.ShiftLeft:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue shl rightValue.intValue)
        raise newException(ValueError, "Left shift requires integers")
    of TokenKind.ShiftRight:
        if leftValue.kind == vkInt and rightValue.kind == vkInt:
            return intValue(leftValue.intValue shr rightValue.intValue)
        raise newException(ValueError, "Right shift requires integers")
    of TokenKind.And:
        return boolValue(truthy(leftValue) and truthy(rightValue))
    of TokenKind.Or:
        return boolValue(truthy(leftValue) or truthy(rightValue))
    of TokenKind.In:
        if rightValue.kind == vkList:
            for item in rightValue.listValue:
                if valueToString(item) == valueToString(leftValue):
                    return boolValue(true)
            return boolValue(false)
        if rightValue.kind == vkDict:
            return boolValue(valueToString(leftValue) in rightValue.dictValue)
        if rightValue.kind == vkString and leftValue.kind == vkString:
            return boolValue(leftValue.stringValue in rightValue.stringValue)
        raise newException(ValueError, "Invalid operands for in")
    of TokenKind.NotIn:
        if rightValue.kind == vkList:
            for item in rightValue.listValue:
                if valueToString(item) == valueToString(leftValue):
                    return boolValue(false)
            return boolValue(true)
        if rightValue.kind == vkDict:
            return boolValue(valueToString(leftValue) notin rightValue.dictValue)
        raise newException(ValueError, "Invalid operands for not in")
    of TokenKind.Is:
        return boolValue(leftValue.kind == rightValue.kind)
    of TokenKind.IsNot:
        return boolValue(leftValue.kind != rightValue.kind)
    else:
        raise newException(ValueError, "Unsupported binary operator")

proc evaluate*(self: Interpreter, expr: Expr): Value =
    if expr.isNil:
        raise newException(ValueError, "Cannot evaluate nil expression")
    expr.accept(self)

proc truthy*(value: Value): bool =
    case value.kind
    of vkBool:
        value.boolValue
    of vkNone:
        false
    of vkInt:
        value.intValue != 0
    of vkFloat:
        value.floatValue != 0.0
    of vkString:
        value.stringValue.len > 0
    of vkList:
        value.listValue.len > 0
    of vkDict:
        value.dictValue.len > 0
    of vkTuple:
        value.tupleValue.len > 0
    of vkSet:
        value.setValue.len > 0
    else:
        true

proc executeStatements*(self: Interpreter, statements: seq[Expr]): Value =
    var resultValue = noneValue()
    for statement in statements:
        resultValue = statement.accept(self)
    resultValue

proc executeInstanceMethod*(self: Interpreter, instanceId: string,
                            function: FunctionExpr, arguments: seq[Expr]): Value =
    var callEnvironment = self.environment
    callEnvironment[function.parameters[0].name] = instanceValue(instanceId)
    if arguments.len > 1:
        for index in 1 ..< arguments.len:
            let parameterIndex = index
            if parameterIndex < function.parameters.len:
                callEnvironment[function.parameters[parameterIndex].name] =
                    arguments[index].accept(self)
    var savedEnvironment = self.environment
    self.environment = callEnvironment
    try:
        let resultValue = executeStatements(self, function.body)
        self.environment = savedEnvironment
        resultValue
    except ThmReturn as returned:
        self.environment = savedEnvironment
        returned.value

proc interpret*(self: Interpreter, programs: Programs): seq[Value] =
    var results: seq[Value] = @[]
    for stmt in programs.statements:
        let value = self.evaluate(stmt)
        results.add(value)
    return results