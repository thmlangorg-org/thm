#
# Language Server Protocol implementation for Thm.
#

import std/[json, options, sequtils, strutils, tables, unicode]
import parser/[lexer, parser, token]
import errors/error as errorModule
import semantic/validate

type Document = object
    text: string
    version: int

var documents = initTable[string, Document]()

const keywordWords = [
    "and", "as", "async", "await", "break", "case", "class", "continue",
    "default", "do", "elif", "else", "except", "false", "finally", "for",
    "from", "func", "global", "if", "import", "in", "is", "lambda", "none",
    "nonlocal", "not", "or", "pass", "raise", "return", "static", "staticfunc", "super",
    "switch", "true", "try", "typedef", "while", "yield",
    "এবং", "অন্যথায়", "অবশেষ", "আনয়ন", "উত্থাপন", "কর", "করো",
    "চালিয়ে", "চালিয়ে_যাও", "চলো", "চেষ্টা", "জন্য", "যদি", "যেমন",
    "যতক্ষণ", "যখন", "ক্লাস", "শ্রেণি", "শ্রেনি", "শূন্য", "শুন্য", "সত্য", "সুপার",
    "ধরন", "ধরা", "না", "নহলে", "প্রয়োগ", "প্রচলিত", "ফাংশন", "ফেরত",
    "ফিরত", "বৈশ্বিক", "ভাঙ", "ভাঙা", "মধ্যে", "মধ্যেনয়", "মিথ্যা",
    "হয়", "হয়না", "অপেক্ষা", "অপেক্ষিত", "সমকালীন", "ল্যাম্বডা",
    "টাইপ", "স্থির", "সুইচ", "নির্বাচন", "কেস", "ক্ষেত্র", "ডিফল্ট",
    "পূর্বনির্ধারিত"
]

const builtinWords = [
    "print", "write", "দেখাও", "len", "str", "repr", "int", "float", "bool",
    "type", "isinstance", "abs", "round", "min", "max", "sum", "sorted",
    "enumerate", "zip", "any", "all", "reversed", "list", "tuple", "set",
    "range", "id", "callable", "hash", "next", "iter", "getattr", "hasattr",
    "setattr",
    "Exception", "ValueError", "TypeError", "NameError", "AttributeError",
    "IndexError", "KeyError", "RuntimeError", "ZeroDivisionError", "ImportError",
    "StopIteration", "SyntaxError", "IndentationError"
]

proc asInt(node: JsonNode, key: string, default = 0): int =
    if node.kind == JObject and node.hasKey(key) and node[key].kind == JInt:
        node[key].getInt
    else:
        default

proc asString(node: JsonNode, key: string, default = ""): string =
    if node.kind == JObject and node.hasKey(key) and node[key].kind == JString:
        node[key].getStr
    else:
        default

proc send(node: JsonNode) =
    let payload = $node
    stdout.write("Content-Length: " & $payload.len & "\r\n\r\n")
    stdout.write(payload)
    stdout.flushFile()

proc respond(id, value: JsonNode) =
    send(%*{"jsonrpc": "2.0", "id": id, "result": value})

proc respondError(id: JsonNode, code: int, message: string) =
    send(%*{"jsonrpc": "2.0", "id": id,
            "error": {"code": code, "message": message}})

proc readMessage(): Option[JsonNode] =
    var contentLength = -1
    var header: string
    while stdin.readLine(header):
        if header.len == 0: break
        let separator = header.find(':')
        if separator >= 0 and header[0 ..< separator].toLowerAscii == "content-length":
            try:
                contentLength = parseInt(header[separator + 1 .. ^1].strip)
            except ValueError:
                contentLength = -1
    if contentLength < 0:
        return none(JsonNode)
    var payload = newString(contentLength)
    var bytesRead = 0
    while bytesRead < contentLength:
        let count = stdin.readChars(payload.toOpenArray(bytesRead, contentLength - 1))
        if count <= 0: break
        bytesRead += count
    if bytesRead != contentLength:
        return none(JsonNode)
    try:
        some(parseJson(payload))
    except JsonParsingError as error:
        stderr.writeLine("thmlsp: malformed JSON-RPC payload: " & error.msg)
        some(newJNull())

proc lineBounds(source: string, lineNo: int): tuple[first, last: int] =
    var currentLine = 0
    var first = 0
    for index, character in source:
        if currentLine == lineNo:
            if character == '\n':
                return (first, if index > first and source[index - 1] == '\r':
                    index - 1 else: index)
        if character == '\n':
            inc currentLine
            first = index + 1
    if currentLine == lineNo:
        return (first, source.len)
    (source.len, source.len)

