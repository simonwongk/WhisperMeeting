import Foundation

// F1101 — the tools `WhisperMeet --mcp` offers other AI agents: the on-device models, and nothing
// else. Each tool reads only what the agent hands it (a file path, a piece of text); none of them
// reads the WhisperMeet library, and none of them starts a model download — a model that is not on disk
// is refused with a sentence saying how to get it, because a multi-gigabyte download started by an
// agent's tool call is not something the user asked for.

/// What is on disk, as the tools need to know it before they run anything.
public struct LocalModelStatus: Sendable, Equatable {
    public var whisperRuntime: Bool
    public var whisperLargeDownloaded: Bool
    public var whisperTurboDownloaded: Bool
    public var qwenASR: Bool
    /// The on-device language model's runtime with its summary helper (`summarize_local.py`).
    public var summarizer: Bool
    /// The same runtime with its resident helper (`refine_server.py`), which answers questions.
    public var chat: Bool

    public init(
        whisperRuntime: Bool, whisperLargeDownloaded: Bool, whisperTurboDownloaded: Bool,
        qwenASR: Bool, summarizer: Bool, chat: Bool
    ) {
        self.whisperRuntime = whisperRuntime
        self.whisperLargeDownloaded = whisperLargeDownloaded
        self.whisperTurboDownloaded = whisperTurboDownloaded
        self.qwenASR = qwenASR
        self.summarizer = summarizer
        self.chat = chat
    }
}

/// The model calls behind the tools. The app's command builds these from the real runtimes
/// (`MCPCommand`); a test injects its own.
public struct LocalModelEngines: Sendable {
    public var status: @Sendable () -> LocalModelStatus
    public var transcribe: @Sendable (URL, MeetingTranscriptionEngine, WhisperLanguage) async throws -> TranscriptionResult
    /// The text, and the transcript's language code when the caller knows it.
    public var summarize: @Sendable (String, String?) async throws -> MeetingSummary
    public var ask: @Sendable (RefineRequest) async throws -> String
    /// Stops the resident question-answering model, if it is running, and waits until it has.
    public var releaseResident: @Sendable () async -> Void

    public init(
        status: @escaping @Sendable () -> LocalModelStatus,
        transcribe: @escaping @Sendable (URL, MeetingTranscriptionEngine, WhisperLanguage) async throws -> TranscriptionResult,
        summarize: @escaping @Sendable (String, String?) async throws -> MeetingSummary,
        ask: @escaping @Sendable (RefineRequest) async throws -> String,
        releaseResident: @escaping @Sendable () async -> Void
    ) {
        self.status = status
        self.transcribe = transcribe
        self.summarize = summarize
        self.ask = ask
        self.releaseResident = releaseResident
    }
}

/// Runs one model job at a time, first come first served. Two transcriptions, or a transcription
/// beside the resident language model, would share one GPU and its memory and each run slower than
/// the two in turn (F890 measured the dictation recognizer going from 0.3 s to 4–5 s beside one
/// other MLX process).
public actor ModelJobGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer { handOff() }
        try Task.checkCancellation()
        return try await body()
    }

    private func handOff() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// Which question is the latest, so an idle timer that a newer question overtook releases nothing.
actor IdleReleaseState {
    private var generation = 0
    private(set) var outcomes: [Bool] = []

    func touch() -> Int {
        generation &+= 1
        return generation
    }

    func isCurrent(_ mine: Int) -> Bool { mine == generation }

    func record(_ released: Bool) { outcomes.append(released) }
}

public struct LocalModelToolbox: MCPToolProvider {
    public typealias Sleeper = @Sendable (TimeInterval) async throws -> Void

    public static let defaultSystemPrompt = "You are a helpful assistant."
    public static let defaultMaxTokens = 1_024
    public static let maximumMaxTokens = 4_096
    /// How long the question-answering model stays loaded after its last answer (~3.6 GB while it
    /// is, measured for F1094). Long enough that a conversation's next question finds it warm.
    public static let defaultIdleSeconds: TimeInterval = 300

    private let engines: LocalModelEngines
    private let gate: ModelJobGate
    private let idleSeconds: TimeInterval
    private let sleep: Sleeper
    let idleState = IdleReleaseState()

    var idleOutcomes: [Bool] {
        get async { await idleState.outcomes }
    }

    /// `sleep` is for tests; nil sleeps for real.
    public init(
        engines: LocalModelEngines,
        idleSeconds: TimeInterval = LocalModelToolbox.defaultIdleSeconds,
        sleep: Sleeper? = nil
    ) {
        self.engines = engines
        self.gate = ModelJobGate()
        self.idleSeconds = idleSeconds
        self.sleep = sleep ?? { seconds in try await Task.sleep(for: .seconds(seconds)) }
    }

