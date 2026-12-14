

from src/parser/parser import Parser, newParser,parse
from src/parser/lexer import Lexer, newLexer,tokenize
from src/parser/ast import ValueKind
from src/interpreter/interp import Interpreter, newInterpreter,interpret
from src/errors/error import TraceBackError, NoStackError, ErrorType, StackBack,formatNoneStackError,formatTraceBackError



var
    testFilePath = "tests/test1.thm"
    testSourceCode = """
        12 + 8
    """

try:
    var lexer = newLexer(testSourceCode, testFilePath)
    let tokens = lexer.tokenize()
    var parser = newParser(tokens, testFilePath)
    let programs = parser.parse()
    let interpreter = newInterpreter(testFilePath)
    let results = interpreter.interpret(programs)

    for result in results:
        case result.kind
        of vkInt:
            echo "Result: ", result.kind, " ", result.intValue
        of vkFloat:
            echo "Result: ", result.kind, " ", result.floatValue
        of vkString:
            echo "Result: ", result.kind, " ", result.stringValue

except TraceBackError as e:
    echo formatTraceBackError(e)
except NoStackError as e:
    echo formatNoneStackError(e)