proc utf16Length(text: string): int =
    var index = 0
    while index < text.len:
        let rune = runeAt(text, index)
        result += (if rune.int > 0xFFFF: 2 else: 1)
        index += runeLenAt(text, index)

proc byteColumnToUtf16(source: string, lineNo, byteColumn: int): int =
    let bounds = lineBounds(source, lineNo)
    let endIndex = min(bounds.first + max(byteColumn - 1, 0), bounds.last)
    utf16Length(source[bounds.first ..< endIndex])

proc utf16ColumnToOffset(source: string, lineNo, character: int): int =
    let bounds = lineBounds(source, lineNo)
    var index = bounds.first
    var units = 0
    while index < bounds.last and units < character:
        let rune = runeAt(source, index)
        let runeUnits = if rune.int > 0xFFFF: 2 else: 1
        if units + runeUnits > character: break
        units += runeUnits
        index += runeLenAt(source, index)
    index

proc lspPosition(source: string, lineNo, byteColumn: int): JsonNode =
    %*{"line": max(lineNo - 1, 0),
       "character": byteColumnToUtf16(source, lineNo - 1, byteColumn)}

proc tokenRange(source: string, token: Token): JsonNode =
    %*{"start": lspPosition(source, token.line, token.column),
       "end": lspPosition(source, token.endLine, token.endCol)}

proc positionOffset(source: string, position: JsonNode): int =
    let lineNo = asInt(position, "line")
    let character = asInt(position, "character")
    utf16ColumnToOffset(source, lineNo, character)

proc tokenizeForFeatures(source, uri: string): seq[Token]

proc tokenAt(source: string, tokens: seq[Token], position: JsonNode): Token =
    let offset = positionOffset(source, position)
    for token in tokens:
        if token.kind in {Identifier, Integer, Float, String} or
           token.value in keywordWords or token.value in builtinWords:
            let start = positionOffset(source, %*{"line": token.line - 1,
                    "character": byteColumnToUtf16(source, token.line - 1, token.column)})
            let finish = positionOffset(source, %*{"line": token.endLine - 1,
                    "character": byteColumnToUtf16(source, token.endLine - 1, token.endCol)})
            if offset >= start and offset <= finish:
                return token
    Token(kind: Eof)

proc tokenStartOffset(source: string, token: Token): int =
    let bounds = lineBounds(source, token.line - 1)
    min(bounds.first + token.column - 1, bounds.last)

proc tokenEndOffset(source: string, token: Token): int =
    let bounds = lineBounds(source, token.endLine - 1)
    min(bounds.first + token.endCol - 1, bounds.last)

proc signatureHelp(source: string, tokens: seq[Token],
                   position: JsonNode): JsonNode =
    let cursor = positionOffset(source, position)
    var parens: seq[int] = @[]
    for index, token in tokens:
        if tokenStartOffset(source, token) > cursor: break
        case token.kind
        of LParen:
            parens.add(index)
        of RParen:
            if parens.len > 0: parens.setLen(parens.len - 1)
        else:
            discard
    if parens.len == 0: return newJNull()
    let callOpen = parens[^1]
    if callOpen == 0 or tokens[callOpen - 1].kind != Identifier:
        return newJNull()
    let functionName = tokens[callOpen - 1].value
    var signatureSource = source
    var signatureTokens = tokens
    var declarationIndex = -1
    block findDeclaration:
        for uri, document in documents:
            let candidateTokens = tokenizeForFeatures(document.text, uri)
            for index in 1 ..< candidateTokens.len:
                if candidateTokens[index].kind == Identifier and
                   candidateTokens[index].value == functionName and
                   candidateTokens[index - 1].kind == Function:
                    declarationIndex = index
                    signatureSource = document.text
                    signatureTokens = candidateTokens
                    break findDeclaration
    if declarationIndex < 0: return newJNull()
    var declarationOpen = declarationIndex + 1
    while declarationOpen < signatureTokens.len and
          signatureTokens[declarationOpen].kind != LParen and
          signatureTokens[declarationOpen].kind notin {Newline, LBrace, Eof}:
        inc declarationOpen
    if declarationOpen >= signatureTokens.len or
       signatureTokens[declarationOpen].kind != LParen:
        return newJNull()

    var parameters = newJArray()
    var parameterLabels: seq[string] = @[]
    var segmentStart = declarationOpen + 1
    var depth = 0
    var declarationClose = tokens.len
    for index in declarationOpen + 1 ..< signatureTokens.len:
        case signatureTokens[index].kind
        of LParen, LBracket, LBrace:
            inc depth
        of RParen:
            if depth == 0:
                declarationClose = index
                if segmentStart < index:
                    let first = tokenStartOffset(signatureSource, signatureTokens[segmentStart])
                    let last = tokenEndOffset(signatureSource, signatureTokens[index - 1])
                    let label = signatureSource[first ..< last].strip
                    if label.len > 0 and label != "*":
                        parameterLabels.add(label)
                break
            dec depth
        of RBracket, RBrace:
            if depth > 0: dec depth
        of Comma:
            if depth == 0:
                if segmentStart < index:
                    let first = tokenStartOffset(signatureSource, signatureTokens[segmentStart])
                    let last = tokenEndOffset(signatureSource, signatureTokens[index - 1])
                    let label = signatureSource[first ..< last].strip
                    if label.len > 0 and label != "*":
                        parameterLabels.add(label)
                segmentStart = index + 1
        else:
            discard
    if declarationClose == tokens.len: return newJNull()
    for label in parameterLabels:
        parameters.add(%*{"label": label})

    var activeParameter = 0
    depth = 0
    for index in callOpen + 1 ..< tokens.len:
        if tokenStartOffset(source, tokens[index]) >= cursor: break
        case tokens[index].kind
        of LParen, LBracket, LBrace:
            inc depth
        of RParen, RBracket, RBrace:
            if depth > 0: dec depth
        of Comma:
            if depth == 0: inc activeParameter
        else:
            discard
    let label = functionName & "(" & parameterLabels.join(", ") & ")"
    %*{"signatures": [{"label": label, "parameters": parameters}],
       "activeSignature": 0, "activeParameter": activeParameter}

