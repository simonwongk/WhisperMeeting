import Foundation
import Testing
@testable import WhisperCore

// F1101 — the four tools `WhisperMeet --mcp` offers, with injected engines: argument checks, the
// not-installed refusals (no model is ever downloaded for an agent), result formatting, one job at
// a time, and the warm chat model released when idle or before a heavier job.

/// Records what the toolbox asked of each engine.
private final class EngineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private var running = 0
    private var maxRunning = 0

    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
    var peakConcurrency: Int { lock.withLock { maxRunning } }

    func enter() { lock.withLock { running += 1; maxRunning = max(maxRunning, running) } }
    func leave() { lock.withLock { running -= 1 } }
}

private struct EngineFailure: LocalizedError {
    var errorDescription: String? { "The helper stopped." }
}

private let allInstalled = LocalModelStatus(
    whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true,
    qwenASR: true, summarizer: true, chat: true, downloader: true, ffmpeg: true
)

private func makeEngines(
    _ log: EngineLog,
    status: LocalModelStatus = allInstalled,
    transcription: TranscriptionResult? = nil,
    failing: Bool = false,
    holdNanoseconds: UInt64 = 0
) -> LocalModelEngines {
    LocalModelEngines(
        status: { status },
        transcribe: { url, engine, language in
            log.enter()
            defer { log.leave() }
            log.add("transcribe \(url.lastPathComponent) \(engine.rawValue) \(language.rawValue)")
            if holdNanoseconds > 0 { try? await Task.sleep(nanoseconds: holdNanoseconds) }
            if failing { throw EngineFailure() }
            return transcription ?? TranscriptionResult(
                id: "t", text: "Hello there. General Kenobi.", languageCode: "en", audioDuration: 65.4,
                confidence: nil,
                segments: [
                    TranscriptSegment(speaker: nil, start: 0, end: 2.5, text: " Hello there."),
                    TranscriptSegment(speaker: nil, start: 61.2, end: 65.4, text: "General Kenobi."),
                ],
                alignmentWarning: nil
            )
        },
        summarize: { text, language in
            log.enter()
            defer { log.leave() }
            log.add("summarize \(text) \(language ?? "nil")")
            if holdNanoseconds > 0 { try? await Task.sleep(nanoseconds: holdNanoseconds) }
            if failing { throw EngineFailure() }
            return MeetingSummary(
                summary: "They met.", keyPoints: ["Budget is fine", "Ship Friday"],
                actionItems: [ActionItem(text: "Ana sends the deck")]
            )
        },
        ask: { request in
            log.enter()
            defer { log.leave() }
            log.add("ask \(request.systemPrompt) | \(request.text) | \(request.maxTokens)")
            if holdNanoseconds > 0 { try? await Task.sleep(nanoseconds: holdNanoseconds) }
            if failing { throw EngineFailure() }
            return "Forty-two."
        },
        download: { url, folder, kind in
            log.add("download \(url) \(folder.path) \(kind.rawValue)")
            if failing { throw EngineFailure() }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let saved = folder.appendingPathComponent("Me at the zoo [jNQXAC9IVRw].\(kind == .audio ? "m4a" : "mp4")")
            try Data(repeating: 7, count: 742_369).write(to: saved)
            return SavedMedia(path: saved, title: "Me at the zoo", durationSeconds: 19)
        },
        releaseResident: { log.add("release") }
    )
}

private func audioFile() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("LocalModelToolboxTests-\(UUID().uuidString).wav")
    try Data([0, 1, 2, 3]).write(to: url)
    return url
}

/// A sleeper the test fires by hand, in the order the sleeps began.
private actor ManualTimers {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var count: Int { waiting.count }

    func sleep() async {
        await withCheckedContinuation { waiting.append($0) }
    }

    func fire(_ index: Int) {
        waiting[index].resume()
    }
}

private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<5_000 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return await condition()
}

// MARK: - The published tools

