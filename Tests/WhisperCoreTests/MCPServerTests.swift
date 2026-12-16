import Foundation
import Testing
@testable import WhisperCore

// F1101 — the MCP protocol layer of `WhisperMeet --mcp`, driven with an injected tool provider so
// no model is involved. The wire facts asserted here are the MCP specification's, revision
// 2025-11-25 (modelcontextprotocol.io/specification/2025-11-25: basic/lifecycle, basic/transports,
// server/tools, basic/utilities/ping, basic/utilities/cancellation), fetched 2026-12-15.

/// Collects every line the server writes, in order.
private final class LineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []

    var send: MCPServer.Send { { data in self.lock.withLock { self.lines.append(data) } } }

    var raw: [Data] { lock.withLock { lines } }

    var messages: [JSONValue] {
        raw.map { try! JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    func response(id: JSONValue) -> [String: JSONValue]? {
        messages.compactMap(\.objectValue).first { $0["id"] == id }
    }
}

/// A provider whose tools answer from a table, and one tool that waits until it is cancelled.
private final class StubProvider: MCPToolProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(String, [String: JSONValue])] = []
    private var sawCancellation = false

    let tools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "echo", title: "Echo", description: "Says it back.",
            inputSchema: ["type": "object", "properties": ["text": ["type": "string"]], "additionalProperties": false]
        ),
        MCPToolDefinition(
            name: "wait", title: "Wait", description: "Waits until cancelled.",
            inputSchema: ["type": "object", "additionalProperties": false]
        ),
        MCPToolDefinition(
            name: "fail", title: "Fail", description: "Always fails.",
            inputSchema: ["type": "object", "additionalProperties": false]
        ),
    ]

    var recordedCalls: [(String, [String: JSONValue])] { lock.withLock { calls } }
    var observedCancellation: Bool { lock.withLock { sawCancellation } }

    func call(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        lock.withLock { calls.append((name, arguments)) }
        switch name {
        case "echo":
            let text = arguments["text"]?.stringValue ?? ""
            return .success(text, structured: ["echoed": .string(text)])
        case "wait":
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            lock.withLock { sawCancellation = true }
            return .success("cancelled late")
        default:
            return .failure("It went wrong.")
        }
    }
}

private func makeServer(_ recorder: LineRecorder, provider: StubProvider = StubProvider()) -> MCPServer {
    MCPServer(
        info: MCPServerInfo(name: "whispermeet", title: "WhisperMeet", version: "9.9", instructions: "Local only."),
        provider: provider,
        send: recorder.send
    )
}

private func line(_ value: JSONValue) -> Data {
    try! value.encodedLine()
}



@Test("initialize answers with the client's version when it is one the server speaks (F1101)")
func mcpInitializeEchoesASupportedVersion() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line([
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]],
    ]))
    let response = try #require(recorder.response(id: 1))
    #expect(response["jsonrpc"] == "2.0")
    let result = try #require(response["result"]?.objectValue)
    #expect(result["protocolVersion"] == "2025-06-18")
    let capabilities: JSONValue = ["tools": ["listChanged": false]]
    let serverInfo: JSONValue = ["name": "whispermeet", "title": "WhisperMeet", "version": "9.9"]
    #expect(result["capabilities"] == capabilities)
    #expect(result["serverInfo"] == serverInfo)
    #expect(result["instructions"] == "Local only.")
}

@Test("initialize answers with the latest version it speaks when the client asks for an unknown one (F1101)")
func mcpInitializeOffersLatestForUnknownVersion() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": "a", "method": "initialize", "params": ["protocolVersion": "1900-01-01"]]))
    let result = try #require(recorder.response(id: "a")?["result"]?.objectValue)
    #expect(result["protocolVersion"] == .string(MCPServer.latestProtocolVersion))
    #expect(MCPServer.latestProtocolVersion == "2025-11-25")
    #expect(MCPServer.supportedProtocolVersions.first == MCPServer.latestProtocolVersion)
}

@Test("ping answers an empty result with the request's own id (F1101)")
func mcpPingAnswersEmptyResult() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": "p-1", "method": "ping"]))
    let empty: JSONValue = [:]
    #expect(recorder.response(id: "p-1")?["result"] == empty)
}