proc tokenizeSource(source, uri: string): seq[Token] =
    var lexer = newLexer(source, uri)
    lexer.tokenize()

proc tokenizeForFeatures(source, uri: string): seq[Token] =
    try:
        tokenizeSource(source, uri)
    except errorModule.NoStackError:
        @[]

proc diagnostic(source, uri: string): JsonNode =
    result = newJArray()
    try:
        let tokens = tokenizeSource(source, uri)
        var parser = newParser(tokens, uri)
        let program = parser.parse()
        validate(program, uri, source)
    except errorModule.NoStackError as error:
        let line = max(error.line - 1, 0)
        let start = lspPosition(source, error.line, error.column)
        var finish = start
        if error.line > 0:
            let bounds = lineBounds(source, line)
            let tokenStart = min(bounds.first + max(error.column - 1, 0), bounds.last)
            let tokenEnd = min(tokenStart + runeLenAt(source, tokenStart), bounds.last)
            let endColumn = max(tokenStart, tokenEnd)
            finish = %*{"line": line, "character": utf16Length(
                source[bounds.first ..< endColumn])}
        if finish["character"].getInt <= start["character"].getInt:
            finish = %*{"line": line, "character": start["character"].getInt + 1}
        result.add(%*{"range": {"start": start, "end": finish},
            "severity": 1, "source": "thm", "message": error.message,
            "code": error.typeis})

proc publishDiagnostics(uri: string) =
    if documents.hasKey(uri):
        let document = documents[uri]
        send(%*{"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "version": document.version,
                       "diagnostics": diagnostic(document.text, uri)}})

proc wordAt(tokens: seq[Token], source: string, position: JsonNode): Token =
    let token = tokenAt(source, tokens, position)
    if token.kind == Identifier or token.value in keywordWords or
       token.value in builtinWords:
        return token
    Token(kind: Eof)

proc isFunctionParameter(tokens: seq[Token], index: int): bool =
    var parenDepth = 0
    var cursor = index - 1
    while cursor >= 0:
        case tokens[cursor].kind
        of RParen:
            inc parenDepth
        of LParen:
            if parenDepth == 0:
                return cursor >= 2 and tokens[cursor - 1].kind == Identifier and
                       tokens[cursor - 2].kind == Function
            dec parenDepth
        of Newline, Semicolon, LBrace, RBrace:
            if parenDepth == 0: return false
        else:
            discard
        dec cursor
    false

proc isCallKeyword(tokens: seq[Token], index: int): bool =
    var parenDepth = 0
    var cursor = index - 1
    while cursor >= 0:
        case tokens[cursor].kind
        of RParen:
            inc parenDepth
        of LParen:
            if parenDepth == 0:
                return cursor > 0 and
                       tokens[cursor - 1].kind in {Identifier, RParen, RBracket} and
                       (cursor < 2 or tokens[cursor - 2].kind != Function)
            dec parenDepth
        of Newline, Semicolon, LBrace, RBrace:
            if parenDepth == 0: return false
        else:
            discard
        dec cursor
    false

