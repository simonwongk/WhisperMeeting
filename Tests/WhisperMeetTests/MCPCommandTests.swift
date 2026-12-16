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
