#
# Language Server Protocol implementation for Thm.
#

import std/[json, options, sequtils, strutils, tables, unicode, os]
import parser/[lexer, parser, token]
import errors/error as errorModule
import semantic/validate
import semantic/analyzer

type Document = object
    text: string
    version: int

var documents = initTable[string, Document]()
var analysis = newAnalysis()
var analyzerEnabled = false
var initialRoots: seq[string] = @[]

const keywordWords = [
    "and", "as", "async", "await", "break", "case", "class", "continue",
    "default", "do", "elif", "else", "except", "false", "finally", "for",
    "from", "func", "global", "if", "import", "in", "is", "none",
    "nonlocal", "not", "or", "pass", "raise", "return", "static", "staticfunc", "super",
    "switch", "true", "try", "typedef", "while", "yield",
    "এবং", "অন্যথায়", "অবশেষ", "আনয়ন", "উত্থাপন", "কর", "করো",
    "চালিয়ে", "চালিয়ে_যাও", "চলো", "চেষ্টা", "জন্য", "যদি", "যেমন",
    "যতক্ষণ", "যখন", "ক্লাস", "শ্রেণি", "শ্রেনি", "শূন্য", "শুন্য", "সত্য", "সুপার",
    "ধরন", "ধরা", "না", "নহলে", "প্রয়োগ", "প্রচলিত", "ফাংশন", "ফেরত",
    "ফিরত", "বৈশ্বিক", "ভাঙ", "ভাঙা", "মধ্যে", "মধ্যেনয়", "মিথ্যা",
    "হয়", "হয়না", "অপেক্ষা", "অপেক্ষিত", "সমকালীন",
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

const MaxMessageBytes* = 16 * 1024 * 1024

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
    if contentLength < 0 or contentLength > MaxMessageBytes:
        if contentLength > MaxMessageBytes:
            stderr.writeLine("thmlsp: Content-Length " & $contentLength &
                             " exceeds the maximum of " & $MaxMessageBytes & " bytes")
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

proc decodeUrl*(text: string): string =
    ## Percent-decodes a file URI path (`%20` -> space).
    var index = 0
    while index < text.len:
        if text[index] == '%' and index + 2 < text.len:
            try:
                result.add(chr(parseHexInt(text[index + 1 .. index + 2])))
                index += 3
                continue
            except ValueError:
                discard
        result.add(text[index])
        inc index

proc uriPath(uri: string): string =
    if uri.startsWith("file://"):
        var path = uri[7 .. ^1]
        if path.startsWith("localhost/"): path = path[10 .. ^1]
        try:
            return decodeUrl(path)
        except CatchableError:
            return path
    ""

proc ensureAnalyzer() =
    ## Configures the analyzer with the server's search paths (workspace
    ## roots, initializationOptions and the standard Thm library folders).
    if analyzerEnabled: return
    analyzerEnabled = true
    var paths: seq[string] = @[]
    for root in initialRoots:
        if root.len == 0: continue
        paths.add(root)
        for sub in ["lib", "stdlib", "src" / "modules"]:
            let candidate = root / sub
            if dirExists(candidate) and candidate notin paths: paths.add(candidate)
    let cwd = getCurrentDir()
    for candidate in [cwd, cwd / "lib", cwd / "src" / "modules",
                      cwd / "stdlib", getHomeDir() / ".thm" / "lib",
                      getAppDir() / "lib"]:
        if dirExists(candidate) and candidate notin paths: paths.add(candidate)
    analysis.setSearchPaths(paths)

proc syncDocument(uri: string) =
    if uri in documents:
        ensureAnalyzer()
        discard analysis.openDocument(uri, documents[uri].text)

proc toLspRange(line, column, endLine, endColumn: int): JsonNode =
    ## The analyzer reports 1-based byte columns; LSP counts UTF-16 units.
    let startLine = max(line - 1, 0)
    let finishLine = max(endLine - 1, startLine)
    %*{"start": {"line": startLine, "character": max(column - 1, 0)},
       "end": {"line": finishLine, "character": max(endColumn - 1, 0)}}

proc analyzerPosition(source: string, position: JsonNode): tuple[line, column: int] =
    ## Converts an LSP position (0-based line, UTF-16 character) to analyzer
    ## coordinates (1-based line, byte column).
    let line = asInt(position, "line")
    let character = asInt(position, "character")
    let bounds = lineBounds(source, line)
    let offset = utf16ColumnToOffset(source, line, character)
    (line + 1, max(offset - bounds.first + 1, 1))

proc completionResponse(source: string, uri: string, position: JsonNode): JsonNode =
    let (line, column) = analyzerPosition(source, position)
    var items = newJArray()
    for entry in completionQuery(analysis, uri, source, line - 1, column - 1):
        var item = %*{"label": entry.label, "kind": entry.kind}
        if entry.detail.len > 0: item["detail"] = %newJString(entry.detail)
        if entry.documentation.len > 0:
            item["documentation"] = %*{"kind": "markdown", "value": entry.documentation}
        items.add(item)
    %*{"isIncomplete": false, "items": items}

proc hoverResponse(source: string, uri: string, position: JsonNode): JsonNode =
    let (line, column) = analyzerPosition(source, position)
    let found = hoverQuery(analysis, uri, line - 1, column - 1)
    if found.contents.len == 0: return newJNull()
    var hover = %*{"contents": {"kind": "markdown", "value": found.contents}}
    if found.hasRange:
        hover["range"] = toLspRange(found.startLine + 1, found.startColumn + 1,
                                    found.endLine + 1, found.endColumn + 1)
    hover

proc locationArray(items: seq[tuple[uri: string, line, column, endLine, endColumn: int]]):
        JsonNode =
    result = newJArray()
    for location in items:
        result.add(%*{"uri": location.uri,
            "range": toLspRange(location.line + 1, location.column + 1,
                                location.endLine + 1, location.endColumn + 1)})

proc definitionResponse(uri: string, position: JsonNode): JsonNode =
    let source = documents[uri].text
    let (line, column) = analyzerPosition(source, position)
    let found = definitionQuery(analysis, uri, line - 1, column - 1)
    if found.isNone: return newJNull()
    let location = found.get
    %*{"uri": location.uri,
       "range": toLspRange(location.line + 1, location.column + 1,
                           location.endLine + 1, location.endColumn + 1)}

proc referencesResponse(uri: string, position: JsonNode, params: JsonNode): JsonNode =
    let source = documents[uri].text
    let (line, column) = analyzerPosition(source, position)
    let context = if params.hasKey("context"): params["context"] else: newJObject()
    let includeDeclaration = context.kind == JObject and
        context.hasKey("includeDeclaration") and
        context["includeDeclaration"].kind == JBool and
        context["includeDeclaration"].getBool
    locationArray(referencesQuery(analysis, uri, line - 1, column - 1,
                                  includeDeclaration))

proc signatureResponse(uri: string, position: JsonNode): JsonNode =
    let source = documents[uri].text
    let (line, column) = analyzerPosition(source, position)
    let (signature, active) = signatureQuery(analysis, uri, line - 1, column - 1)
    if signature.isNone: return newJNull()
    let info = signature.get
    var parameters = newJArray()
    for parameter in info.parameters:
        parameters.add(%*{"label": parameter})
    %*{"signatures": [{"label": info.label, "parameters": parameters}],
       "activeSignature": 0, "activeParameter": active}

proc symbolsResponse(uri: string): JsonNode =
    result = newJArray()
    proc convert(symbol: DocumentSymbolInfo): JsonNode =
        var node = %*{"name": symbol.name, "kind": symbol.kind,
            "range": toLspRange(symbol.line + 1, symbol.column + 1,
                                symbol.endLine + 1, symbol.endColumn + 1),
            "selectionRange": toLspRange(symbol.line + 1, symbol.column + 1,
                                         symbol.endLine + 1, symbol.endColumn + 1)}
        if symbol.children.len > 0:
            var children = newJArray()
            for child in symbol.children: children.add(convert(child))
            node["children"] = children
        node
    for symbol in documentSymbolsQuery(analysis, uri):
        result.add(convert(symbol))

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
            let tokenLength = if tokenStart < source.len:
                                  runeLenAt(source, tokenStart) else: 1
            let tokenEnd = min(tokenStart + tokenLength, bounds.last)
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

proc matching(tokens: seq[Token], opening: int): int =
    if opening < 0 or opening >= tokens.len: return -1
    let closeKind = case tokens[opening].kind
        of LBrace: RBrace
        of LBracket: RBracket
        of LParen: RParen
        else: return -1
    var depth = 0
    for i in opening ..< tokens.len:
        if tokens[i].kind == tokens[opening].kind: inc depth
        elif tokens[i].kind == closeKind:
            dec depth
            if depth == 0: return i
    -1

proc dictKeys(tokens: seq[Token], opening: int): seq[string] =
    let close = matching(tokens, opening)
    if close < 0: return
    var i = opening + 1
    while i < close:
        if tokens[i].kind in {Identifier, String} and i + 1 < close and
           tokens[i + 1].kind == Colon:
            var key = tokens[i].value
            if tokens[i].kind == String and key.len >= 2:
                key = key[1 .. ^2]
            if key notin result: result.add(key)
            i += 2
            if i < close and tokens[i].kind in {LBrace, LBracket, LParen}:
                let endIndex = matching(tokens, i)
                if endIndex > i: i = endIndex
        elif tokens[i].kind in {LBrace, LBracket, LParen}:
            let endIndex = matching(tokens, i)
            if endIndex > i: i = endIndex
        inc i

proc classMembers(tokens: seq[Token], name: string): seq[string] =
    for i in 1 ..< tokens.len:
        if tokens[i].kind == Identifier and tokens[i].value == name and
           tokens[i - 1].kind == Class:
            var body = i + 1
            while body < tokens.len and tokens[body].kind != LBrace and
                  tokens[body].kind notin {Newline, Eof}: inc body
            if body >= tokens.len or tokens[body].kind != LBrace: return
            let finish = matching(tokens, body)
            if finish < 0: return
            for j in body + 1 ..< finish:
                if tokens[j].kind == Identifier and j > 0 and
                   tokens[j - 1].kind == Function and tokens[j].value notin result:
                    result.add(tokens[j].value)
                if tokens[j].kind == Identifier and j > 1 and
                   tokens[j - 1].kind == Dot and tokens[j - 2].value == "self" and
                   tokens[j].value notin result:
                    result.add(tokens[j].value)
            return

proc membersFor(tokens: seq[Token], root: string, path: seq[string]): seq[string] =
    var className = ""
    for i in 0 ..< tokens.len - 2:
        if tokens[i].kind == Identifier and tokens[i].value == root and
           tokens[i + 1].kind == Assign and tokens[i + 2].kind == Identifier and
           i + 3 < tokens.len and tokens[i + 3].kind == LParen:
            className = tokens[i + 2].value
    if className.len > 0 and path.len == 0:
        return classMembers(tokens, className)

    # Resolve literal dictionaries, including arbitrarily nested dictionaries:
    # profile = {user: {name: "..."}}; profile.user. -> name
    for i in 0 ..< tokens.len - 2:
        if tokens[i].kind != Identifier or tokens[i].value != root or
           tokens[i + 1].kind != Assign or tokens[i + 2].kind != LBrace: continue
        var opening = i + 2
        var valid = true
        for segment in path:
            var next = -1
            let finish = matching(tokens, opening)
            if finish < 0: break
            var j = opening + 1
            while j + 1 < finish:
                var key = tokens[j].value
                if tokens[j].kind == String and key.len >= 2: key = key[1 .. ^2]
                if tokens[j].kind in {Identifier, String} and key == segment and
                   tokens[j + 1].kind == Colon:
                    var valueIndex = j + 2
                    if valueIndex < finish and tokens[valueIndex].kind == LBrace:
                        next = valueIndex
                    break
                if tokens[j].kind in {LBrace, LBracket, LParen}:
                    let e = matching(tokens, j)
                    if e > j: j = e
                inc j
            if next < 0: valid = false; break
            opening = next
        if valid: return dictKeys(tokens, opening)

proc dottedContext(source: string, tokens: seq[Token], position: JsonNode):
        tuple[active: bool, root: string, path: seq[string]] =
    let cursor = positionOffset(source, position)
    var before = -1
    for i, token in tokens:
        if tokenStartOffset(source, token) >= cursor: break
        before = i
    if before >= 0 and tokens[before].kind == Identifier and before > 0 and
       tokens[before - 1].kind == Dot:
        dec before
    if before < 0 or tokens[before].kind != Dot: return
    result.active = true
    var i = before - 1
    if i < 0: return
    if tokens[i].kind != Identifier: return
    result.path = @[tokens[i].value]
    dec i
    while i >= 1 and tokens[i].kind == Dot and tokens[i - 1].kind == Identifier:
        if i >= 2 and tokens[i - 2].kind == Dot:
            result.path.insert(tokens[i - 1].value, 0)
            i -= 2
        else:
            result.root = tokens[i - 1].value
            return
    result.active = false

proc inImportStatement(source: string, position: JsonNode): bool =
    let bounds = lineBounds(source, asInt(position, "line"))
    let prefix = source[bounds.first ..< min(positionOffset(source, position), bounds.last)].strip
    prefix.startsWith("import ") or prefix == "import" or
        prefix.startsWith("from ") or prefix == "from"

proc addModuleCompletions(items: var JsonNode, source, uri: string) =
    let docDir = if uri.startsWith("file://"): parentDir(uri[7 .. ^1]) else: getCurrentDir()
    let roots = @[docDir, getCurrentDir(), getCurrentDir() / "lib",
                  getCurrentDir() / "src" / "modules",
                  getHomeDir() / ".thm" / "lib", getAppDir() / "lib"]
    for root in roots:
        if not dirExists(root): continue
        for kind, path in walkDir(root):
            let filename = extractFilename(path)
            if kind == pcDir and filename notin [".git", "nimcache", "node_modules"]:
                if filename notin ["src", "tests", "build", "docs", "examples", "vscode-thm"]:
                    items.add(%*{"label": filename, "kind": 9, "detail": "Thm package"})
            elif kind == pcFile and path.endsWith(".thm"):
                items.add(%*{"label": filename[0 ..< filename.len - 4], "kind": 9,
                             "detail": "Thm module"})

proc activeCall(tokens: seq[Token], source: string, position: JsonNode): int =
    let cursor = positionOffset(source, position)
    var stack: seq[int] = @[]
    for i, token in tokens:
        if tokenStartOffset(source, token) >= cursor: break
        case token.kind
        of LParen: stack.add(i)
        of RParen:
            if stack.len > 0: stack.setLen(stack.len - 1)
        else: discard
    if stack.len == 0: return -1
    let opening = stack[^1]
    if opening > 0 and tokens[opening - 1].kind == Identifier and
       (opening < 2 or tokens[opening - 2].kind != Function): opening - 1
    else: -1

proc namedArgumentItems(source: string, tokens: seq[Token], position: JsonNode): JsonNode =
    result = newJArray()
    let callee = activeCall(tokens, source, position)
    if callee < 0: return
    let functionName = tokens[callee].value
    var existing = initTable[string, bool]()
    let cursor = positionOffset(source, position)
    var open = callee + 1
    while open < tokens.len and tokens[open].kind != LParen: inc open
    var depth = 0
    for i in open + 1 ..< tokens.len:
        if tokenStartOffset(source, tokens[i]) >= cursor: break
        case tokens[i].kind
        of LParen, LBracket, LBrace: inc depth
        of RParen, RBracket, RBrace:
            if depth > 0: dec depth
        of Comma:
            if depth == 0: discard
        of Assign:
            if depth == 0 and i > open + 1 and tokens[i - 1].kind == Identifier:
                existing[tokens[i - 1].value] = true
        else: discard
    block search:
        for uri, document in documents:
            let decl = tokenizeForFeatures(document.text, uri)
            for i in 1 ..< decl.len:
                if decl[i].kind != Identifier or decl[i].value != functionName or
                   decl[i - 1].kind != Function: continue
                var paren = i + 1
                while paren < decl.len and decl[paren].kind != LParen: inc paren
                let finish = matching(decl, paren)
                if finish < 0: continue
                var segment = paren + 1
                var nesting = 0
                for j in paren + 1 .. finish:
                    let atEnd = j == finish
                    if not atEnd:
                        case decl[j].kind
                        of LParen, LBracket, LBrace: inc nesting
                        of RParen, RBracket, RBrace:
                            if nesting > 0: dec nesting
                        else: discard
                    if atEnd or (decl[j].kind == Comma and nesting == 0):
                        if segment < j and decl[segment].kind == Identifier and
                           decl[segment].value != "self" and
                           not existing.hasKey(decl[segment].value):
                            result.add(%*{"label": decl[segment].value & "=", "kind": 5,
                                         "detail": "Named argument"})
                        segment = j + 1
                break search

proc completionItems(source: string, tokens: seq[Token], uri: string,
                    position: JsonNode): JsonNode =
    result = newJArray()
    let dotted = dottedContext(source, tokens, position)
    if dotted.active:
        for member in membersFor(tokens, dotted.root, dotted.path):
            result.add(%*{"label": member, "kind": 10, "detail": "Member"})
        return
    for item in namedArgumentItems(source, tokens, position): result.add(item)
    if inImportStatement(source, position): addModuleCompletions(result, source, uri)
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
        if params.hasKey("rootUri") and params["rootUri"].kind == JString:
            let root = uriPath(params["rootUri"].getStr)
            if root.len > 0: initialRoots.add(root)
        elif params.hasKey("rootPath") and params["rootPath"].kind == JString:
            let root = params["rootPath"].getStr
            if root.len > 0: initialRoots.add(root)
        if params.hasKey("workspaceFolders") and params["workspaceFolders"].kind == JArray:
            for folder in params["workspaceFolders"]:
                if folder.kind == JObject and folder.hasKey("uri") and
                   folder["uri"].kind == JString:
                    let root = uriPath(folder["uri"].getStr)
                    if root.len > 0: initialRoots.add(root)
        if params.hasKey("initializationOptions") and
           params["initializationOptions"].kind == JObject:
            let options = params["initializationOptions"]
            if options.hasKey("searchPaths") and options["searchPaths"].kind == JArray:
                for entry in options["searchPaths"]:
                    if entry.kind == JString: initialRoots.add(entry.getStr)
            if options.hasKey("root") and options["root"].kind == JString:
                initialRoots.add(options["root"].getStr)
        ensureAnalyzer()
        respond(id, %*{"capabilities": {
            "textDocumentSync": 1,
            "completionProvider": {"resolveProvider": false,
                                   "triggerCharacters": [".", "/"]},
            "signatureHelpProvider": {"triggerCharacters": ["(", ","]},
            "hoverProvider": true,
            "definitionProvider": true,
            "typeDefinitionProvider": true,
            "documentSymbolProvider": true,
            "referencesProvider": true
        }, "serverInfo": {"name": "thmlsp", "version": "0.2.0"}})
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
        syncDocument(uri)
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
            syncDocument(uri)
            publishDiagnostics(uri)
    of "textDocument/didClose":
        let uri = asString(params["textDocument"], "uri")
        documents.del(uri)
        ensureAnalyzer()
        analysis.closeDocument(uri)
        send(%*{"jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
            "params": {"uri": uri, "diagnostics": newJArray()}})
    of "textDocument/completion":
        let uri = asString(params["textDocument"], "uri")
        if not documents.hasKey(uri):
            respond(id, %*{"isIncomplete": false, "items": newJArray()})
        else:
            let source = documents[uri].text
            syncDocument(uri)
            respond(id, completionResponse(source, uri, params["position"]))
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
            syncDocument(uri)
            case methodName
            of "textDocument/signatureHelp":
                respond(id, signatureResponse(uri, params["position"]))
            of "textDocument/hover":
                respond(id, hoverResponse(source, uri, params["position"]))
            of "textDocument/definition", "textDocument/typeDefinition":
                respond(id, definitionResponse(uri, params["position"]))
            of "textDocument/references":
                respond(id, referencesResponse(uri, params["position"], params))
            else:
                respond(id, symbolsResponse(uri))
    else:
        if hasId:
            respondError(id, -32601, "Method not found: " & methodName)

proc parseCommandLine() =
    ## Supports `-I <dir>`, `--search-path <dir>` and `--root <dir>` so the
    ## module search path matches what `thm` would use.
    var index = 0
    let args = commandLineParams()
    while index < args.len:
        let argument = args[index]
        if argument in ["-I", "--search-path", "--root"] and index + 1 < args.len:
            initialRoots.add(args[index + 1])
            index += 2
            continue
        if argument.startsWith("-I") and argument.len > 2:
            initialRoots.add(argument[2 .. ^1])
        elif argument.startsWith("--search-path="):
            initialRoots.add(argument[14 .. ^1])
        elif argument.startsWith("--root="):
            initialRoots.add(argument[7 .. ^1])
        inc index

when isMainModule:
    parseCommandLine()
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
            stderr.writeLine(error.getStackTrace())
            if message.kind == JObject and message.hasKey("id"):
                respondError(message["id"], -32603, "Internal error")
