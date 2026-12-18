#
# Language Server Protocol implementation for Thm.
#

import std/[json, options, strutils, tables, unicode, os]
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

proc toLspRange(source: string, line, column, endLine, endColumn: int): JsonNode =
    ## The analyzer reports 1-based byte columns; LSP counts UTF-16 units.
    let startLine = max(line - 1, 0)
    let finishLine = max(endLine - 1, startLine)
    %*{"start": {"line": startLine,
                 "character": byteColumnToUtf16(source, startLine, column)},
       "end": {"line": finishLine,
               "character": byteColumnToUtf16(source, finishLine, endColumn)}}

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
        hover["range"] = toLspRange(source, found.startLine + 1, found.startColumn + 1,
                                    found.endLine + 1, found.endColumn + 1)
    hover

proc locationArray(items: seq[tuple[uri: string, line, column, endLine, endColumn: int]]):
        JsonNode =
    result = newJArray()
    for location in items:
        var source = ""
        if location.uri in documents:
            source = documents[location.uri].text
        result.add(%*{"uri": location.uri,
            "range": toLspRange(source, location.line + 1, location.column + 1,
                                location.endLine + 1, location.endColumn + 1)})

proc definitionResponse(uri: string, position: JsonNode): JsonNode =
    let source = documents[uri].text
    let (line, column) = analyzerPosition(source, position)
    let found = definitionQuery(analysis, uri, line - 1, column - 1)
    if found.isNone: return newJNull()
    let location = found.get
    %*{"uri": location.uri,
       "range": toLspRange(source, location.line + 1, location.column + 1,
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
    var source = ""
    if uri in documents:
        source = documents[uri].text
    proc convert(symbol: DocumentSymbolInfo): JsonNode =
        var node = %*{"name": symbol.name, "kind": symbol.kind,
            "range": toLspRange(source,
                                symbol.line + 1, symbol.column + 1,
                                symbol.endLine + 1, symbol.endColumn + 1),
            "selectionRange": toLspRange(source,
                                         symbol.line + 1, symbol.column + 1,
                                         symbol.endLine + 1, symbol.endColumn + 1)}
        if symbol.children.len > 0:
            var children = newJArray()
            for child in symbol.children: children.add(convert(child))
            node["children"] = children
        node
    for symbol in documentSymbolsQuery(analysis, uri):
        result.add(convert(symbol))

proc tokenizeSource(source, uri: string): seq[Token] =
    var lexer = newLexer(source, uri)
    lexer.tokenize()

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
