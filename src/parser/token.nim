#[
    Token definitions for the Thm language.

    A Token carries its kind, its textual value and its source span
    (line/column of the first character and of the end of the token).
    Columns and lines are 1-based. Newlines are normalized by the lexer to
    '\n', so COLUMN counting is always performed on normalized text.
]#

import std/tables

type
    TokenKind* = enum
        # end of input
        Eof,
        # line separator
        Newline,
        # user defined name
        Identifier,

        # literals
        Integer,
        Float,
        String,
        RawString,
        True,
        False,
        None,

        # arithmetic operators
        Add,
        Sub,
        Mul,
        Div,
        Mod,
        Power,
        FloorDiv,
        ShiftLeft,
        ShiftRight,

        # logical operators
        And,
        Or,
        Not,

        # comparison operators
        EqEq,
        Neq,
        Lt,
        Gt,
        LtEq,
        GtEq,
        In,
        NotIn,
        Is,
        IsNot,

        # assignment operators
        Assign,
        AddAssign,
        SubAssign,
        MulAssign,
        DivAssign,
        ModAssign,
        PowerAssign,
        FloorDivAssign,
        AndAssign,
        OrAssign,
        XorAssign,
        ShiftLeftAssign,
        ShiftRightAssign,

        # bitwise operators
        BitwiseAnd,
        BitwiseOr,
        BitwiseXor,
        BitwiseNot,

        # keywords
        Class,
        Func,
        Function,
        Do, ## do { ... } block introducer
        If,
        ElIf,
        Else,
        Return,
        Break,
        Continue,
        While,
        For,
        Async,
        Await,
        Lambda,
        Super,
        Typedef,
        Static,
        Import,
        As,
        From,
        Try,
        Except,
        Finally,
        Raise,
        Pass,
        Global,
        Switch,
        Case,
        Default,
        Nonlocal,
        Yield,

        # special characters
        LParen,
        RParen,
        LBrace,
        RBrace,
        LBracket,
        RBracket,
        Comma,
        Dot,
        Colon,
        Semicolon,
        At,
        Star,       ## '*' inside parameter/argument/assignment targets
        StarStar,   ## '**' inside parameter/argument/assignment targets
        Arrow,      ## '->' in return type annotations

    Token* = object
        kind*: TokenKind
        value*: string
        ## line of the first character of the token
        line*: int
        ## column of the first character of the token
        column*: int
        ## line on which the last character of the token appears
        endLine*: int
        ## column just after the last character of the token
        endCol*: int

proc isAssignmentKind*(kind: TokenKind): bool =
    kind in {Assign, AddAssign, SubAssign, MulAssign, DivAssign, ModAssign,
             PowerAssign, FloorDivAssign, AndAssign, OrAssign, XorAssign,
             ShiftLeftAssign, ShiftRightAssign}

const compoundOperatorMap* = {
    AddAssign: "+=", SubAssign: "-=", MulAssign: "*=", DivAssign: "/=",
    ModAssign: "%=", PowerAssign: "**=", FloorDivAssign: "//=",
    AndAssign: "&=", OrAssign: "|=", XorAssign: "^=",
    ShiftLeftAssign: "<<=", ShiftRightAssign: ">>="
}.toTable

proc binaryOperatorFor*(kind: TokenKind): TokenKind =
    ## Maps an augmented assignment operator to the plain binary operator it
    ## applies (`+=` -> `+`). Returns `Assign` for plain assignment.
    case kind
    of AddAssign: Add
    of SubAssign: Sub
    of MulAssign: Mul
    of DivAssign: Div
    of ModAssign: Mod
    of PowerAssign: Power
    of FloorDivAssign: FloorDiv
    of AndAssign: BitwiseAnd
    of OrAssign: BitwiseOr
    of XorAssign: BitwiseXor
    of ShiftLeftAssign: ShiftLeft
    of ShiftRightAssign: ShiftRight
    else: Assign

proc `$`*(token: Token): string =
    if token.kind == Eof: "<eof>"
    elif token.kind == Newline: "newline"
    elif token.value.len > 0: "\"" & token.value & "\""
    else: $token.kind
