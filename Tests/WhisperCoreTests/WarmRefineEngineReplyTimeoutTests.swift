import Foundation
import Testing
@testable import WhisperCore

// F1101 — `WarmRefineEngine` waited at most 30 s for any reply, a bound written for a dictation
// cleanup. `ask_local_model` uses the same warm helper for an agent's question, whose answer can
// rightly take longer, so the bound is a parameter: dictation keeps 30 s, the MCP server passes its
// own. Driven against a fake line server that answers "slow" after a second.

private let slowServer = """
import sys, json, time
print(json.dumps({"ready": True}), flush=True)
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    req = json.loads(line)
    if req["text"] == "slow":
        time.sleep(1.0)
    print(json.dumps({"text": "answer:" + req["text"]}), flush=True)
"""

private func makeEngine(replyTimeout: TimeInterval?) throws -> (engine: WarmRefineEngine, root: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("WarmRefineEngineReplyTimeoutTests-\(UUID().uuidString)")
    let modelDir = root.appendingPathComponent("model", isDirectory: true)
    try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
    let script = root.appendingPathComponent("fake_refine_server.py")
    try Data(slowServer.utf8).write(to: script)
    FileManager.default.createFile(atPath: modelDir.appendingPathComponent("model.safetensors").path, contents: Data())
    let python = URL(fileURLWithPath: "/usr/bin/python3")
    let engine = replyTimeout.map {
        WarmRefineEngine(python: python, script: script, modelDirectory: modelDir, replyTimeout: $0)
    } ?? WarmRefineEngine(python: python, script: script, modelDirectory: modelDir)
    return (engine, root)
}

@Test("Dictation keeps its 30-second reply bound by default (F1101)")
func refineEngineDefaultReplyTimeoutIsThirtySeconds() throws {
    let (engine, root) = try makeEngine(replyTimeout: nil)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(WarmRefineEngine.defaultReplyTimeout == 30)
    #expect(engine.replyTimeout == 30)
}

@Test("A reply slower than the engine's bound fails; a longer bound lets it through (F1101)")
func refineEngineHonoursItsReplyTimeout() async throws {
    let (short, shortRoot) = try makeEngine(replyTimeout: 0.3)
    let (long, longRoot) = try makeEngine(replyTimeout: 20)
    defer {
        short.shutdown()
        long.shutdown()
        try? FileManager.default.removeItem(at: shortRoot)
        try? FileManager.default.removeItem(at: longRoot)
    }
    // Warm both first so the bound under test covers the reply, not the helper's start.
    try await short.warmUp()
    try await long.warmUp()
    await #expect(throws: (any Error).self) {
        _ = try await short.refine(RefineRequest(text: "slow", systemPrompt: "S", maxTokens: 8))
    }
    let reply = try await long.refine(RefineRequest(text: "slow", systemPrompt: "S", maxTokens: 8))
    #expect(reply == "answer:slow")
}
