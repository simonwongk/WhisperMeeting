import Foundation
import Testing
@testable import WhisperCore
@testable import WhisperMeet

// F1101 — `WhisperMeet --mcp`: the flag, the launcher's call to it, and the real wiring from a
// library's runtimes to the four tools. Every test points the command at a temporary library, so
// nothing here reads the user's real one; the helpers it runs are fakes written into that library.

private func temporaryLibrary() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("MCPCommandTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func writeExecutable(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
}

/// A summarizer runtime whose "python" is the system interpreter and whose helpers are fakes: the
/// summary helper writes a fixed summary, the refine helper answers each request by echoing it.
private func installFakeSummarizer(in applicationSupport: URL) throws {
    let python = SummarizerRuntime.pythonExecutable(applicationSupport: applicationSupport)
    try writeExecutable("#!/bin/sh\nexec /usr/bin/python3 \"$@\"\n", to: python)
    let model = SummarizerRuntime.modelDirectory(applicationSupport: applicationSupport)
    try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: model.appendingPathComponent("model.safetensors").path, contents: Data())
    try Data("""
    import argparse, json
    p = argparse.ArgumentParser()
    p.add_argument("--model"); p.add_argument("--input"); p.add_argument("--output"); p.add_argument("--max-tokens")
    a = p.parse_args()
    req = json.load(open(a.input))
    json.dump({"summary": "Fake summary of: " + req["transcript"], "keyPoints": ["one"], "actionItems": ["do it"],
               "warning": None, "finishReason": "stop", "generatedTokens": 5}, open(a.output, "w"))
    """.utf8).write(to: SummarizerRuntime.helperScript(applicationSupport: applicationSupport))
    try Data("""
    import sys, json, time
    print(json.dumps({"ready": True}), flush=True)
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        req = json.loads(line)
        if req["text"].startswith("hang:"):
            open(req["text"][5:], "w").write("generating")
            time.sleep(3600)
        print(json.dumps({"text": "[" + req["systemPrompt"] + "] " + req["text"] + " /" + str(req["maxTokens"])}), flush=True)
    """.utf8).write(to: SummarizerRuntime.refineHelperScript(applicationSupport: applicationSupport))
}

@Test("--mcp is recognised only as an argument, and only exactly (F1101)")
func mcpFlagIsRecognised() {
    #expect(MCPCommand.isRequested(in: ["/Applications/WhisperMeet.app/Contents/MacOS/WhisperMeet", "--mcp"]))
    #expect(!MCPCommand.isRequested(in: ["/Applications/WhisperMeet.app/Contents/MacOS/WhisperMeet"]))
    #expect(!MCPCommand.isRequested(in: ["/x/WhisperMeet", "--mcp-server"]))
    #expect(!MCPCommand.isRequested(in: ["--mcp"]))
}

@Test("The launcher actually calls the MCP command (F1101)")
func launcherCallsTheMCPCommand() throws {
    // F214's method: the tests below drive the command directly, which cannot notice that nothing
    // calls it, so the call is asserted against `AppEntry`'s source with comments stripped.
    let source = try SourceAssertion.uncommentedSource("Sources/WhisperMeet/AppEntry.swift")
    #expect(source.contains("MCPCommand.isRequested(in: CommandLine.arguments)"))
    #expect(source.contains("MCPCommand.runAndExit()"))
}

@Test("Status is read from the library's own runtimes (F1101)")
func mcpStatusReadsTheLibrary() throws {
    let support = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: support) }
    let empty = MCPCommand.modelStatus(applicationSupport: support)
    // Whisper's executable is also looked for outside the library (Homebrew, ~/.local/bin), so the
    // expectation is whatever the production lookup says on this machine, not a literal.
    #expect(empty.whisperRuntime == (LocalWhisperRuntime.findExecutable(applicationSupport: support) != nil))
    #expect(!empty.whisperLargeDownloaded)
    #expect(!empty.whisperTurboDownloaded)
    #expect(!empty.qwenASR)
    #expect(!empty.summarizer)
    #expect(!empty.chat)

    try installFakeSummarizer(in: support)
    let installed = MCPCommand.modelStatus(applicationSupport: support)
    #expect(installed.summarizer)
    #expect(installed.chat)
}