    public var tools: [MCPToolDefinition] { Self.allTools }

    static let allTools: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "transcribe_audio",
            title: "Transcribe audio on this Mac",
            description: """
            Transcribes an audio or video file with WhisperMeet's on-device speech recognition, in the \
            language spoken (never translated). Returns timestamped lines. Runs entirely on this Mac; it \
            can take minutes for a long recording. Engines: whisper-large (default, most accurate), \
            whisper-turbo (faster), qwen3-asr (fast, Apple silicon, if installed).
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path of the audio or video file on this Mac."],
                    "engine": [
                        "type": "string", "enum": ["whisper-large", "whisper-turbo", "qwen3-asr"],
                        "default": "whisper-large", "description": "Which recognizer to use.",
                    ],
                    "language": [
                        "type": "string", "enum": .array(languageNames.map { .string($0.name) }),
                        "default": "auto",
                        "description": "The spoken language as an ISO 639-1 code, or auto to detect it.",
                    ],
                ],
                "required": ["path"],
                "additionalProperties": false,
            ]
        ),
        MCPToolDefinition(
            name: "summarize_text",
            title: "Summarize a transcript on this Mac",
            description: """
            Summarizes a meeting transcript or other text with WhisperMeet's on-device language model: a \
            summary, key points and action items, in the text's own language. Runs entirely on this Mac.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "text": ["type": "string", "description": "The transcript or text to summarize."],
                    "language": [
                        "type": "string",
                        "description": "Optional ISO 639-1 code of the text's language, such as en or zh.",
                    ],
                ],
                "required": ["text"],
                "additionalProperties": false,
            ]
        ),
        MCPToolDefinition(
            name: "ask_local_model",
            title: "Ask the on-device language model",
            description: """
            Sends a prompt to WhisperMeet's on-device language model (Gemma 3 4B) and returns its reply. \
            Runs entirely on this Mac, so it suits private text. A small model: good for rewriting, \
            extracting and short answers, not for hard reasoning.
            """,
            inputSchema: [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "description": "The message to the model."],
                    "system": ["type": "string", "description": "Optional system instructions."],
                    "max_tokens": [
                        "type": "integer", "minimum": 1, "maximum": .int(maximumMaxTokens),
                        "default": .int(defaultMaxTokens), "description": "The longest reply, in tokens.",
                    ],
                ],
                "required": ["prompt"],
                "additionalProperties": false,
            ]
        ),
        MCPToolDefinition(
            name: "local_models_status",
            title: "Which on-device models are installed",
            description: "Says which of WhisperMeet's on-device models are installed and ready to use.",
            inputSchema: ["type": "object", "additionalProperties": false]
        ),
    ]

    private static let engineNames: [(name: String, engine: MeetingTranscriptionEngine, label: String)] = [
        ("whisper-large", .whisperLarge, "Whisper Large"),
        ("whisper-turbo", .whisperTurbo, "Whisper Turbo"),
        ("qwen3-asr", .qwenBalanced, "Qwen3-ASR"),
    ]

    private static let languageNames: [(name: String, language: WhisperLanguage)] =
        [("auto", .automatic)] + WhisperLanguage.allCases.compactMap { language in
            language.isoCode.map { ($0, language) }
        }

    public func call(name: String, arguments: [String: JSONValue]) async -> MCPToolResult {
        do {
            switch name {
            case "transcribe_audio": return try await transcribe(arguments)
            case "summarize_text": return try await summarize(arguments)
            case "ask_local_model": return try await ask(arguments)
            case "local_models_status": return try status(arguments)
            default: return .failure("Unknown tool: \(name)")
            }
        } catch let refusal as Refusal {
            return .failure(refusal.message)
        } catch {
            return .failure(ErrorPresentation.readable(error))
        }
    }

    // MARK: - Tools

    private func transcribe(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        try Self.allowOnly(["path", "engine", "language"], in: arguments)
        let url = try Self.audioFile(arguments["path"])
        let engineName = try Self.optionalString("engine", arguments) ?? "whisper-large"
        guard let choice = Self.engineNames.first(where: { $0.name == engineName }) else {
            throw Refusal("engine must be one of \(Self.engineNames.map(\.name).joined(separator: ", ")).")
        }
        let languageName = try Self.optionalString("language", arguments) ?? "auto"
        guard let language = Self.languageNames.first(where: { $0.name == languageName })?.language else {
            throw Refusal("language must be one of \(Self.languageNames.map(\.name).joined(separator: ", ")).")
        }
        try Self.requireInstalled(choice.engine, engines.status())

        let result = try await gate.run {
            _ = await idleState.touch()
            await engines.releaseResident()
            return try await engines.transcribe(url, choice.engine, language)
        }
        return Self.formatTranscription(result, engineName: choice.name, engineLabel: choice.label)
    }

    private func summarize(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        try Self.allowOnly(["text", "language"], in: arguments)
        let text = try Self.requiredText("text", arguments)
        let language = try Self.optionalString("language", arguments)
        guard engines.status().summarizer else { throw Refusal(Self.languageModelMissing) }
        let summary = try await gate.run {
            _ = await idleState.touch()
            await engines.releaseResident()
            return try await engines.summarize(text, language)
        }
        var sections = ["Summary:\n\(summary.summary)"]
        if !summary.keyPoints.isEmpty {
            sections.append("Key points:\n" + summary.keyPoints.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !summary.actionItems.isEmpty {
            sections.append("Action items:\n" + summary.actionItems.map { "- \($0.text)" }.joined(separator: "\n"))
        }
        return .success(sections.joined(separator: "\n\n"), structured: [
            "summary": .string(summary.summary),
            "keyPoints": .array(summary.keyPoints.map { .string($0) }),
            "actionItems": .array(summary.actionItems.map { .string($0.text) }),
        ])
    }

    private func ask(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        try Self.allowOnly(["prompt", "system", "max_tokens"], in: arguments)
        let prompt = try Self.requiredText("prompt", arguments)
        let system = try Self.optionalString("system", arguments).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.defaultSystemPrompt
        let maxTokens = try Self.tokenLimit(arguments["max_tokens"])
        guard engines.status().chat else { throw Refusal(Self.languageModelMissing) }
        let request = RefineRequest(text: prompt, systemPrompt: system, maxTokens: maxTokens)
        let reply = try await gate.run {
            do {
                let reply = try await engines.ask(request)
                scheduleIdleRelease(after: await idleState.touch())
                return reply
            } catch {
                scheduleIdleRelease(after: await idleState.touch())
                throw error
            }
        }
        return .success(reply)
    }

    private func status(_ arguments: [String: JSONValue]) throws -> MCPToolResult {
        try Self.allowOnly([], in: arguments)
        let status = engines.status()
        func whisper(_ downloaded: Bool) -> String {
            !status.whisperRuntime ? "not installed" : downloaded ? "ready" : "not downloaded"
        }
        let lines = [
            "Whisper Large: \(whisper(status.whisperLargeDownloaded))",
            "Whisper Turbo: \(whisper(status.whisperTurboDownloaded))",
            "Qwen3-ASR: \(status.qwenASR ? "ready" : "not installed")",
            "On-device language model, summaries: \(status.summarizer ? "ready" : "not installed")",
            "On-device language model, questions: \(status.chat ? "ready" : "not installed")",
        ]
        return .success(lines.joined(separator: "\n"), structured: [
            "whisperLarge": .bool(status.whisperRuntime && status.whisperLargeDownloaded),
            "whisperTurbo": .bool(status.whisperRuntime && status.whisperTurboDownloaded),
            "qwenASR": .bool(status.qwenASR),
            "summarizer": .bool(status.summarizer),
            "chat": .bool(status.chat),
        ])
    }

    /// After `idleSeconds` with no newer question, the resident model is stopped — inside the gate,
    /// so it can never stop a model a running job is using.
    private func scheduleIdleRelease(after generation: Int) {
        let (sleep, idleSeconds, gate, idleState, engines) = (self.sleep, self.idleSeconds, self.gate, self.idleState, self.engines)
        Task {
            do { try await sleep(idleSeconds) } catch { return }
            _ = try? await gate.run {
                let current = await idleState.isCurrent(generation)
                if current { await engines.releaseResident() }
                await idleState.record(current)
            }
        }
    }

    // MARK: - Arguments

    /// A problem with the call itself, said to the calling model.
    struct Refusal: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let languageModelMissing = """
    WhisperMeet's on-device model is not installed. Install it in WhisperMeet under Settings → \
    Summaries (Install Local Model); this server does not download models.
    """

    private static func allowOnly(_ names: Set<String>, in arguments: [String: JSONValue]) throws {
        let unknown = arguments.keys.filter { !names.contains($0) }.sorted()
        guard unknown.isEmpty else {
            let allowed = names.isEmpty ? "This tool takes no arguments." : "It takes: \(names.sorted().joined(separator: ", "))."
            throw Refusal("Unknown argument \(unknown.joined(separator: ", ")). \(allowed)")
        }
    }

    private static func optionalString(_ name: String, _ arguments: [String: JSONValue]) throws -> String? {
        switch arguments[name] {
        case nil, .null?: return nil
        case .string(let value)?: return value.trimmingCharacters(in: .whitespacesAndNewlines)
        default: throw Refusal("\(name) must be a string.")
        }
    }

    private static func requiredText(_ name: String, _ arguments: [String: JSONValue]) throws -> String {
        guard let text = try optionalString(name, arguments), !text.isEmpty else {
            throw Refusal("\(name) is required and must not be empty.")
        }
        return text
    }

    private static func tokenLimit(_ value: JSONValue?) throws -> Int {
        let limit: Int
        switch value {
        case nil, .null?: return defaultMaxTokens
        case .int(let int)?: limit = int
        // A client may send a whole number as a double; a fraction is a mistake.
        case .double(let double)? where double.rounded() == double && abs(double) <= Double(maximumMaxTokens) + 1:
            limit = Int(saturating: double)
        default: throw Refusal("max_tokens must be a whole number from 1 to \(maximumMaxTokens).")
        }
        guard (1...maximumMaxTokens).contains(limit) else {
            throw Refusal("max_tokens must be a whole number from 1 to \(maximumMaxTokens).")
        }
        return limit
    }

    private static func audioFile(_ value: JSONValue?) throws -> URL {
        guard case .string(let raw)? = value, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Refusal("path is required: the absolute path of an audio or video file on this Mac.")
        }
        let path = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else {
            throw Refusal("path must be absolute (start with / or ~/), not \(raw).")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            throw Refusal("No file at \(path).")
        }
        guard !isDirectory.boolValue else {
            throw Refusal("\(path) is a folder; give the path of one audio or video file.")
        }
        // A FIFO or a device passes both checks above. Reading one would block or read nothing
        // useful, while holding the one-job gate, so only a regular file (or a link to one) is taken.
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let type = (try? FileManager.default.attributesOfItem(atPath: resolved.path))?[.type] as? FileAttributeType
        guard type == .typeRegular else {
            throw Refusal("\(path) is not a regular file; give the path of one audio or video file.")
        }
        guard FileManager.default.isReadableFile(atPath: resolved.path) else {
            throw Refusal("\(path) cannot be read.")
        }
        return resolved
    }

    private static func requireInstalled(_ engine: MeetingTranscriptionEngine, _ status: LocalModelStatus) throws {
        switch engine {
        case .qwenBalanced:
            guard status.qwenASR else {
                throw Refusal("""
                Qwen3-ASR is not installed. Install it in WhisperMeet under Settings → Local recognition \
                (Install Qwen3-ASR), or use whisper-large.
                """)
            }
        case .whisperLarge, .whisperTurbo:
            guard status.whisperRuntime else {
                throw Refusal("""
                Whisper is not installed. Install it in WhisperMeet under Settings → Local recognition \
                (Install Local Whisper).
                """)
            }
            let downloaded = engine == .whisperLarge ? status.whisperLargeDownloaded : status.whisperTurboDownloaded
            guard downloaded else {
                let label = engine == .whisperLarge ? "Whisper Large" : "Whisper Turbo"
                throw Refusal("""
                \(label) has not been downloaded yet. Transcribe one recording with it in WhisperMeet \
                first; this server does not download models.
                """)
            }
        }
    }

    // MARK: - Results

    private static func formatTranscription(_ result: TranscriptionResult, engineName: String, engineLabel: String) -> MCPToolResult {
        var header = ["Engine: \(engineLabel)"]
        if let language = result.languageCode { header.append("Language: \(language)") }
        if let duration = result.audioDuration, duration.isFinite, duration > 0 {
            header.append("Duration: \(TranscriptFormatter.clock(duration))")
        }
        var text = header.joined(separator: " · ")
        if let warning = result.alignmentWarning { text += "\nNote: \(warning)" }
        let timed = TranscriptFormatter.timestamped(result.segments)
        text += "\n\n" + (timed.isEmpty ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : timed)

        // The transcript goes out once, in the text above. A client caps a tool's output (Claude
        // Code at 25,000 tokens by default), so the structured content only describes it.
        let duration: JSONValue = result.audioDuration.flatMap { $0.isFinite ? .double($0) : nil } ?? .null
        let segmentCount = result.segments.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        return .success(text, structured: [
            "engine": .string(engineName),
            "language": result.languageCode.map(JSONValue.string) ?? .null,
            "durationSeconds": duration,
            "segmentCount": .int(segmentCount),
            "warning": result.alignmentWarning.map(JSONValue.string) ?? .null,
        ])
    }
}
