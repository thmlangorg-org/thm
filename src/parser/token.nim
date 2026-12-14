

#[

here is the all token list of thm lang
there is a Token object for buindil all property like line,column,type,token value
and there is the all token type/name are defined
]#

type
    # all token name/type
    TokenKind* = enum
        # language core tokens
        Eof,# for meaning end programs
        Newline, # for seperate the source file line
        Identifier, # for variable name, function name, class name etc

        #type litelers
        Integer,
        Float,
        String,
        Fstring,
        BstringStart,
        BstringEnd,
        RawStringStart,
        RawStringEnd,
        True,
        False,
        None,

        # operators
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

        # relational operators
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
        NotAssign,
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
        Do,## do{} block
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
    # Token object
    Token* = object
        case kind*:TokenKind
        of TokenKind.Fstring:
            fstringValue*:seq[Token]
        else:
            value*:string
        line*:int
        column*:int
        endLine*:int
        endCol*:int