@Test("From an empty library, transcription is refused and nothing is run (F1101)")
func mcpEmptyLibraryRefusesTranscription() async throws {
    let support = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: support) }
    let audio = support.appendingPathComponent("clip.wav")
    try Data([0, 1]).write(to: audio)
    let server = MCPCommand.makeToolbox(applicationSupport: support)
    defer { server.shutdown() }
    let result = await server.toolbox.call(name: "transcribe_audio", arguments: ["path": .string(audio.path)])
    #expect(result.isError)
    #expect(result.text.contains("Whisper is not installed") || result.text.contains("Whisper Large has not been downloaded"))
    let summary = await server.toolbox.call(name: "summarize_text", arguments: ["text": "notes"])
    #expect(summary.isError)
}

@Test("summarize_text and ask_local_model reach the library's own summarizer helpers (F1101)")
func mcpTextToolsReachTheLibraryHelpers() async throws {
    let support = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: support) }
    try installFakeSummarizer(in: support)
    let server = MCPCommand.makeToolbox(applicationSupport: support)
    defer { server.shutdown() }

    let summary = await server.toolbox.call(name: "summarize_text", arguments: ["text": "We agreed to ship."])
    #expect(!summary.isError, "\(summary.text)")
    #expect(summary.structuredContent?["summary"] == "Fake summary of: We agreed to ship.")
    let actionItems: JSONValue = ["do it"]
    #expect(summary.structuredContent?["actionItems"] == actionItems)

    let answer = await server.toolbox.call(name: "ask_local_model", arguments: ["prompt": "Hi", "system": "Terse", "max_tokens": 9])
    #expect(!answer.isError, "\(answer.text)")
    #expect(answer.text == "[Terse] Hi /9")
}

@Test("Cancelling ask_local_model stops the helper's generation instead of waiting it out (F1101)")
@MainActor
func mcpCancellingAQuestionStopsTheHelper() async throws {
    let support = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: support) }
    try installFakeSummarizer(in: support)
    // The fake helper never answers "hang:"; without a stop on cancel the call would end only when
    // this reply bound's watchdog killed it, so the bound is what a missing stop costs.
    let replyBound: TimeInterval = 60
    let server = MCPCommand.makeToolbox(applicationSupport: support, answerTimeout: replyBound)
    defer { server.shutdown() }
    let marker = support.appendingPathComponent("generating")
    let clock = ContinuousClock()
    let started = clock.now
    let question = Task {
        await server.toolbox.call(name: "ask_local_model", arguments: ["prompt": .string("hang:" + marker.path)])
    }
    try await pollUntil("the helper to receive the question") { FileManager.default.fileExists(atPath: marker.path) }
    question.cancel()
    _ = await question.value
    #expect(clock.now - started < .seconds(replyBound / 2), "the cancelled question waited for the helper")

    // The next question is not stuck behind it, and gets a fresh helper.
    let next = await server.toolbox.call(name: "ask_local_model", arguments: ["prompt": "Hi", "max_tokens": 3])
    #expect(next.text == "[\(LocalModelToolbox.defaultSystemPrompt)] Hi /3", "\(next.text)")
}

// MARK: - download_media (F1108)

/// A yt-dlp written into the library's runtime, where the app installs the real one. It answers the
/// probe from the link (a playlist, a live stream, or one 12.5-second clip) and saves a file where
/// `-o` says, recording its path as `--print-to-file after_move:filepath` does. Every call is
/// appended to `calls.log` beside it.
///
/// It writes nothing outside `applicationSupport`, and fails instead. These tests check that the
/// server never saves into the user's real library; the first draft of one, red before its fix, had
/// this fake save a file there.
private func installFakeDownloader(in applicationSupport: URL) throws -> URL {
    let executable = MediaDownloadRuntime.managedExecutable(applicationSupport: applicationSupport)
    try writeExecutable("""
    #!/usr/bin/python3
    import json, os, sys
    args = sys.argv[1:]
    url = args[-1]
    open(os.path.join(os.path.dirname(sys.argv[0]), "calls.log"), "a").write(" ".join(args) + "\\n")
    if "--dump-single-json" in args:
        if "playlist" in url:
            print(json.dumps({"_type": "playlist", "title": "A list"}))
        else:
            print(json.dumps({"_type": "video", "title": "Fake clip", "duration": 12.5, "is_live": "live" in url}))
        sys.exit(0)
    template = args[args.index("-o") + 1].replace("%%", "%")
    record = args[args.index("after_move:filepath") + 1].replace("%%", "%")
    folder = os.path.realpath(os.path.dirname(template))
    if not folder.startswith(os.path.realpath(\(applicationSupport.path.debugDescription)) + "/"):
        sys.stderr.write("ERROR: fake downloader refuses to write outside its test folder: " + folder + "\\n")
        sys.exit(1)
    extension = "m4a" if "--extract-audio" in args else "mp4"
    path = os.path.join(folder, "Fake clip [abc]." + extension)
    open(path, "wb").write(b"media")
    open(record, "a").write(path + "\\n")
    """, to: executable)
    return executable.deletingLastPathComponent().appendingPathComponent("calls.log")
}