@Test("tools/list publishes every tool in the provider's order, read-only and closed-world (F1101)")
func mcpToolsListPublishesTools() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]]))
    let result = try #require(recorder.response(id: 2)?["result"]?.objectValue)
    guard case .array(let tools)? = result["tools"] else {
        Issue.record("no tools array")
        return
    }
    #expect(tools.compactMap { $0.objectValue?["name"]?.stringValue } == ["echo", "wait", "fail"])
    let echo = try #require(tools.first?.objectValue)
    #expect(echo["title"] == "Echo")
    #expect(echo["description"] == "Says it back.")
    #expect(echo["inputSchema"]?.objectValue?["type"] == "object")
    let annotations: JSONValue = ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]
    #expect(echo["annotations"] == annotations)
    #expect(result["nextCursor"] == nil)
}

@Test("tools/call returns the tool's text and structured content, and keeps an integer id an integer (F1101)")
func mcpToolsCallReturnsContent() async throws {
    let recorder = LineRecorder()
    let provider = StubProvider()
    let server = makeServer(recorder, provider: provider)
    await server.receive(line([
        "jsonrpc": "2.0", "id": 7, "method": "tools/call",
        "params": ["name": "echo", "arguments": ["text": "line one\nline two"]],
    ]))
    await server.waitUntilIdle()
    let result = try #require(recorder.response(id: 7)?["result"]?.objectValue)
    let content: JSONValue = [["type": "text", "text": "line one\nline two"]]
    let structured: JSONValue = ["echoed": "line one\nline two"]
    #expect(result["content"] == content)
    #expect(result["isError"] == false)
    #expect(result["structuredContent"] == structured)
    #expect(provider.recordedCalls.first?.0 == "echo")
    // The id goes back exactly as it came: `7`, not `7.0` or `"7"`.
    let text = try #require(recorder.raw.last.flatMap { String(data: $0, encoding: .utf8) })
    #expect(text.contains("\"id\":7"))
}

@Test("A tool that fails answers a result with isError, not a JSON-RPC error (F1101)")
func mcpToolFailureIsAResult() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "fail"]]))
    await server.waitUntilIdle()
    let response = try #require(recorder.response(id: 3))
    #expect(response["error"] == nil)
    let result = try #require(response["result"]?.objectValue)
    #expect(result["isError"] == true)
    let content: JSONValue = [["type": "text", "text": "It went wrong."]]
    #expect(result["content"] == content)
    #expect(result["structuredContent"] == nil)
}

@Test("An unknown tool, a missing name or non-object arguments are invalid params (F1101)")
func mcpToolsCallRejectsMalformedCalls() async throws {
    let recorder = LineRecorder()
    let provider = StubProvider()
    let server = makeServer(recorder, provider: provider)
    await server.receive(line(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "nope"]]))
    await server.receive(line(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["arguments": [:]]]))
    await server.receive(line(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "echo", "arguments": "x"]]))
    await server.waitUntilIdle()
    for id in [1, 2, 3] {
        let error = try #require(recorder.response(id: .int(id))?["error"]?.objectValue)
        #expect(error["code"] == -32602)
    }
    #expect(recorder.response(id: 1)?["error"]?.objectValue?["message"] == "Unknown tool: nope")
    #expect(provider.recordedCalls.isEmpty)
}

@Test("An unknown method is method-not-found; notifications and client responses get no reply (F1101)")
func mcpUnknownMethodsAndNotifications() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": 9, "method": "resources/list"]))
    await server.receive(line(["jsonrpc": "2.0", "method": "notifications/initialized"]))
    await server.receive(line(["jsonrpc": "2.0", "method": "notifications/something-new", "params": [:]]))
    await server.receive(line(["jsonrpc": "2.0", "id": 99, "result": [:]]))
    await server.waitUntilIdle()
    #expect(recorder.messages.count == 1)
    #expect(recorder.response(id: 9)?["error"]?.objectValue?["code"] == -32601)
}

