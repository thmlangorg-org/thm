#!/usr/bin/env python3
"""Small black-box checks for LSP framing, synchronization, and lifecycle."""

import json
import subprocess
import sys


def frame(message):
    body = json.dumps(message, separators=(",", ":")).encode()
    return b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body


def receive(process, request_id):
    while True:
        headers = {}
        while True:
            line = process.stdout.readline()
            if not line:
                raise AssertionError("language server closed stdout unexpectedly")
            if line in (b"\r\n", b"\n"):
                break
            name, value = line.decode("ascii").split(":", 1)
            headers[name.lower()] = value.strip()
        payload = process.stdout.read(int(headers["content-length"]))
        message = json.loads(payload)
        if message.get("id") == request_id:
            return message


def receive_notification(process, method, uri=None):
    while True:
        headers = {}
        while True:
            line = process.stdout.readline()
            if not line:
                raise AssertionError("language server closed stdout unexpectedly")
            if line in (b"\r\n", b"\n"):
                break
            name, value = line.decode("ascii").split(":", 1)
            headers[name.lower()] = value.strip()
        payload = process.stdout.read(int(headers["content-length"]))
        message = json.loads(payload)
        if (message.get("method") == method and
                (uri is None or message.get("params", {}).get("uri") == uri)):
            return message


def send(process, message, fragmented=False):
    data = frame(message)
    if fragmented:
        for boundary in (3, 17, 29):
            process.stdin.write(data[:boundary])
            process.stdin.flush()
            data = data[boundary:]
    process.stdin.write(data)
    process.stdin.flush()


def send_batch(process, messages):
    process.stdin.write(b"".join(frame(message) for message in messages))
    process.stdin.flush()


def request(process, request_id, method, params=None, fragmented=False):
    send(process, {"jsonrpc": "2.0", "id": request_id, "method": method,
                   "params": params or {}}, fragmented)
    response = receive(process, request_id)
    assert "error" not in response, response
    return response.get("result")


def main():
    process = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        initialized = request(process, 1, "initialize", {"capabilities": {}}, True)
        assert initialized["capabilities"]["textDocumentSync"] == 1
        send(process, {"jsonrpc": "2.0", "method": "initialized", "params": {}})
        uri = "file:///protocol.thm"
        send_batch(process, [
            {"jsonrpc": "2.0", "method": "textDocument/didOpen",
             "params": {"textDocument": {"uri": uri, "languageId": "thm",
                 "version": 2, "text": "func hello(name) do { return name }\n"}}},
            {"jsonrpc": "2.0", "id": 2, "method": "textDocument/documentSymbol",
             "params": {"textDocument": {"uri": uri}}},
        ])
        symbols = receive(process, 2)["result"]
        assert [symbol["name"] for symbol in symbols] == ["hello"]

        completions = request(process, 7, "textDocument/completion",
            {"textDocument": {"uri": uri}, "position": {"line": 0, "character": 0}})
        labels = {item["label"] for item in completions["items"]}
        assert {"নির্বাচন", "সুইচ", "ক্ষেত্র", "কেস", "ডিফল্ট",
                "পূর্বনির্ধারিত"} <= labels
        assert "func" in labels
        assert "lambda" not in labels
        assert "ল্যাম্বডা" not in labels

        mixed_uri = "file:///mixed-digits.thm"
        send(process, {"jsonrpc": "2.0", "method": "textDocument/didOpen",
            "params": {"textDocument": {"uri": mixed_uri, "languageId": "thm",
                "version": 1, "text": "value = 1 + ৩\n"}}})
        diagnostics = receive_notification(process,
            "textDocument/publishDiagnostics", mixed_uri)
        assert diagnostics["params"]["diagnostics"]

        # LSP columns count UTF-16 code units. The supplementary-plane emoji
        # before the invalid digit occupies two protocol characters.
        unicode_uri = "file:///utf16.thm"
        unicode_source = 'label = "😀" + 1 + ৩\n'
        send(process, {"jsonrpc": "2.0", "method": "textDocument/didOpen",
            "params": {"textDocument": {"uri": unicode_uri,
                "languageId": "thm", "version": 1, "text": unicode_source}}})
        unicode_diagnostics = receive_notification(process,
            "textDocument/publishDiagnostics", unicode_uri)["params"]["diagnostics"]
        assert unicode_diagnostics
        assert unicode_diagnostics[0]["range"]["start"]["line"] == 0
        assert unicode_diagnostics[0]["range"]["start"]["character"] == 19

        # A valid full-document change clears the published diagnostics.
        send(process, {"jsonrpc": "2.0", "method": "textDocument/didChange",
            "params": {"textDocument": {"uri": mixed_uri, "version": 2},
                "contentChanges": [{"text": "value = 1 + 2\n"}]}})
        cleared = receive_notification(process,
            "textDocument/publishDiagnostics", mixed_uri)
        assert cleared["params"]["diagnostics"] == []

        # A stale version and a ranged change are ignored under Full sync.
        send(process, {"jsonrpc": "2.0", "method": "textDocument/didChange",
            "params": {"textDocument": {"uri": uri, "version": 1},
                "contentChanges": [{"text": ""}]}})
        send(process, {"jsonrpc": "2.0", "method": "textDocument/didChange",
            "params": {"textDocument": {"uri": uri, "version": 3},
                "contentChanges": [{"range": {"start": {"line": 0, "character": 0},
                    "end": {"line": 0, "character": 0}}, "text": ""}]}})
        symbols = request(process, 3, "textDocument/documentSymbol",
                          {"textDocument": {"uri": uri}})
        assert [symbol["name"] for symbol in symbols] == ["hello"]
        send(process, {"jsonrpc": "2.0", "id": 5, "method": "unknown/request"})
        unknown = receive(process, 5)
        assert unknown["error"]["code"] == -32601

        send(process, {"jsonrpc": "2.0", "method": "textDocument/didClose",
            "params": {"textDocument": {"uri": uri}}})
        assert request(process, 4, "shutdown") is None
        send(process, {"jsonrpc": "2.0", "method": "exit"})
        assert process.wait(timeout=5) == 0
    finally:
        if process.poll() is None:
            process.kill()

    malformed = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        malformed.stdin.write(b"Content-Length: 1\r\n\r\n{")
        malformed.stdin.flush()
        result = request(malformed, 6, "initialize", {"capabilities": {}})
        assert "capabilities" in result
        send(malformed, {"jsonrpc": "2.0", "method": "exit"})
        assert malformed.wait(timeout=5) == 0
    finally:
        if malformed.poll() is None:
            malformed.kill()


if __name__ == "__main__":
    main()