@Test("The toolbox publishes its five tools with closed object schemas (F1101, F1108)")
func toolboxPublishesItsTools() {
    let toolbox = LocalModelToolbox(engines: makeEngines(EngineLog()))
    #expect(toolbox.tools.map(\.name) == [
        "transcribe_audio", "summarize_text", "ask_local_model", "download_media", "local_models_status",
    ])
    for tool in toolbox.tools {
        let schema = tool.inputSchema.objectValue
        #expect(schema?["type"] == "object")
        #expect(schema?["additionalProperties"] == false)
        #expect(!tool.description.isEmpty)
    }
    let requiredPath: JSONValue = ["path"]
    let requiredText: JSONValue = ["text"]
    let requiredPrompt: JSONValue = ["prompt"]
    #expect(toolbox.tools[0].inputSchema.objectValue?["required"] == requiredPath)
    #expect(toolbox.tools[1].inputSchema.objectValue?["required"] == requiredText)
    #expect(toolbox.tools[2].inputSchema.objectValue?["required"] == requiredPrompt)
    let requiredURL: JSONValue = ["url"]
    #expect(toolbox.tools[3].inputSchema.objectValue?["required"] == requiredURL)
}

// MARK: - transcribe_audio

@Test("transcribe_audio defaults to Whisper Large with the language detected (F1101)")
func transcribeDefaultsToWhisperLargeAuto() async throws {
    let log = EngineLog()
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let result = await LocalModelToolbox(engines: makeEngines(log)).call(
        name: "transcribe_audio", arguments: ["path": .string(audio.path)])
    #expect(!result.isError)
    #expect(log.all == ["release", "transcribe \(audio.lastPathComponent) large automatic"])
}

@Test("transcribe_audio maps the engine and language names it publishes (F1101)")
func transcribeMapsEngineAndLanguage() async throws {
    let log = EngineLog()
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let toolbox = LocalModelToolbox(engines: makeEngines(log))
    _ = await toolbox.call(name: "transcribe_audio", arguments: ["path": .string(audio.path), "engine": "qwen3-asr", "language": "zh"])
    _ = await toolbox.call(name: "transcribe_audio", arguments: ["path": .string(audio.path), "engine": "whisper-turbo", "language": "it"])
    #expect(log.all.filter { $0 != "release" } == [
        "transcribe \(audio.lastPathComponent) qwen3-asr-1.7b-8bit chinese",
        "transcribe \(audio.lastPathComponent) turbo italian",
    ])
}

@Test("transcribe_audio refuses a bad path, engine, language or extra argument without running anything (F1101)")
func transcribeValidatesArguments() async throws {
    let log = EngineLog()
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let toolbox = LocalModelToolbox(engines: makeEngines(log))
    let cases: [([String: JSONValue], String)] = [
        ([:], "path"),
        (["path": 3], "path"),
        (["path": "relative/clip.wav"], "absolute"),
        (["path": .string(audio.path + ".missing")], "No file"),
        (["path": .string(FileManager.default.temporaryDirectory.path)], "folder"),
        (["path": .string(audio.path), "engine": "whisper-tiny"], "whisper-large"),
        (["path": .string(audio.path), "language": "klingon"], "auto"),
        (["path": .string(audio.path), "lang": "en"], "lang"),
    ]
    for (arguments, expected) in cases {
        let result = await toolbox.call(name: "transcribe_audio", arguments: arguments)
        #expect(result.isError, "\(arguments)")
        #expect(result.text.contains(expected), "\(arguments) → \(result.text)")
    }
    #expect(log.all.isEmpty)
}

@Test("transcribe_audio expands a leading ~ to the home folder (F1101)")
func transcribeExpandsTilde() async throws {
    let toolbox = LocalModelToolbox(engines: makeEngines(EngineLog()))
    let result = await toolbox.call(name: "transcribe_audio", arguments: ["path": .string("~/definitely-not-here-\(UUID().uuidString).wav")])
    #expect(result.isError)
    #expect(result.text.contains(NSHomeDirectory()))
}