@Test("The status reports the library's downloader, and FFmpeg as the app finds it (F1108)")
func mcpStatusReportsTheDownloader() throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library) }
    #expect(MCPCommand.modelStatus(applicationSupport: library).ffmpeg == (MediaDownloadRuntime.findFFmpeg() != nil))
    _ = try installFakeDownloader(in: library)
    #expect(MCPCommand.modelStatus(applicationSupport: library).downloader)
}

@Test("--mcp's download probes the link, then saves the file into the folder it was given (F1108)")
func mcpDownloadProbesThenSaves() async throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library) }
    let calls = try installFakeDownloader(in: library)
    let folder = library.appendingPathComponent("Saved here", isDirectory: true)

    let saved = try await MCPCommand.download(
        "https://youtu.be/abc", into: folder, kind: .video, applicationSupport: library)
    #expect(saved.path.lastPathComponent == "Fake clip [abc].mp4")
    #expect(saved.path.deletingLastPathComponent().resolvingSymlinksInPath() == folder.resolvingSymlinksInPath())
    #expect(saved.title == "Fake clip")
    #expect(saved.durationSeconds == 12.5)
    let log = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
    #expect(log.count == 2)
    #expect(log.first?.contains("--dump-single-json") == true)
    #expect(log.last?.contains("--merge-output-format mp4") == true)
}

@Test("--mcp's download refuses a playlist or a live stream from the probe, and saves nothing (F1108)")
func mcpDownloadRefusesPlaylistsAndLiveStreams() async throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library) }
    let calls = try installFakeDownloader(in: library)
    let folder = library.appendingPathComponent("Saved here", isDirectory: true)
    await #expect(throws: MediaDownloadError.playlistNotSupported) {
        _ = try await MCPCommand.download("https://example.com/playlist/1", into: folder, kind: .video, applicationSupport: library)
    }
    await #expect(throws: MediaDownloadError.liveInProgress) {
        _ = try await MCPCommand.download("https://example.com/live/1", into: folder, kind: .video, applicationSupport: library)
    }
    let log = try String(contentsOf: calls, encoding: .utf8).split(separator: "\n")
    #expect(log.count == 2)
    #expect(log.allSatisfy { $0.contains("--dump-single-json") })
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

@Test("--mcp's toolbox downloads through the library's downloader and never into the library (F1108)")
func mcpToolboxWiresTheDownload() async throws {
    let library = try temporaryLibrary()
    defer { try? FileManager.default.removeItem(at: library) }
    _ = try installFakeDownloader(in: library)
    let server = MCPCommand.makeToolbox(applicationSupport: library)
    defer { server.shutdown() }

    let intoLibrary = library.appendingPathComponent("WhisperMeet/Recordings", isDirectory: true)
    let refused = await server.toolbox.call(name: "download_media", arguments: [
        "url": "https://youtu.be/abc", "directory": .string(intoLibrary.path),
    ])
    #expect(refused.isError)
    #expect(refused.text.contains("WhisperMeet's own data folder"))

    // The library the app opens by default is protected too, when the server was pointed at another
    // one (`WHISPERMEET_LIBRARY`, or this test's folder). Only its path is named; nothing is read.
    let defaultLibrary = WhisperMeetLibrary.root(environment: [:]).appendingPathComponent("Recordings")
    let alsoRefused = await server.toolbox.call(name: "download_media", arguments: [
        "url": "https://youtu.be/abc", "directory": .string(defaultLibrary.path),
    ])
    #expect(alsoRefused.isError)
    #expect(alsoRefused.text.contains("WhisperMeet's own data folder"))

    // Whether FFmpeg is installed is this machine's business, so the expectation asks the code.
    let folder = library.appendingPathComponent("Saved here", isDirectory: true)
    let result = await server.toolbox.call(name: "download_media", arguments: [
        "url": "https://youtu.be/abc", "directory": .string(folder.path),
    ])
    if MediaDownloadRuntime.findFFmpeg() != nil {
        #expect(!result.isError, "\(result.text)")
        #expect(result.text.contains("Fake clip [abc].mp4"))
    } else {
        #expect(result.isError)
        #expect(result.text.contains("FFmpeg"))
    }
}
