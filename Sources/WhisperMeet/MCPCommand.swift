import Foundation
import WhisperCore

/// `WhisperMeet --mcp` (F1101): the on-device models, served to other AI agents as a Model Context
/// Protocol server on stdin/stdout.
///
/// An agent is pointed at it once, for example
/// `claude mcp add whispermeet -- /Applications/WhisperMeet.app/Contents/MacOS/WhisperMeet --mcp`,
/// and starts it itself whenever it needs it. It lives on the app executable, as F214's
/// `--dictation-refine-report` does, because that is the program that is installed, signed and
/// already links every model client — and its branch runs before any scene, window, menu-bar item
/// or permission prompt exists, so a headless run never shows a second WhisperMeet.
///
/// **What it can touch.** Only what the agent hands a tool: the audio file it names, the text it
/// sends, the link it gives and the folder it names for the download (F1108), which may not be the
/// library's. It never opens the meeting library, the dictation log or the settings; each run's working
/// files go in temporary folders that are removed afterwards. It starts no model download: a model
/// not on disk is refused with a sentence saying how to get it (`LocalModelToolbox`).
enum MCPCommand {
    static let flag = "--mcp"
    static let serverName = "whispermeet"
    /// Working folders for a recording that has to be mixed to one channel first (F942's mix), named
    /// for this process so a later run can remove one a crash left.
    static let temporaryFolderPrefix = "WhisperMeet-MCP-"
    /// How long `ask_local_model` may wait for one answer. Dictation's bound is 30 s
    /// (`WarmRefineEngine.defaultReplyTimeout`), written for a one-sentence cleanup; an agent's
    /// question may ask for up to 4,096 tokens, which at the ~45 tokens a second measured for F1094
    /// is about a minute and a half of decoding alone, so the bound is generous and exists only so a
    /// wedged helper cannot hold the server forever.
    static let answerTimeout: TimeInterval = 600

    static let instructions = """
    WhisperMeet's on-device models: speech recognition (Whisper, and Qwen3-ASR if installed) and a \
    small language model (Gemma 3 4B). Everything runs on this Mac and nothing is uploaded. The \
    server reads only the files and text you pass it — never the user's WhisperMeet library — and \
    does not download models (they are installed in the WhisperMeet app); call local_models_status \
    to see what is installed. download_media saves a video from a link into a folder you choose, and \
    its path can then go to transcribe_audio. The models run one job at a time, and transcribing a \
    long recording can take several minutes.
    """

    /// True for `WhisperMeet --mcp`. Only an argument counts — never the program's own path — and
    /// only the exact flag, so no other launch turns into a headless one.
    static func isRequested(in arguments: [String]) -> Bool {
        arguments.dropFirst().contains(flag)
    }

    /// What is on disk, from the same checks the app's own Settings use. `applicationSupport` is the
    /// test seam; nil is the real library (or wherever `WHISPERMEET_LIBRARY` points, F312).
    static func modelStatus(applicationSupport: URL? = nil) -> LocalModelStatus {
        LocalModelStatus(
            whisperRuntime: LocalWhisperRuntime.findExecutable(applicationSupport: applicationSupport) != nil,
            whisperLargeDownloaded: LocalWhisperRuntime.checkpointCached(.large, applicationSupport: applicationSupport),
            whisperTurboDownloaded: LocalWhisperRuntime.checkpointCached(.turbo, applicationSupport: applicationSupport),
            qwenASR: QwenASRRuntime.isInstalled(applicationSupport: applicationSupport),
            summarizer: SummarizerRuntime.isInstalled(applicationSupport: applicationSupport),
            chat: SummarizerRuntime.isRefineHelperInstalled(applicationSupport: applicationSupport),
            downloader: MediaDownloadRuntime.findExecutable(applicationSupport: applicationSupport) != nil,
            ffmpeg: MediaDownloadRuntime.findFFmpeg() != nil
        )
    }

    /// The toolbox over the library's real runtimes, and the resident helper behind
    /// `ask_local_model`, which the caller stops when the session ends.
    struct Server {
        let toolbox: LocalModelToolbox
        let chatModel: WarmRefineEngine

        /// Asks the resident helper to exit and returns at once.
        func shutdown() { chatModel.shutdown() }

        /// Stops the resident helper and waits until it has exited.
        func stop() async { await chatModel.evict() }
    }