@Test("Unreadable JSON is a parse error and a batch array is an invalid request, both with a null id (F1101)")
func mcpParseErrorsAndBatches() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(Data("{not json".utf8))
    await server.receive(line([["jsonrpc": "2.0", "id": 1, "method": "ping"]]))
    await server.receive(line(["jsonrpc": "1.0", "id": 2, "method": "ping"]))
    let messages = recorder.messages.compactMap(\.objectValue)
    #expect(messages.count == 3)
    #expect(messages[0]["id"] == .null)
    #expect(messages[0]["error"]?.objectValue?["code"] == -32700)
    #expect(messages[1]["id"] == .null)
    #expect(messages[1]["error"]?.objectValue?["code"] == -32600)
    #expect(messages[2]["id"] == 2)
    #expect(messages[2]["error"]?.objectValue?["code"] == -32600)
}

@Test("A request id still in flight cannot be reused (F1101)")
func mcpRejectsAnIdAlreadyInFlight() async throws {
    let recorder = LineRecorder()
    let provider = StubProvider()
    let server = makeServer(recorder, provider: provider)
    await server.receive(line(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "wait"]]))
    try await pollUntil("the tool to start") { provider.recordedCalls.count == 1 }
    await server.receive(line(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "echo"]]))
    #expect(recorder.response(id: 5)?["error"]?.objectValue?["code"] == -32600)
    #expect(provider.recordedCalls.count == 1)
    await server.finish()
}

@Test("notifications/cancelled stops the tool and no response is sent for it (F1101)")
func mcpCancellationStopsTheToolSilently() async throws {
    let recorder = LineRecorder()
    let provider = StubProvider()
    let server = makeServer(recorder, provider: provider)
    await server.receive(line(["jsonrpc": "2.0", "id": "slow", "method": "tools/call", "params": ["name": "wait"]]))
    try await pollUntil("the tool to start") { provider.recordedCalls.count == 1 }
    await server.receive(line([
        "jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": "slow", "reason": "user"],
    ]))
    // Requires the precondition rather than asserting past it: the tool must have seen the cancel.
    try await pollUntil("the tool to see the cancel") { provider.observedCancellation }
    await server.waitUntilIdle()
    #expect(recorder.response(id: "slow") == nil)
    // The server is still serving afterwards.
    await server.receive(line(["jsonrpc": "2.0", "id": "after", "method": "ping"]))
    let empty: JSONValue = [:]
    #expect(recorder.response(id: "after")?["result"] == empty)
}

@Test("Every line written is one JSON message with no raw newline in it (F1101)")
func mcpLinesHoldNoRawNewline() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "echo", "arguments": ["text": "a\nb\r\nc"]]]))
    await server.waitUntilIdle()
    let data = try #require(recorder.raw.first)
    #expect(!data.contains(UInt8(ascii: "\n")))
    #expect(!data.contains(UInt8(ascii: "\r")))
}

@Test("Serving stdio reads one message per line, and end of input cancels a tool still running (F1101)")
func mcpStdioServesUntilEndOfInput() async throws {
    let recorder = LineRecorder()
    let provider = StubProvider()
    let server = makeServer(recorder, provider: provider)
    let pipe = Pipe()
    let serving = Task { await MCPStdio.serve(server, input: pipe.fileHandleForReading) }
    let input = [
        line(["jsonrpc": "2.0", "id": 1, "method": "ping"]),
        line(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "wait"]]),
    ]
    for message in input {
        pipe.fileHandleForWriting.write(message + Data("\n".utf8))
    }
    try await pollUntil("the tool to start") { provider.recordedCalls.count == 1 }
    try pipe.fileHandleForWriting.close()
    await serving.value
    #expect(provider.observedCancellation)
    let empty: JSONValue = [:]
    #expect(recorder.response(id: 1)?["result"] == empty)
    #expect(recorder.response(id: 2) == nil)
}

@Test("The stdio writer ends each message with exactly one newline (F1101)")
func mcpStdioWriterFramesLines() throws {
    let pipe = Pipe()
    let send = MCPStdio.lineWriter(pipe.fileHandleForWriting)
    send(Data("{\"a\":1}".utf8))
    send(Data("{\"b\":2}".utf8))
    try pipe.fileHandleForWriting.close()
    let written = pipe.fileHandleForReading.readDataToEndOfFile()
    #expect(String(data: written, encoding: .utf8) == "{\"a\":1}\n{\"b\":2}\n")
}