@Test("transcribe_audio starts no download: a model not on disk is refused before the engine runs (F1101)")
func transcribeRefusesMissingModels() async throws {
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let cases: [(LocalModelStatus, [String: JSONValue], String)] = [
        (LocalModelStatus(whisperRuntime: false, whisperLargeDownloaded: true, whisperTurboDownloaded: true, qwenASR: true, summarizer: true, chat: true),
         ["path": .string(audio.path)], "Whisper is not installed"),
        (LocalModelStatus(whisperRuntime: true, whisperLargeDownloaded: false, whisperTurboDownloaded: true, qwenASR: true, summarizer: true, chat: true),
         ["path": .string(audio.path)], "Whisper Large has not been downloaded"),
        (LocalModelStatus(whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: false, qwenASR: true, summarizer: true, chat: true),
         ["path": .string(audio.path), "engine": "whisper-turbo"], "Whisper Turbo has not been downloaded"),
        (LocalModelStatus(whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true, qwenASR: false, summarizer: true, chat: true),
         ["path": .string(audio.path), "engine": "qwen3-asr"], "Qwen3-ASR is not installed"),
    ]
    for (status, arguments, expected) in cases {
        let log = EngineLog()
        let result = await LocalModelToolbox(engines: makeEngines(log, status: status)).call(name: "transcribe_audio", arguments: arguments)
        #expect(result.isError)
        #expect(result.text.contains(expected), "\(result.text)")
        #expect(log.all.isEmpty)
    }
}

