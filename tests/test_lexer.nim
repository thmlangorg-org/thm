import unittest

from ../src/parser/lexer import Lexer, newLexer, tokenize
from ../src/parser/token import TokenKind
from ../src/errors/error import NoStackError

suite "Lexer":
    test "tokenizes keywords operators and literals":
        var lexer = newLexer("if x >= 10.5 do { x = x + 1 }", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.If
        check tokens[2].kind == TokenKind.GtEq
        check tokens[3].kind == TokenKind.Float
        check tokens[4].kind == TokenKind.Do
        check tokens[^1].kind == TokenKind.Eof

    test "tokenizes Bangla keywords and identifiers":
        var lexer = newLexer("যদি নাম", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.If
        check tokens[1].kind == TokenKind.Identifier

    test "rejects unterminated strings":
        var lexer = newLexer("\"hello", "test.thm")
        expect NoStackError:
            discard lexer.tokenize()

    test "tokenizes brackets decorators and additional keywords":
        var lexer = newLexer("@staticfunc async func add(a) do { values = [1, 2] }", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.At
        check tokens[1].kind == TokenKind.Static
        check tokens[2].kind == TokenKind.Async
        check tokens[3].kind == TokenKind.Function
        check tokens[12].kind == TokenKind.LBracket
        check tokens[16].kind == TokenKind.RBracket

    test "tokenizes format strings and based integers":
        var lexer = newLexer("\"নাম ${name}\" 0xff 0b101", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.Fstring
        check tokens[1].kind == TokenKind.Integer
        check tokens[2].kind == TokenKind.Integer
