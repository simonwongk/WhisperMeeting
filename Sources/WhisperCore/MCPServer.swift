import Foundation

// F1101 — a Model Context Protocol server over stdio, offering tools only, written against the
// specification rather than an SDK (there is no Swift one this package depends on, and a
// tools-only server is a few hundred lines).
//
// The wire facts are the specification's, revision 2025-11-25, read 2026-12-15 at
// modelcontextprotocol.io/specification/2025-11-25: basic/lifecycle (initialize and version
// negotiation), basic/transports (one message per line, no embedded newlines, stdout holds only
// MCP messages), server/tools (tools/list, tools/call, protocol errors vs. `isError` results),
// basic/utilities/ping, basic/utilities/cancellation. The newer revision 2026-07-28 drops the
// handshake; its clients probe with `server/discover` and fall back to `initialize` on any error,
// so this server answers that method "not found" and serves them through the older handshake.

/// What a tool says it does, as `tools/list` publishes it.
public struct MCPToolDefinition: Sendable, Equatable {
    public var name: String
    public var title: String
    public var description: String
    /// A JSON Schema object (2020-12 by default) for the tool's `arguments`.
    public var inputSchema: JSONValue

    public init(name: String, title: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
    }

    /// Every tool here only reads what it is given and touches nothing outside this Mac, so the
    /// hints are the same for all of them.
    var json: JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": inputSchema,
            "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false],
        ]
    }
}

/// A tool's answer. A failure is still a result — `isError` with an explanation the calling model
/// can read — never a JSON-RPC error, which the specification reserves for malformed calls.
public struct MCPToolResult: Sendable, Equatable {
    public var text: String
    public var structuredContent: [String: JSONValue]?
    public var isError: Bool

    public init(text: String, structuredContent: [String: JSONValue]? = nil, isError: Bool = false) {
        self.text = text
        self.structuredContent = structuredContent
        self.isError = isError
    }

    public static func success(_ text: String, structured: [String: JSONValue]? = nil) -> MCPToolResult {
        MCPToolResult(text: text, structuredContent: structured, isError: false)
    }

    public static func failure(_ text: String) -> MCPToolResult {
        MCPToolResult(text: text, structuredContent: nil, isError: true)
    }

    var json: JSONValue {
        var result: [String: JSONValue] = [
            "content": [["type": "text", "text": .string(text)]],
            "isError": .bool(isError),
        ]
        if let structuredContent { result["structuredContent"] = .object(structuredContent) }
        return .object(result)
    }
}

/// The tools a server offers. `call` is only ever asked for a name in `tools`, with an object of
/// arguments; checking the arguments themselves is the provider's job.
public protocol MCPToolProvider: Sendable {
    var tools: [MCPToolDefinition] { get }
    func call(name: String, arguments: [String: JSONValue]) async -> MCPToolResult
}

public struct MCPServerInfo: Sendable, Equatable {
    public var name: String
    public var title: String
    public var version: String
    public var instructions: String?

    public init(name: String, title: String, version: String, instructions: String?) {
        self.name = name
        self.title = title
        self.version = version
        self.instructions = instructions
    }
}