    static func makeToolbox(applicationSupport: URL? = nil, answerTimeout: TimeInterval = answerTimeout) -> Server {
        let chatModel = WarmRefineEngine(
            python: SummarizerRuntime.pythonExecutable(applicationSupport: applicationSupport),
            script: SummarizerRuntime.refineHelperScript(applicationSupport: applicationSupport),
            modelDirectory: SummarizerRuntime.modelDirectory(applicationSupport: applicationSupport),
            replyTimeout: answerTimeout
        )
        let engines = LocalModelEngines(
            status: { modelStatus(applicationSupport: applicationSupport) },
            transcribe: { url, engine, language in
                try await transcribe(url, engine: engine, language: language, applicationSupport: applicationSupport)
            },
            summarize: { text, language in
                try await LocalSummarizer(
                    pythonExecutableURL: SummarizerRuntime.pythonExecutable(applicationSupport: applicationSupport),
                    helperScriptURL: SummarizerRuntime.helperScript(applicationSupport: applicationSupport),
                    modelDirectory: SummarizerRuntime.modelDirectory(applicationSupport: applicationSupport)
                ).summarize(transcript: text, language: language, style: .balanced, template: .general)
            },
            // The helper's read cannot see a task being cancelled, so a client that cancels (or goes
            // away) stops the helper itself; otherwise generation runs on to `answerTimeout` holding
            // the one-job gate, and the session cannot end until it does. The next question starts
            // a fresh helper.
            ask: { request in
                try await withTaskCancellationHandler {
                    try await chatModel.refine(request)
                } onCancel: {
                    chatModel.shutdown()
                }
            },
            download: { url, folder, kind in
                try await download(url, into: folder, kind: kind, applicationSupport: applicationSupport)
            },
            releaseResident: { await chatModel.evict() }
        )
        // The library in use is `Runtime`'s parent, wherever `WHISPERMEET_LIBRARY` (F312) or the test's
        // folder puts it. The one the app opens by default is the user's too, so `download_media` saves
        // into neither.
        let library = LocalWhisperRuntime.managedDirectory(applicationSupport: applicationSupport).deletingLastPathComponent()
        let defaultLibrary = WhisperMeetLibrary.root(environment: [:])
        return Server(
            toolbox: LocalModelToolbox(engines: engines, protectedFolders: [library, defaultLibrary]),
            chatModel: chatModel
        )
    }

    /// The meeting path's engine calls (`AppModel.executeEngine`), minus everything about a meeting:
    /// the file is mixed to one channel when it needs it, exactly as a recording is (F942), and the
    /// original is only read.
    static func transcribe(
        _ url: URL, engine: MeetingTranscriptionEngine, language: WhisperLanguage, applicationSupport: URL?
    ) async throws -> TranscriptionResult {
        let scratch = FileManager.default.temporaryDirectory
        _ = OwnedTemporaryFolders.removeAbandoned(in: scratch, prefix: temporaryFolderPrefix)
        let mixDirectory = scratch.appendingPathComponent(
            OwnedTemporaryFolders.name(prefix: temporaryFolderPrefix), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: mixDirectory) }
        let audio = try await RecordingMixer.mixIfNeeded(url, into: mixDirectory) ?? url

        if engine == .qwenBalanced {
            return try await QwenASRClient(
                pythonExecutableURL: QwenASRRuntime.pythonExecutable(applicationSupport: applicationSupport),
                helperScriptURL: QwenASRRuntime.helperScript(applicationSupport: applicationSupport),
                modelDirectory: QwenASRRuntime.modelDirectory(applicationSupport: applicationSupport),
                alignerDirectory: QwenASRRuntime.alignerDirectory(applicationSupport: applicationSupport)
            ).transcribe(recordingAt: audio, language: language)
        }
        guard let executable = LocalWhisperRuntime.findExecutable(applicationSupport: applicationSupport),
              let model = engine.whisperModel else {
            throw LocalWhisperError.runtimeNotInstalled
        }
        return try await LocalWhisperClient(
            executableURL: executable,
            modelDirectory: LocalWhisperRuntime.modelDirectory(applicationSupport: applicationSupport)
        ).transcribe(recordingAt: audio, options: .accuracyFirst(model: model, language: language))
    }

    /// `download_media`'s engine (F1108): the app's downloader, probed first as the link import is
    /// (F183). The probe is what refuses a link that resolves to a playlist or channel (F495), which
    /// the link's shape alone cannot always tell, and what says a stream is live; it also supplies
    /// the title and length reported back.
    static func download(
        _ url: String, into folder: URL, kind: SavedMediaKind, applicationSupport: URL?
    ) async throws -> SavedMedia {
        guard let executable = MediaDownloadRuntime.findExecutable(applicationSupport: applicationSupport) else {
            throw MediaDownloadError.runtimeNotInstalled
        }
        let client = MediaDownloadClient(executableURL: executable)
        let probe = try await client.probe(url: url)
        if probe.isLive { throw MediaDownloadError.liveInProgress }
        let path = try await client.saveCopy(url: url, into: folder, kind: kind)
        return SavedMedia(path: path, title: probe.title, durationSeconds: probe.durationSeconds)
    }

    /// Serves stdin/stdout until the client closes stdin, then stops the resident model and exits.
    static func runAndExit() -> Never {
        let server = makeToolbox()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development"
        let mcp = MCPServer(
            info: MCPServerInfo(
                name: serverName, title: "WhisperMeet on-device models", version: version, instructions: instructions
            ),
            provider: server.toolbox,
            send: MCPStdio.lineWriter(.standardOutput)
        )
        // stdout carries only protocol messages; anything said to a person goes to stderr.
        // `write(contentsOf:)` throws on a closed stderr; the older `write(_:)` raises, which no
        // `catch` sees.
        try? FileHandle.standardError.write(contentsOf: Data("WhisperMeet MCP server \(version) ready on stdio.\n".utf8))
        Task.detached {
            await MCPStdio.serve(mcp, input: .standardInput)
            await server.stop()
            exit(0)
        }
        dispatchMain()
    }
}