@Test("JSONValue survives a round trip through its own coding, case by case (F1101, F544)")
func jsonValueRoundTripsEveryCase() throws {
    // F544 asks every Sources file that hand-writes `init(from:)`/`encode(to:)` for a wire check.
    // JSONValue is not persisted; it is MCP's wire value, so the check is that what the server
    // writes is what it would read back.
    let value: JSONValue = .object([
        "null": .null, "true": .bool(true), "false": .bool(false),
        "int": .int(-42), "big": .int(Int.max), "double": .double(2.5),
        "string": .string("你好 \"quoted\" / slash\nnewline"),
        "array": .array([.int(1), .string("two"), .array([])]),
        "object": .object(["nested": .object([:])]),
    ])
    let data = try JSONEncoder().encode(value)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
    #expect(decoded == value)

    // The one lossy direction, pinned so nobody relies on it by accident: a whole-number double is
    // written as `2`, which reads back as an int. `max_tokens` accepts a whole double for this reason.
    let whole = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(JSONValue.double(2)))
    #expect(whole == .int(2))
}

@Test("A message ends only at a newline byte, never at a Unicode line separator inside a string (F1101)")
func mcpStdioSplitsOnlyAtNewline() async throws {
    // JSON lets U+2028, U+2029 and U+0085 stand unescaped inside a string, and Node's JSON.stringify
    // and pydantic write them that way, so text pasted from a web page or PDF arrives like this. MCP's
    // stdio framing ends a message at `\n` alone; a client may also send `\r\n`.
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    let pipe = Pipe()
    let serving = Task { await MCPStdio.serve(server, input: pipe.fileHandleForReading) }
    let text = "one\u{2028}two\u{2029}three\u{85}four"
    let request = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo","arguments":{"text":""#
        + text + #""}}}"#
    pipe.fileHandleForWriting.write(Data((request + "\n").utf8))
    pipe.fileHandleForWriting.write(Data(#"{"jsonrpc":"2.0","id":8,"method":"ping"}"#.utf8 + Data("\r\n".utf8)))
    try await pollUntil("both requests to be answered") { recorder.response(id: 7) != nil && recorder.response(id: 8) != nil }
    try pipe.fileHandleForWriting.close()
    await serving.value
    let expected: JSONValue = ["echoed": .string(text)]
    #expect(recorder.response(id: 7)?["result"]?.objectValue?["structuredContent"] == expected)
    let empty: JSONValue = [:]
    #expect(recorder.response(id: 8)?["result"] == empty)
    #expect(recorder.messages.count == 2, "a message was split: \(recorder.messages)")
}

@Test("A request with an id but no usable method is answered invalid-request; a client's response is not (F1101)")
func mcpAnswersRequestsWithoutAMethod() async throws {
    let recorder = LineRecorder()
    let server = makeServer(recorder)
    await server.receive(line(["jsonrpc": "2.0", "id": 1]))
    await server.receive(line(["jsonrpc": "2.0", "id": 2, "method": 5]))
    await server.receive(line(["jsonrpc": "2.0", "id": 3, "result": [:]]))
    await server.receive(line(["jsonrpc": "2.0", "id": 4, "error": ["code": -1, "message": "no"]]))
    #expect(recorder.response(id: 1)?["error"]?.objectValue?["code"] == -32600)
    #expect(recorder.response(id: 2)?["error"]?.objectValue?["code"] == -32600)
    #expect(recorder.messages.count == 2)
}

/// A provider with one tool whose structured content JSON cannot carry.
private struct NonFiniteProvider: MCPToolProvider {
    let tools = [MCPToolDefinition(name: "nan", title: "NaN", description: "Not a number.", inputSchema: ["type": "object"])]
    func call(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        .success("x", structured: ["value": .double(.nan)])
    }
}

@Test("A result that cannot be written as JSON is answered with an internal error, not silence (F1101)")
func mcpAnswersAnUnencodableResult() async throws {
    let recorder = LineRecorder()
    let server = MCPServer(
        info: MCPServerInfo(name: "whispermeet", title: "WhisperMeet", version: "9.9", instructions: nil),
        provider: NonFiniteProvider(), send: recorder.send
    )
    await server.receive(line(["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "nan"]]))
    await server.waitUntilIdle()
    #expect(recorder.response(id: 9)?["error"]?.objectValue?["code"] == -32603)
}