proc isDeclaration(tokens: seq[Token], index: int): tuple[yes: bool, kind: int] =
    if index > 0 and tokens[index - 1].kind in {Function, Class, Typedef}:
        let kind = case tokens[index - 1].kind
            of Function: 12
            of Class: 5
            else: 14
        return (true, kind)
    if index > 0 and tokens[index - 1].kind in {For, As}:
        return (true, 13)
    if isFunctionParameter(tokens, index):
        return (true, 13)
    if not isCallKeyword(tokens, index) and index + 1 < tokens.len and
       (tokens[index + 1].kind == Assign or isAssignmentKind(tokens[index + 1].kind)):
        return (true, 13)
    if not isCallKeyword(tokens, index) and index + 1 < tokens.len and
       tokens[index + 1].kind == Colon:
        var cursor = index + 2
        while cursor < tokens.len and tokens[cursor].kind notin {
                Newline, Semicolon, RBrace, Eof}:
            if tokens[cursor].kind == Assign:
                return (true, 13)
            inc cursor
    (false, 13)

proc completionItems(source: string, tokens: seq[Token],
                    position: JsonNode): JsonNode =
    result = newJArray()
    for word in keywordWords:
        result.add(%*{"label": word, "kind": 14})
    for word in builtinWords:
        result.add(%*{"label": word, "kind": 3,
                      "detail": "Thm built-in"})
    var known = keywordWords.toSeq
    for word in builtinWords:
        known.add(word)
    let cursor = positionOffset(source, position)
    for index, token in tokens:
        if tokenStartOffset(source, token) >= cursor: break
        if token.kind == Identifier and token.value notin known:
            let declaration = isDeclaration(tokens, index)
            if declaration.yes:
                let detail = case declaration.kind
                    of 12: "Thm function"
                    of 5: "Thm class"
                    else: "Thm symbol"
                result.add(%*{"label": token.value, "kind": declaration.kind,
                              "detail": detail})
                known.add(token.value)

proc hoverContents(word: string): string =
    if word in keywordWords:
        return "**Thm keyword** `" & word & "`"
    if word in builtinWords:
        return "**Thm built-in** `" & word & "`"
    ""

proc hoverContents(word: string, tokens: seq[Token]): string =
    result = hoverContents(word)
    if result.len > 0: return
    for index, token in tokens:
        if token.kind == Identifier and token.value == word:
            let declaration = isDeclaration(tokens, index)
            if declaration.yes:
                let description = case declaration.kind
                    of 12: "function"
                    of 5: "class"
                    of 14: "type alias"
                    else: "symbol"
                return "**Thm " & description & "** `" & word & "`"

proc definitionLocation(name: string): JsonNode =
    for uri, document in documents:
        let tokens = tokenizeForFeatures(document.text, uri)
        for index, token in tokens:
            if token.kind == Identifier and token.value == name:
                let declaration = isDeclaration(tokens, index)
                if declaration.yes:
                    return %*{"uri": uri, "range": tokenRange(document.text, token)}
    newJNull()

proc documentSymbols(source: string, tokens: seq[Token]): JsonNode =
    result = newJArray()
    for index, token in tokens:
        if token.kind != Identifier: continue
        if isFunctionParameter(tokens, index): continue
        let declaration = isDeclaration(tokens, index)
        if declaration.yes:
            result.add(%*{"name": token.value, "kind": declaration.kind,
                "range": tokenRange(source, token),
                "selectionRange": tokenRange(source, token)})

