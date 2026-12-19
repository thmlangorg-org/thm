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

    test "validates Unicode code points in Bangla identifiers":
        var lexer = newLexer("বাংলা_নাম১২ name বাংলা2", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.Identifier
        check tokens[0].value == "বাংলা_নাম১২"
        check tokens[1].kind == TokenKind.Identifier
        check tokens[1].value == "name"
        check tokens[2].kind == TokenKind.Identifier
        check tokens[2].value == "বাংলা2"

    test "rejects mixed-script and unsupported Bangla identifier characters":
        for source in ["নামname", "নামالعربية", "নাম中文", "নাম🙂",
                        "নাম\u0301", "নাম\u200d", "নাম\u200c", "\u09beনাম"]:
            var lexer = newLexer(source, "test.thm")
            expect NoStackError:
                discard lexer.tokenize()

    test "rejects malformed UTF-8":
        var lexer = newLexer("\x80নাম", "test.thm")
        expect NoStackError:
            discard lexer.tokenize()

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
        check tokens[0].kind == TokenKind.String
        check tokens[1].kind == TokenKind.Integer
        check tokens[2].kind == TokenKind.Integer

    test "decodes Unicode escapes as UTF-8 and accepts decimal float forms":
        var lexer = newLexer("\"\\u09A8\\U0001F642\" 1. 1.e2 1_000.5e1_0", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].value == "ন🙂"
        check tokens[1].kind == TokenKind.Float
        check tokens[1].value == "1."
        check tokens[2].kind == TokenKind.Float
        check tokens[2].value == "1.e2"
        check tokens[3].kind == TokenKind.Float
        check tokens[3].value == "1000.5e10"

    test "rejects invalid Unicode scalar escapes":
        var lexer = newLexer("\"\\uD800\"", "test.thm")
        expect NoStackError:
            discard lexer.tokenize()

    test "keeps raw string literals distinct from interpolated strings":
        var lexer = newLexer("`value ${name}` \"value ${name}\"", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.RawString
        check tokens[1].kind == TokenKind.String

    test "tokenizes Bangla digits as normalized numeric literals":
        var lexer = newLexer("১২৩৪৫৬৭৮৯ + ১.৫e২", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.Integer
        check tokens[0].value == "123456789"
        check tokens[2].kind == TokenKind.Float
        check tokens[2].value == "1.5e2"

    test "rejects mixing Bangla and English digits in one expression":
        for source in ["1 + ৩", "১ + 3", "12৩"]:
            var lexer = newLexer(source, "test.thm")
            expect NoStackError:
                discard lexer.tokenize()

    test "resets digit script at statement boundaries":
        var lexer = newLexer("x = 1\ny = ৩", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[2].value == "1"
        check tokens[6].value == "3"

    test "tokenizes Bangla switch labels":
        var lexer = newLexer("নির্বাচন (x) { ক্ষেত্র ১: ডিফল্ট: }", "test.thm")
        let tokens = lexer.tokenize()
        check tokens[0].kind == TokenKind.Switch
        check tokens[5].kind == TokenKind.Case
        check tokens[8].kind == TokenKind.Default