@Test("transcribe_audio sends the transcript once, as timestamped text, and no structured content beside it (F1101, F1114)")
func transcribeFormatsTheResult() async throws {
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let result = await LocalModelToolbox(engines: makeEngines(EngineLog())).call(
        name: "transcribe_audio", arguments: ["path": .string(audio.path)])
    #expect(result.text == """
    Engine: Whisper Large · Language: en · Duration: 1:05

    00:00  Hello there.
    01:01  General Kenobi.
    """)
    // No structured content at all (F1114). A client may show only `structuredContent` when a result
    // has it — the spec expects the text to be that JSON, serialized — and Claude Code inside Claude
    // Desktop did: it returned `{"segmentCount":3,…}` and no words. Describing the transcript there
    // without carrying it is what lost it, and carrying it there too would send an hour's transcript
    // twice against a client's output cap (Claude Code: 25,000 tokens by default).
    #expect(result.structuredContent == nil)
}

@Test("transcribe_audio keeps the whole text and says why when there are no timestamps (F1101)")
func transcribeWithoutTimestampsKeepsText() async throws {
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let untimed = TranscriptionResult(
        id: "q", text: "你好，世界。", languageCode: "zh", audioDuration: nil, confidence: nil,
        segments: [], alignmentWarning: "Timing is unavailable for this transcript."
    )
    let result = await LocalModelToolbox(engines: makeEngines(EngineLog(), transcription: untimed)).call(
        name: "transcribe_audio", arguments: ["path": .string(audio.path), "engine": "qwen3-asr"])
    #expect(result.text == """
    Engine: Qwen3-ASR · Language: zh
    Note: Timing is unavailable for this transcript.

    你好，世界。
    """)
    #expect(result.structuredContent == nil)
}

@Test("An engine failure is a tool error carrying the engine's own explanation (F1101)")
func engineFailureIsAToolError() async throws {
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let toolbox = LocalModelToolbox(engines: makeEngines(EngineLog(), failing: true))
    for (name, arguments) in [
        ("transcribe_audio", ["path": JSONValue.string(audio.path)]),
        ("summarize_text", ["text": "notes"]),
        ("ask_local_model", ["prompt": "hi"]),
    ] {
        let result = await toolbox.call(name: name, arguments: arguments)
        #expect(result.isError)
        #expect(result.text == "The helper stopped.")
    }
}

// MARK: - summarize_text

@Test("summarize_text sends the text and language hint and lays out the summary (F1101)")
func summarizeFormatsTheResult() async throws {
    let log = EngineLog()
    let result = await LocalModelToolbox(engines: makeEngines(log)).call(
        name: "summarize_text", arguments: ["text": "  We met about the budget.  ", "language": "en"])
    #expect(log.all == ["release", "summarize We met about the budget. en"])
    #expect(result.text == """
    Summary:
    They met.

    Key points:
    - Budget is fine
    - Ship Friday

    Action items:
    - Ana sends the deck
    """)
    let expected: [String: JSONValue] = [
        "summary": "They met.",
        "keyPoints": ["Budget is fine", "Ship Friday"],
        "actionItems": ["Ana sends the deck"],
    ]
    #expect(result.structuredContent == expected)
}

@Test("summarize_text refuses empty text and a missing summarizer (F1101)")
func summarizeValidates() async throws {
    let log = EngineLog()
    let empty = await LocalModelToolbox(engines: makeEngines(log)).call(name: "summarize_text", arguments: ["text": "   "])
    #expect(empty.isError)
    #expect(empty.text.contains("text"))
    let missing = await LocalModelToolbox(engines: makeEngines(log, status: LocalModelStatus(
        whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true, qwenASR: true, summarizer: false, chat: true
    ))).call(name: "summarize_text", arguments: ["text": "notes"])
    #expect(missing.isError)
    #expect(missing.text.contains("on-device model is not installed"))
    #expect(log.all.isEmpty)
}

// MARK: - ask_local_model

@Test("ask_local_model passes the prompt, system prompt and token limit, and returns the reply (F1101)")
func askPassesTheRequest() async throws {
    let log = EngineLog()
    let toolbox = LocalModelToolbox(engines: makeEngines(log))
    let custom = await toolbox.call(name: "ask_local_model", arguments: ["prompt": "Answer?", "system": "Be terse.", "max_tokens": 64])
    let defaults = await toolbox.call(name: "ask_local_model", arguments: ["prompt": "Answer?"])
    #expect(custom.text == "Forty-two.")
    #expect(!custom.isError)
    #expect(custom.structuredContent == nil)
    #expect(defaults.text == "Forty-two.")
    #expect(log.all == [
        "ask Be terse. | Answer? | 64",
        "ask \(LocalModelToolbox.defaultSystemPrompt) | Answer? | \(LocalModelToolbox.defaultMaxTokens)",
    ])
}

@Test("ask_local_model refuses an empty prompt, a token limit out of range and a missing model (F1101)")
func askValidates() async throws {
    let log = EngineLog()
    let toolbox = LocalModelToolbox(engines: makeEngines(log))
    for arguments: [String: JSONValue] in [
        ["prompt": ""], ["prompt": "x", "max_tokens": 0], ["prompt": "x", "max_tokens": 4_097],
        ["prompt": "x", "max_tokens": "many"], ["prompt": "x", "max_tokens": .double(1.5)],
    ] {
        #expect(await toolbox.call(name: "ask_local_model", arguments: arguments).isError, "\(arguments)")
    }
    let missing = await LocalModelToolbox(engines: makeEngines(log, status: LocalModelStatus(
        whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true, qwenASR: true, summarizer: true, chat: false
    ))).call(name: "ask_local_model", arguments: ["prompt": "x"])
    #expect(missing.isError)
    #expect(missing.text.contains("on-device model is not installed"))
    #expect(log.all.isEmpty)
}

@Test("A whole-number token limit sent as a JSON double is accepted (F1101)")
func askAcceptsWholeDoubleTokens() async throws {
    let log = EngineLog()
    let result = await LocalModelToolbox(engines: makeEngines(log)).call(
        name: "ask_local_model", arguments: ["prompt": "x", "max_tokens": .double(128)])
    #expect(!result.isError)
    #expect(log.all == ["ask \(LocalModelToolbox.defaultSystemPrompt) | x | 128"])
}

// MARK: - local_models_status

@Test("local_models_status says what is installed, in words and as structured content (F1101)")
func statusReportsEachModel() async throws {
    let status = LocalModelStatus(
        whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: false,
        qwenASR: false, summarizer: true, chat: true
    )
    let result = await LocalModelToolbox(engines: makeEngines(EngineLog(), status: status)).call(
        name: "local_models_status", arguments: [:])
    #expect(!result.isError)
    #expect(result.text.contains("Whisper Large: ready"))
    #expect(result.text.contains("Whisper Turbo: not downloaded"))
    #expect(result.text.contains("Qwen3-ASR: not installed"))
    #expect(result.structuredContent?["whisperTurbo"] == false)
    #expect(result.structuredContent?["chat"] == true)
    #expect(result.text.contains("Downloader: not installed"))
    #expect(result.structuredContent?["downloader"] == false)
}

@Test("local_models_status says whether the downloader is ready, and that it needs FFmpeg (F1108)")
func statusReportsTheDownloader() async throws {
    func report(downloader: Bool, ffmpeg: Bool) async -> MCPToolResult {
        let status = LocalModelStatus(
            whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true,
            qwenASR: true, summarizer: true, chat: true, downloader: downloader, ffmpeg: ffmpeg
        )
        return await LocalModelToolbox(engines: makeEngines(EngineLog(), status: status)).call(
            name: "local_models_status", arguments: [:])
    }
    let ready = await report(downloader: true, ffmpeg: true)
    #expect(ready.text.contains("Downloader: ready"))
    #expect(ready.structuredContent?["downloader"] == true)
    let noFFmpeg = await report(downloader: true, ffmpeg: false)
    #expect(noFFmpeg.text.contains("Downloader: needs FFmpeg"))
    #expect(noFFmpeg.structuredContent?["downloader"] == false)
    // A client that shows only the structured content still reads why (F1114).
    #expect(noFFmpeg.structuredContent?["report"] == .string(noFFmpeg.text))
}

// MARK: - One job at a time, and the warm model released

@Test("Calls that arrive together run one at a time (F1101)")
func toolboxRunsOneJobAtATime() async throws {
    let log = EngineLog()
    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let toolbox = LocalModelToolbox(engines: makeEngines(log, holdNanoseconds: 50_000_000))
    async let first = toolbox.call(name: "summarize_text", arguments: ["text": "a"])
    async let second = toolbox.call(name: "ask_local_model", arguments: ["prompt": "b"])
    async let third = toolbox.call(name: "transcribe_audio", arguments: ["path": .string(audio.path)])
    let results = await [first, second, third]
    #expect(results.allSatisfy { !$0.isError })
    #expect(log.peakConcurrency == 1)
}

@Test("The warm chat model is released once it has been idle, and not while it is in use (F1101)")
func toolboxReleasesTheWarmModelWhenIdle() async throws {
    let log = EngineLog()
    let timers = ManualTimers()
    let toolbox = LocalModelToolbox(
        engines: makeEngines(log), idleSeconds: 300, sleep: { _ in await timers.sleep() }
    )
    _ = await toolbox.call(name: "ask_local_model", arguments: ["prompt": "one"])
    try #require(await eventually { await timers.count == 1 })
    _ = await toolbox.call(name: "ask_local_model", arguments: ["prompt": "two"])
    try #require(await eventually { await timers.count == 2 })
    // The first timer is stale — a request came after it — so it releases nothing.
    await timers.fire(0)
    try #require(await eventually { await toolbox.idleOutcomes.count == 1 })
    #expect(await toolbox.idleOutcomes == [false])
    #expect(!log.all.contains("release"))
    await timers.fire(1)
    try #require(await eventually { await toolbox.idleOutcomes.count == 2 })
    #expect(await toolbox.idleOutcomes == [false, true])
    #expect(log.all.last == "release")
}

@Test("A transcription or summary releases the warm chat model first; a question does not (F1101)")
func heavyJobsReleaseTheWarmModelFirst() async throws {
    let log = EngineLog()
    let toolbox = LocalModelToolbox(engines: makeEngines(log), sleep: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) })
    _ = await toolbox.call(name: "ask_local_model", arguments: ["prompt": "q"])
    _ = await toolbox.call(name: "summarize_text", arguments: ["text": "t"])
    #expect(log.all == ["ask \(LocalModelToolbox.defaultSystemPrompt) | q | \(LocalModelToolbox.defaultMaxTokens)", "release", "summarize t nil"])
}

@Test("A tool name the toolbox does not have is a tool error (F1101)")
func unknownToolIsAnError() async {
    let result = await LocalModelToolbox(engines: makeEngines(EngineLog())).call(name: "nope", arguments: [:])
    #expect(result.isError)
}

@Test("transcribe_audio refuses what is not a regular file, and follows a link to one (F1101)")
func transcribeRefusesWhatIsNotARegularFile() async throws {
    // A FIFO would block the mixer's header read forever while it holds the one-job gate; a device
    // reads nothing useful. Both pass `fileExists` and `isReadableFile`.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("F1101-special-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fifo = folder.appendingPathComponent("pipe.wav")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    for path in [fifo.path, "/dev/null"] {
        let log = EngineLog()
        let result = await LocalModelToolbox(engines: makeEngines(log)).call(
            name: "transcribe_audio", arguments: ["path": .string(path)])
        #expect(result.isError, "\(path)")
        #expect(result.text.contains("is not a regular file"), "\(result.text)")
        #expect(log.all.isEmpty)
    }

    let audio = try audioFile()
    defer { try? FileManager.default.removeItem(at: audio) }
    let link = folder.appendingPathComponent("link.wav")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: audio)
    let log = EngineLog()
    let linked = await LocalModelToolbox(engines: makeEngines(log)).call(
        name: "transcribe_audio", arguments: ["path": .string(link.path)])
    #expect(!linked.isError, "\(linked.text)")
}

// MARK: - download_media (F1108)

private func downloadFolders() throws -> (downloads: URL, library: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LocalModelToolboxTests-download-\(UUID().uuidString)", isDirectory: true)
    let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
    let library = root.appendingPathComponent("WhisperMeet", isDirectory: true)
    try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    return (downloads, library)
}

private func downloadToolbox(_ log: EngineLog, status: LocalModelStatus = allInstalled, failing: Bool = false) throws
    -> (LocalModelToolbox, downloads: URL, library: URL)
{
    let folders = try downloadFolders()
    let toolbox = LocalModelToolbox(
        engines: makeEngines(log, status: status, failing: failing),
        downloadFolder: folders.downloads, protectedFolders: [folders.library]
    )
    return (toolbox, folders.downloads, folders.library)
}

@Test("download_media saves the video into the default folder and says where, for transcribe_audio (F1108)")
func downloadDefaultsToTheDownloadsFolder() async throws {
    let log = EngineLog()
    let (toolbox, downloads, _) = try downloadToolbox(log)
    let result = await toolbox.call(name: "download_media", arguments: [
        "url": "https://www.youtube.com/watch?v=jNQXAC9IVRw",
    ])
    #expect(!result.isError, "\(result.text)")
    #expect(log.all == ["download https://www.youtube.com/watch?v=jNQXAC9IVRw \(downloads.path) video"])
    let saved = downloads.appendingPathComponent("Me at the zoo [jNQXAC9IVRw].mp4").path
    #expect(result.text.contains("Saved: \(saved)"))
    #expect(result.text.contains("Me at the zoo"))
    #expect(result.text.contains("0:19"))
    #expect(result.text.contains("transcribe_audio"))
    #expect(result.structuredContent?["path"] == .string(saved))
    #expect(result.structuredContent?["kind"] == "video")
    #expect(result.structuredContent?["bytes"] == .int(742_369))
}

@Test("download_media saves into the folder it is given, expanding ~, and audio_only asks for audio (F1108)")
func downloadUsesTheGivenFolderAndKind() async throws {
    let log = EngineLog()
    let (toolbox, downloads, _) = try downloadToolbox(log)
    let target = downloads.appendingPathComponent("Clips/New", isDirectory: true)
    let result = await toolbox.call(name: "download_media", arguments: [
        "url": "https://youtu.be/jNQXAC9IVRw", "directory": .string(target.path), "audio_only": true,
    ])
    #expect(!result.isError, "\(result.text)")
    #expect(log.all == ["download https://youtu.be/jNQXAC9IVRw \(target.path) audio"])
    #expect(result.structuredContent?["kind"] == "audio")

    // A failing engine, so the home folder is only named, never written to.
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let tildeLog = EngineLog()
    let folders = try downloadFolders()
    let tilde = LocalModelToolbox(
        engines: makeEngines(tildeLog, failing: true), downloadFolder: folders.downloads, protectedFolders: [folders.library])
    let name = "WhisperMeet-F1108-\(UUID().uuidString)"
    _ = await tilde.call(name: "download_media", arguments: ["url": "https://youtu.be/x", "directory": .string("~/\(name)")])
    #expect(tildeLog.all == ["download https://youtu.be/x \(home)/\(name) video"])
    #expect(!FileManager.default.fileExists(atPath: "\(home)/\(name)"))
}

@Test("download_media refuses a bad link, folder or argument without downloading anything (F1108)")
func downloadValidatesArguments() async throws {
    let log = EngineLog()
    let (toolbox, downloads, library) = try downloadToolbox(log)
    let aFile = downloads.appendingPathComponent("not-a-folder.txt")
    try Data("x".utf8).write(to: aFile)
    let linkToLibrary = downloads.appendingPathComponent("library-link")
    try FileManager.default.createSymbolicLink(at: linkToLibrary, withDestinationURL: library)
    // Bound outside the literal: a long heterogeneous literal is what the runner's Swift 6.1 gives up
    // type-checking (F1085).
    let throughDotDot: String = downloads.path + "/../WhisperMeet"
    let inOtherCase: String = library.path.uppercased()
    // The same folder by the firmlink every user folder also has under the Data volume. realpath, not
    // `resolvingSymlinksInPath`, which drops the `/private` of `/private/var` that the Data volume keeps.
    let real = try #require(realpath(library.path, nil))
    defer { free(real) }
    let dataVolumeAlias: String = "/System/Volumes/Data" + String(cString: real)
    try #require(FileManager.default.fileExists(atPath: dataVolumeAlias))
    let lookalike: String = library.path + "Other"
    try FileManager.default.createDirectory(atPath: lookalike, withIntermediateDirectories: true)
    let shellVariable: String = downloads.path + "/$HOME/x"
    let bracedVariable: String = downloads.path + "/${HOME}"

    let cases: [([String: JSONValue], String)] = [
        ([:], "url is required"),
        (["url": ""], "url is required"),
        (["url": 5], "url is required"),
        (["url": "file:///etc/passwd"], "Only http and https links"),
        (["url": "-o/tmp/x"], "cannot begin with"),
        (["url": "https://www.youtube.com/playlist?list=PL123"], "playlist or channel"),
        (["url": "https://youtu.be/x", "directory": "Movies"], "directory must be absolute"),
        (["url": "https://youtu.be/x", "directory": .string(aFile.path)], "is a file, not a folder"),
        (["url": "https://youtu.be/x", "directory": .string(library.path)], "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(library.appendingPathComponent("Recordings/x").path)],
         "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(throughDotDot)], "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(linkToLibrary.appendingPathComponent("New").path)],
         "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(inOtherCase)], "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(dataVolumeAlias)], "WhisperMeet's own data folder"),
        (["url": "https://youtu.be/x", "directory": .string(shellVariable)], "cannot contain $"),
        (["url": "https://youtu.be/x", "directory": .string(bracedVariable)], "cannot contain $"),
        (["url": "https://youtu.be/x", "audio_only": "yes"], "audio_only must be true or false"),
        (["url": "https://youtu.be/x", "format": "mp4"], "Unknown argument format"),
    ]
    for (arguments, expected) in cases {
        let result = await toolbox.call(name: "download_media", arguments: arguments)
        #expect(result.isError, "\(arguments)")
        #expect(result.text.contains(expected), "\(arguments) → \(result.text)")
    }
    #expect(log.all.isEmpty)

    // A folder whose name only begins like the library's is not in it.
    let beside = await toolbox.call(name: "download_media", arguments: ["url": "https://youtu.be/x", "directory": .string(lookalike)])
    #expect(!beside.isError, "\(beside.text)")
}

@Test("download_media protects every folder it is given, not only the first (F1108)")
func downloadProtectsEveryLibrary() async throws {
    let log = EngineLog()
    let folders = try downloadFolders()
    let other = folders.downloads.deletingLastPathComponent().appendingPathComponent("Default library", isDirectory: true)
    let toolbox = LocalModelToolbox(
        engines: makeEngines(log), downloadFolder: folders.downloads, protectedFolders: [folders.library, other])
    let result = await toolbox.call(name: "download_media", arguments: [
        "url": "https://youtu.be/x", "directory": .string(other.appendingPathComponent("Recordings").path),
    ])
    #expect(result.isError)
    #expect(result.text.contains("WhisperMeet's own data folder"))
    #expect(log.all.isEmpty)
}

@Test("download_media reports an error when the file did not land in the folder it was given (F1108)")
func downloadChecksWhereTheFileLanded() async throws {
    // yt-dlp expands what it reads as a shell variable in a path, and a folder can change between the
    // check and the download, so where the file landed is checked, not assumed.
    let log = EngineLog()
    let folders = try downloadFolders()
    let elsewhere = folders.downloads.deletingLastPathComponent().appendingPathComponent("Elsewhere", isDirectory: true)
    let base = makeEngines(log)
    let engines = LocalModelEngines(
        status: base.status, transcribe: base.transcribe, summarize: base.summarize, ask: base.ask,
        download: { url, _, kind in try await base.download(url, elsewhere, kind) },
        releaseResident: base.releaseResident
    )
    let toolbox = LocalModelToolbox(engines: engines, downloadFolder: folders.downloads, protectedFolders: [folders.library])
    let result = await toolbox.call(name: "download_media", arguments: ["url": "https://youtu.be/x"])
    #expect(result.isError)
    #expect(result.text.contains("not in the folder it was asked for"))
    #expect(result.text.contains(elsewhere.path))
}

@Test("download_media is refused, with how to install it, when the downloader or FFmpeg is missing (F1108)")
func downloadRefusesWithoutTheDownloader() async throws {
    func status(downloader: Bool, ffmpeg: Bool) -> LocalModelStatus {
        LocalModelStatus(
            whisperRuntime: true, whisperLargeDownloaded: true, whisperTurboDownloaded: true,
            qwenASR: true, summarizer: true, chat: true, downloader: downloader, ffmpeg: ffmpeg
        )
    }
    let log = EngineLog()
    let (noDownloader, _, _) = try downloadToolbox(log, status: status(downloader: false, ffmpeg: true))
    let first = await noDownloader.call(name: "download_media", arguments: ["url": "https://youtu.be/x"])
    #expect(first.isError)
    #expect(first.text.contains("Install Local Whisper"))
    let (noFFmpeg, _, _) = try downloadToolbox(log, status: status(downloader: true, ffmpeg: false))
    let second = await noFFmpeg.call(name: "download_media", arguments: ["url": "https://youtu.be/x"])
    #expect(second.isError)
    #expect(second.text.contains("FFmpeg"))
    #expect(log.all.isEmpty)
}

@Test("A download failure is a tool error carrying the downloader's own explanation (F1108)")
func downloadFailureIsAToolError() async throws {
    let log = EngineLog()
    let (toolbox, _, _) = try downloadToolbox(log, failing: true)
    let result = await toolbox.call(name: "download_media", arguments: ["url": "https://youtu.be/x"])
    #expect(result.isError)
    #expect(result.text == "The helper stopped.")
}

/// Holds a transcription open until the test lets it finish.
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    func release() { lock.withLock { open = true } }
    var isOpen: Bool { lock.withLock { open } }
}

@Test("A download does not wait behind a model job: it uses the network, not the GPU (F1108)")
func downloadDoesNotWaitForTheModelGate() async throws {
    // The transcription holds the one-job gate until the download has finished. Were the download
    // behind the gate, it could never finish, and the poll below fails by name instead of hanging.
    let log = EngineLog()
    let latch = Latch()
    let base = makeEngines(log)
    let engines = LocalModelEngines(
        status: base.status,
        transcribe: { url, engine, language in
            log.add("transcribe started")
            while !latch.isOpen { try await Task.sleep(for: .milliseconds(5)) }
            return try await base.transcribe(url, engine, language)
        },
        summarize: base.summarize, ask: base.ask, download: base.download, releaseResident: base.releaseResident
    )
    let folders = try downloadFolders()
    let toolbox = LocalModelToolbox(engines: engines, downloadFolder: folders.downloads, protectedFolders: [folders.library])
    let audio = try audioFile()
    let transcription = Task { await toolbox.call(name: "transcribe_audio", arguments: ["path": .string(audio.path)]) }
    try await pollUntil("the transcription to hold the gate") { log.all.contains("transcribe started") }
    let download = Task { await toolbox.call(name: "download_media", arguments: ["url": "https://youtu.be/x"]) }
    defer { latch.release() }
    try await pollUntil("the download to start while the transcription holds the gate") {
        log.all.contains { $0.hasPrefix("download ") }
    }
    #expect(await download.value.isError == false)
    latch.release()
    #expect(await transcription.value.isError == false)
}