public actor MCPServer {
    public typealias Send = @Sendable (Data) -> Void

    /// Newest first. Every one of these has `tools/list` and `tools/call` in the shape used here;
    /// fields a version does not know (`title`, `structuredContent`) are ones its clients ignore.
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    public static let latestProtocolVersion = supportedProtocolVersions[0]

    enum ErrorCode {
        static let parseError = -32700
        static let invalidRequest = -32600
        static let methodNotFound = -32601
        static let invalidParams = -32602
        static let internalError = -32603
    }

    /// A request id, which MCP allows to be a string or an integer and never null.
    enum RequestID: Hashable {
        case int(Int)
        case string(String)

        init?(_ value: JSONValue?) {
            switch value {
            case .int(let id)?: self = .int(id)
            case .string(let id)?: self = .string(id)
            default: return nil
            }
        }

        var json: JSONValue {
            switch self {
            case .int(let id): .int(id)
            case .string(let id): .string(id)
            }
        }
    }

    private let info: MCPServerInfo
    private let provider: any MCPToolProvider
    private let send: Send
    private let toolNames: Set<String>
    private var inFlight: [RequestID: Task<Void, Never>] = [:]
    private var cancelled: Set<RequestID> = []

    public init(info: MCPServerInfo, provider: any MCPToolProvider, send: @escaping Send) {
        self.info = info
        self.provider = provider
        self.send = send
        self.toolNames = Set(provider.tools.map(\.name))
    }

    /// Handles one line of input. Requests other than `tools/call` are answered before this
    /// returns; a tool call runs on its own task, so a long transcription does not hold up a ping or
    /// the cancellation that stops it.
    public func receive(_ line: Data) {
        guard let message = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            reply(error: ErrorCode.parseError, "Parse error", id: .null)
            return
        }
        guard case .object(let fields) = message else {
            // A JSON array is a batch, which MCP removed in 2025-06-18.
            reply(error: ErrorCode.invalidRequest, "Invalid request: send one JSON-RPC object per line", id: .null)
            return
        }
        let rawID = fields["id"]
        guard let method = fields["method"]?.stringValue else {
            // A response (it carries `result` or `error`) answers a request this server never sends,
            // and is not answered. Anything else with an id is a request that cannot be served, and a
            // request left unanswered leaves the client waiting on it.
            if let rawID, fields["result"] == nil, fields["error"] == nil {
                reply(error: ErrorCode.invalidRequest, "Invalid request: no method", id: RequestID(rawID)?.json ?? .null)
            }
            return
        }
        let params = fields["params"]
        guard let rawID else {
            handleNotification(method, params: params?.objectValue ?? [:])
            return
        }
        guard fields["jsonrpc"] == "2.0", let id = RequestID(rawID) else {
            reply(error: ErrorCode.invalidRequest, "Invalid request", id: RequestID(rawID)?.json ?? .null)
            return
        }
        handleRequest(method, id: id, params: params)
    }

    /// Cancels every tool still running and waits for them, answering none: the client has gone.
    public func finish() async {
        for id in inFlight.keys { cancelled.insert(id) }
        for task in inFlight.values { task.cancel() }
        await waitUntilIdle()
    }

    /// Waits until no tool call is running.
    public func waitUntilIdle() async {
        while let task = inFlight.values.first {
            await task.value
        }
    }

    private func handleRequest(_ method: String, id: RequestID, params: JSONValue?) {
        switch method {
        case "initialize":
            let requested = params?.objectValue?["protocolVersion"]?.stringValue
            let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.latestProtocolVersion
            var result: [String: JSONValue] = [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": .string(info.name), "title": .string(info.title), "version": .string(info.version)],
            ]
            if let instructions = info.instructions { result["instructions"] = .string(instructions) }
            reply(result: .object(result), id: id)
        case "ping":
            reply(result: [:], id: id)
        case "tools/list":
            // Every tool fits on one page, so there is no `nextCursor`.
            reply(result: ["tools": .array(provider.tools.map(\.json))], id: id)
        case "tools/call":
            startToolCall(id: id, params: params)
        default:
            reply(error: ErrorCode.methodNotFound, "Method not found: \(method)", id: id.json)
        }
    }

    private func handleNotification(_ method: String, params: [String: JSONValue]) {
        switch method {
        case "notifications/cancelled":
            // An unknown or finished id is ignored, as the specification asks.
            guard let id = RequestID(params["requestId"]), let task = inFlight[id] else { return }
            cancelled.insert(id)
            task.cancel()
        default:
            // `notifications/initialized` needs nothing from a tools-only server, and a notification
            // this server does not know is never answered.
            return
        }
    }

    private func startToolCall(id: RequestID, params: JSONValue?) {
        guard inFlight[id] == nil else {
            reply(error: ErrorCode.invalidRequest, "Request id is already in use by a call still running", id: id.json)
            return
        }
        guard let params = params?.objectValue, let name = params["name"]?.stringValue else {
            reply(error: ErrorCode.invalidParams, "Invalid params: tools/call needs a tool name", id: id.json)
            return
        }
        let arguments: [String: JSONValue]
        switch params["arguments"] {
        case nil, .null?: arguments = [:]
        case .object(let object)?: arguments = object
        default:
            reply(error: ErrorCode.invalidParams, "Invalid params: arguments must be an object", id: id.json)
            return
        }
        guard toolNames.contains(name) else {
            reply(error: ErrorCode.invalidParams, "Unknown tool: \(name)", id: id.json)
            return
        }
        let provider = self.provider
        // The task inherits this actor's isolation, so `complete` runs on it; the tool itself is
        // nonisolated and runs off the actor.
        inFlight[id] = Task {
            let result = await provider.call(name: name, arguments: arguments)
            self.complete(id, with: result)
        }
    }

    private func complete(_ id: RequestID, with result: MCPToolResult) {
        inFlight[id] = nil
        // A cancelled request gets no response.
        guard cancelled.remove(id) == nil else { return }
        reply(result: result.json, id: id)
    }

    private func reply(result: JSONValue, id: RequestID) {
        write(["jsonrpc": "2.0", "id": id.json, "result": result])
    }

    private func reply(error code: Int, _ message: String, id: JSONValue) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]])
    }

    private func write(_ message: JSONValue) {
        do {
            send(try message.encodedLine())
        } catch {
            // JSON has no NaN or infinity, and JSONEncoder throws on them rather than writing
            // something. The request is still answered, so the client is not left waiting.
            guard let id = message.objectValue?["id"], message.objectValue?["error"] == nil else { return }
            let fallback: JSONValue = [
                "jsonrpc": "2.0", "id": id,
                "error": ["code": .int(ErrorCode.internalError), "message": "Internal error: the result could not be written as JSON"],
            ]
            if let line = try? fallback.encodedLine() { send(line) }
        }
    }
}

/// The stdio transport: one JSON-RPC message per line in each direction.
public enum MCPStdio {
    /// Feeds each line of `input` to `server` until the input ends, then stops every tool still
    /// running — the client closing stdin is how it ends the session.
    ///
    /// A message ends at a newline byte and nowhere else. Foundation's `AsyncLineSequence` also ends
    /// a line at U+0085, U+2028 and U+2029, which JSON allows unescaped inside a string and which
    /// clients do send that way, so it would cut a request in two and leave it unanswered.
    public static func serve(_ server: MCPServer, input: FileHandle) async {
        var line = Data()
        do {
            for try await byte in input.bytes {
                if byte == UInt8(ascii: "\n") {
                    await deliver(line, to: server)
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
            await deliver(line, to: server)
        } catch {
            // A read error ends the session the same way end-of-input does.
        }
        await server.finish()
    }

    /// One line, without the `\r` of a client that ends lines with `\r\n`; an empty line is skipped.
    private static func deliver(_ line: Data, to server: MCPServer) async {
        var line = line
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        guard !line.isEmpty else { return }
        await server.receive(line)
    }

    /// Writes each message followed by one newline. A write that fails — the client has gone — is
    /// dropped; the read side sees the end of input and ends the session.
    public static func lineWriter(_ handle: FileHandle) -> MCPServer.Send {
        let lock = NSLock()
        return { data in
            lock.withLock {
                try? ThrowingFileHandleIO.write(data + Data([0x0A]), to: handle)
            }
        }
    }
}