proc handleRequest(message: JsonNode) =
    if message.kind != JObject:
        return
    let methodName = asString(message, "method")
    let hasId = message.kind == JObject and message.hasKey("id")
    let id = if hasId: message["id"] else: newJNull()
    let params = if message.hasKey("params"): message["params"] else: newJObject()
    case methodName
    of "initialize":
        respond(id, %*{"capabilities": {
            "textDocumentSync": 1,
            "completionProvider": {"resolveProvider": false,
                                   "triggerCharacters": ["."]},
            "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
            "hoverProvider": true,
            "definitionProvider": true,
            "documentSymbolProvider": true,
            "referencesProvider": true
        }, "serverInfo": {"name": "thmlsp", "version": "0.1.0"}})
    of "initialized", "$/setTrace", "$/cancelRequest":
        discard
    of "shutdown":
        respond(id, newJNull())
    of "exit":
        quit(0)
    of "textDocument/didOpen":
        let document = params["textDocument"]
        let uri = asString(document, "uri")
        documents[uri] = Document(text: asString(document, "text"),
                                  version: asInt(document, "version"))
        publishDiagnostics(uri)
    of "textDocument/didChange":
        let document = params["textDocument"]
        let uri = asString(document, "uri")
        if documents.hasKey(uri) and params.hasKey("contentChanges") and
                params["contentChanges"].len > 0:
            let oldVersion = documents[uri].version
            let newVersion = asInt(document, "version", oldVersion)
            # We advertise Full synchronization; range-based edits are invalid
            # for this mode and must not silently replace the whole buffer.
            if newVersion <= oldVersion or
                    params["contentChanges"][^1].kind != JObject or
                    not params["contentChanges"][^1].hasKey("text") or
                    params["contentChanges"][^1].hasKey("range"):
                return
            documents[uri] = Document(text: asString(params["contentChanges"][^1], "text"),
                                      version: newVersion)
            publishDiagnostics(uri)
    of "textDocument/didClose":
        let uri = asString(params["textDocument"], "uri")
        documents.del(uri)
        send(%*{"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "diagnostics": newJArray()}})
    of "textDocument/completion":
        let uri = asString(params["textDocument"], "uri")
        if not documents.hasKey(uri):
            respond(id, %*{"isIncomplete": false, "items": newJArray()})
        else:
            let source = documents[uri].text
            let tokens = tokenizeForFeatures(source, uri)
            respond(id, %*{"isIncomplete": false,
                           "items": completionItems(source, tokens, params["position"])})
    of "textDocument/hover", "textDocument/definition", "textDocument/references",
       "textDocument/signatureHelp",
       "textDocument/documentSymbol":
        let uri = asString(params["textDocument"], "uri")
        if not documents.hasKey(uri):
            respond(id, if methodName == "textDocument/documentSymbol": newJArray()
                        elif methodName == "textDocument/references": newJArray()
                        else: newJNull())
        else:
            let source = documents[uri].text
            let tokens = tokenizeForFeatures(source, uri)
            case methodName
            of "textDocument/signatureHelp":
                respond(id, signatureHelp(source, tokens, params["position"]))
            of "textDocument/hover":
                let selected = wordAt(tokens, source, params["position"])
                let contents = hoverContents(selected.value, tokens)
                if contents.len == 0:
                    respond(id, newJNull())
                else:
                    respond(id, %*{"contents": {"kind": "markdown", "value": contents},
                                    "range": tokenRange(source, selected)})
            of "textDocument/definition":
                let selected = wordAt(tokens, source, params["position"])
                respond(id, definitionLocation(selected.value))
            of "textDocument/references":
                let selected = wordAt(tokens, source, params["position"])
                var locations = newJArray()
                if selected.kind != Eof:
                    let context = if params.hasKey("context"): params["context"]
                                   else: newJObject()
                    let includeDeclaration = context.kind == JObject and
                        context.hasKey("includeDeclaration") and
                        context["includeDeclaration"].kind == JBool and
                        context["includeDeclaration"].getBool
                    for documentUri, document in documents:
                        let documentTokens = tokenizeForFeatures(document.text, documentUri)
                        for index, token in documentTokens:
                            if token.kind == Identifier and token.value == selected.value and
                               (includeDeclaration or not isDeclaration(documentTokens, index).yes):
                                locations.add(%*{"uri": documentUri,
                                    "range": tokenRange(document.text, token)})
                respond(id, locations)
            else:
                respond(id, documentSymbols(source, tokens))
    else:
        if hasId:
            respondError(id, -32601, "Method not found: " & methodName)

when isMainModule:
    while true:
        var message: JsonNode
        try:
            let incoming = readMessage()
            if incoming.isNone: break
            message = incoming.get
            handleRequest(message)
        except CatchableError as error:
            stderr.writeLine("thmlsp: " & error.msg)
            if message.kind == JObject and message.hasKey("id"):
                respondError(message["id"], -32603, "Internal error")
        except Defect as error:
            # A malformed or temporarily incomplete editor buffer must not
            # take down the language server process. Keep serving subsequent
            # requests and leave the failure visible in the server log.
            stderr.writeLine("thmlsp: recovered from internal defect: " & error.msg)
            if message.kind == JObject and message.hasKey("id"):
                respondError(message["id"], -32603, "Internal error")
