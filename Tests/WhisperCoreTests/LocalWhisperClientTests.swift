import Foundation
import Testing
@testable import WhisperCore

@Test("Local Whisper preserves the original language and uses accuracy settings")
func transcribesWithLocalWhisper() async throws {
    let fixture = try LocalWhisperFixture()
    defer { fixture.remove() }

    let client = LocalWhisperClient(
        executableURL: fixture.executableURL,
        modelDirectory: fixture.modelDirectory,
        scratchDirectory: fixture.scratchDirectory
    )
    let result = try await client.transcribe(
        recordingAt: fixture.audioURL,
        options: .accuracyFirst(
            model: .large,
            language: .chinese,
            keyterms: ["WhisperMeet", "客户成功"]
        )
    )

    #expect(result.text == "你好，欢迎使用 WhisperMeet。")
    #expect(result.languageCode == "zh")
    #expect(result.segments == [
        TranscriptSegment(
            speaker: nil,
            start: 0.25,
            end: 2.5,
            text: "你好，欢迎使用 WhisperMeet。"
        )
    ])

    let arguments = try String(contentsOf: fixture.argumentsURL, encoding: .utf8)
        .split(separator: "\n")
        .map(String.init)
    #expect(arguments.containsSubsequence(["--model", "large"]))
    #expect(arguments.containsSubsequence(["--model_dir", fixture.modelDirectory.path]))
    #expect(arguments.containsSubsequence(["--task", "transcribe"]))
    #expect(arguments.containsSubsequence(["--language", "Chinese"]))
    #expect(arguments.containsSubsequence(["--initial_prompt", "WhisperMeet, 客户成功"]))
    #expect(arguments.containsSubsequence(["--carry_initial_prompt", "True"]))
    #expect(arguments.containsSubsequence(["--output_format", "json"]))
}

@Test("Every pinned meeting language is stored as a code the app's language checks recognise (F535)")
func everyPinnedMeetingLanguageIsStoredAsACode() async throws {
    // Derived from the cases, so a language added later is covered without editing this test.
    // `TranscriptLanguageFilter.meetingLanguage` is the reader: with no segments to count it can
    // only answer from the stored code, and it answers nil for a name like "Chinese".
    for language in WhisperLanguage.allCases where language.commandLineValue != nil {
        let fixture = try LocalWhisperFixture()
        defer { fixture.remove() }
        let client = LocalWhisperClient(
            executableURL: fixture.executableURL,
            modelDirectory: fixture.modelDirectory,
            scratchDirectory: fixture.scratchDirectory
        )
        let result = try await client.transcribe(
            recordingAt: fixture.audioURL,
            options: .accuracyFirst(model: .large, language: language)
        )
        #expect(
            TranscriptLanguageFilter.meetingLanguage(languageCode: result.languageCode, segments: []) != nil,
            "a meeting pinned to \(language) was stored as \(String(describing: result.languageCode))"
        )
    }
}

@Test("Automatic detection does not force a language and Turbo remains original-language transcription")
func usesAutomaticLanguageWithTurbo() async throws {
    let fixture = try LocalWhisperFixture()
    defer { fixture.remove() }
    let client = LocalWhisperClient(
        executableURL: fixture.executableURL,
        modelDirectory: fixture.modelDirectory,
        scratchDirectory: fixture.scratchDirectory
    )

    _ = try await client.transcribe(
        recordingAt: fixture.audioURL,
        options: .accuracyFirst(model: .turbo, language: .automatic)
    )

    let arguments = try String(contentsOf: fixture.argumentsURL, encoding: .utf8)
        .split(separator: "\n")
        .map(String.init)
    #expect(arguments.containsSubsequence(["--model", "turbo"]))
    #expect(arguments.containsSubsequence(["--task", "transcribe"]))
    #expect(!arguments.contains("--language"))
    #expect(!arguments.contains("--initial_prompt"))
}

@Test("A missing local runtime gives an actionable error")
func reportsMissingRuntime() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
    let audioURL = directory.appendingPathComponent("meeting.wav")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try shortReadableWAV().write(to: audioURL)
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = LocalWhisperClient(
        executableURL: directory.appendingPathComponent("missing-whisper"),
        modelDirectory: directory.appendingPathComponent("Models"),
        scratchDirectory: directory.appendingPathComponent("Scratch", isDirectory: true)
    )

    await #expect(throws: LocalWhisperError.runtimeNotInstalled) {
        try await client.transcribe(recordingAt: audioURL)
    }
}

@Test("Local Whisper process failures include the useful diagnostic")
func reportsProcessFailure() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
    let executableURL = directory.appendingPathComponent("whisper")
    let audioURL = directory.appendingPathComponent("meeting.wav")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try shortReadableWAV().write(to: audioURL)
    try makeExecutable(
        at: executableURL,
        script: "#!/bin/zsh\nprint -u2 'model could not load'\nexit 7\n"
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = LocalWhisperClient(
        executableURL: executableURL,
        modelDirectory: directory.appendingPathComponent("Models"),
        // F937: the run folder and its sweep stay inside this test's own directory.
        scratchDirectory: directory.appendingPathComponent("Scratch", isDirectory: true)
    )

    await #expect(throws: LocalWhisperError.processFailed("model could not load")) {
        try await client.transcribe(recordingAt: audioURL)
    }
}

@Test("Whisper's exit-0-no-output failure keeps the alert message short (F511)")
func capsMissingOutputLogInProcessFailedMessage() async throws {
    // openai-whisper's real failure mode: it catches a per-file exception inside its own cli(),
    // prints a traceback (here stood in for by a wall of tqdm-style progress noise), and exits 0
    // without ever writing the JSON output — the "missing output" branch, not the "non-zero exit"
    // branch already covered above. The one useful line sits at the very end.
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
    let executableURL = directory.appendingPathComponent("whisper")
    let audioURL = directory.appendingPathComponent("meeting.wav")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try shortReadableWAV().write(to: audioURL)
    // ~200 KB of blank-padded noise, matching the client's own accumulation cap, plus the one
    // line an engineer actually needs.
    try makeExecutable(
        at: executableURL,
        script: """
        #!/bin/zsh
        for i in {1..4000}; do print '  '; print 'Downloading: 3%|##      | 30M/1.0G'; done
        print 'Skipping meeting.wav due to UnicodeDecodeError'
        exit 0
        """
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = LocalWhisperClient(
        executableURL: executableURL,
        modelDirectory: directory.appendingPathComponent("Models"),
        // F937: the run folder and its sweep stay inside this test's own directory.
        scratchDirectory: directory.appendingPathComponent("Scratch", isDirectory: true)
    )

    do {
        _ = try await client.transcribe(recordingAt: audioURL)
        Issue.record("expected the missing-output branch to throw")
    } catch let LocalWhisperError.processFailed(message) {
        #expect(message.count < 4_500, "message must stay short; was \(message.count) characters")
        #expect(message.contains("Skipping meeting.wav due to UnicodeDecodeError"))
    }
}

@Test("Cancelling transcription terminates the local Whisper process")
func cancelsLocalProcess() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
    let executableURL = directory.appendingPathComponent("whisper")
    let audioURL = directory.appendingPathComponent("meeting.wav")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try shortReadableWAV().write(to: audioURL)
    try makeExecutable(
        at: executableURL,
        script: "#!/bin/zsh\nexec sleep 120\n"
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let client = LocalWhisperClient(
        executableURL: executableURL,
        modelDirectory: directory.appendingPathComponent("Models"),
        // F937: the run folder and its sweep stay inside this test's own directory.
        scratchDirectory: directory.appendingPathComponent("Scratch", isDirectory: true)
    )
    let task = Task {
        try await client.transcribe(recordingAt: audioURL)
    }

    try await Task.sleep(for: .milliseconds(150))
    task.cancel()

    await #expect(throws: CancellationError.self) {
        try await task.value
    }
}

/// F153 — the real helper shells out to **ffmpeg** to decode the recording, and the concern was that
/// cancelling would leave that decoder running. It does not, but only because of behaviour Foundation
/// does not document: `Process` launches the child as its own process-group leader (verified:
/// `getpgid(child) == child`), the grandchild inherits that group, and `terminate()` signals the group
/// rather than the single pid. A raw `kill(childPid, SIGTERM)` — what the ticket assumed the code did —
/// *does* leave the decoder alive, so the margin here is one implementation detail wide.
///
/// This test exists to pin that invariant. If Apple ever changes `Process.terminate()`, or someone
/// swaps it for a direct `kill`, this fails instead of silently orphaning a decoder on every cancel.
/// The stand-in below spawns a long-lived grandchild the way the real helper does; the assertion is
/// about the process *tree*, not about ffmpeg itself.
@Test("Cancelling transcription kills the helper's decoder grandchild, not just the helper (F153)")
func cancelKillsDecoderGrandchild() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
    let executableURL = directory.appendingPathComponent("whisper")
    let audioURL = directory.appendingPathComponent("meeting.wav")
    let pidFile = directory.appendingPathComponent("decoder.pid")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try shortReadableWAV().write(to: audioURL)
    try makeExecutable(
        at: executableURL,
        script: """
        #!/bin/zsh
        sleep 120 &
        print $! > \(pidFile.path)
        exec sleep 120
        """
    )
    defer { try? FileManager.default.removeItem(at: directory) }

    let client = LocalWhisperClient(
        executableURL: executableURL,
        modelDirectory: directory.appendingPathComponent("Models"),
        // F937: the run folder and its sweep stay inside this test's own directory.
        scratchDirectory: directory.appendingPathComponent("Scratch", isDirectory: true)
    )
    let task = Task { try await client.transcribe(recordingAt: audioURL) }

    // Wait for the "decoder" to exist before cancelling. 30 s (it was 10): a precondition, and the
    // loop leaves the moment the pid is readable, so the cap only matters to a slow spawn.
    var decoder: pid_t = -1
    for _ in 0..<600 {
        try? await Task.sleep(for: .milliseconds(50))
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            decoder = pid
            break
        }
    }
    #expect(decoder > 0)
    #expect(kill(decoder, 0) == 0, "the stand-in decoder never started")

    // F645: this used to end with `Date().timeIntervalSince(startedAt) < 20`, the guard against passing
    // for the wrong reason (both stand-ins exit by themselves after 120 s). It compared two durations,
    // and a loaded machine moves either one. The stand-ins still run for 120 s and every wait below is
    // capped at 30 s, so a `transcribe` that has returned, and a decoder that is gone, inside the cap
    // were caused by the cancellation — and a cancel that does nothing fails on a wait, not after two
    // minutes.
    let returned = ReturnFlag()
    Task {
        _ = try? await task.value
        returned.markReturned()
    }
    task.cancel()
    let deadline = SuspendingClock.now + .seconds(30)
    while !returned.hasReturned, SuspendingClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
    }
    let cancelled = returned.hasReturned
    var died = false
    if cancelled {
        for _ in 0..<600 {
            try? await Task.sleep(for: .milliseconds(50))
            if kill(decoder, 0) != 0 { died = true; break }
        }
    }
    // A run that failed must not leave the stand-ins sleeping for two minutes: signal the decoder's
    // whole group (the helper leads it), never our own.
    if !died, decoder > 0 {
        let group = getpgid(decoder)
        if group > 0, group != getpgrp() { _ = killpg(group, SIGKILL) } else { _ = kill(decoder, SIGKILL) }
    }
    try #require(cancelled, "cancelling did not make transcribe() return")
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(died, "the decoder survived cancellation — the process group was not killed")
}

private final class ReturnFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var returned = false
    func markReturned() { lock.withLock { returned = true } }
    var hasReturned: Bool { lock.withLock { returned } }
}

@Test("Cancellation before launch prevents the process from spawning")
func cancellationBeforeLaunch() throws {
    let process = Process()
    let launchProbe = LaunchProbe()
    let controller = ProcessCancellationController(
        process: process,
        willRun: { launchProbe.recordLaunchAttempt() }
    )

    controller.cancel()

    #expect(throws: CancellationError.self) {
        try controller.runUnlessCancelled()
    }
    #expect(launchProbe.launchAttempts == 0)
}

@Test("Cancellation during the launch handoff terminates the spawned process")
func cancellationDuringLaunchHandoff() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WhisperMeetLaunchRaceTests-\(UUID().uuidString)", isDirectory: true)
    let executableURL = directory.appendingPathComponent("worker")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try makeExecutable(at: executableURL, script: "#!/bin/zsh\nexec sleep 120\n")
    defer { try? FileManager.default.removeItem(at: directory) }

    let process = Process()
    process.executableURL = executableURL
    let barrier = LaunchBarrier()
    let controller = ProcessCancellationController(
        process: process,
        willRun: { barrier.pauseInsideLaunchLock() }
    )
    let launchTask = Task.detached { try controller.runUnlessCancelled() }
    barrier.waitUntilLaunchLockEntered()
    let cancelTask = Task.detached {
        barrier.recordCancellationAttempt()
        controller.cancel()
    }
    barrier.waitUntilCancellationAttempted()
    barrier.allowLaunch()

    try await launchTask.value
    await cancelTask.value
    // Poll for the reaped child instead of the blocking `process.waitUntilExit()`: the process was
    // launched on a *different* cooperative thread (the detached launch task), and waitUntilExit()
    // spins a run loop on this thread that the child's termination wake-up never reaches — a wedge
    // under suite load (the same F115 hazard the production `run()` paths dodge via armedExitStream).
    try await pollUntil("the child to be reaped") { !process.isRunning }
}

private struct LocalWhisperFixture {
    let directory: URL
    let executableURL: URL
    let audioURL: URL
    let modelDirectory: URL
    let argumentsURL: URL
    /// Where the client's run folders go (F937): under this fixture, never the real `$TMPDIR`, whose
    /// dead-pid run folders every run sweeps.
    let scratchDirectory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WhisperMeetTests-\(UUID().uuidString)", isDirectory: true)
        executableURL = directory.appendingPathComponent("whisper")
        audioURL = directory.appendingPathComponent("meeting.wav")
        modelDirectory = directory.appendingPathComponent("Models", isDirectory: true)
        scratchDirectory = directory.appendingPathComponent("Scratch", isDirectory: true)
        argumentsURL = audioURL.appendingPathExtension("arguments")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try shortReadableWAV().write(to: audioURL)

        // F535: the JSON's `language` is what openai-whisper really writes — the `--language` value
        // exactly as passed (20250625 `transcribe.py:159`, returned at `:513`), or a detected code
        // when none was. This stub used to answer "zh" whatever it was asked, which is the same
        // wrong assumption the client made, so the test could not see the client store "Chinese".
        let script = #"""
        #!/bin/zsh
        set -euo pipefail
        audio="$1"
        shift
        printf '%s\n' "$@" > "${audio}.arguments"
        output_dir=""
        language="zh"
        while (( $# > 0 )); do
          case "$1" in
            --output_dir) output_dir="$2"; shift ;;
            --language) language="$2"; shift ;;
          esac
          shift
        done
        mkdir -p "$output_dir"
        printf '{"text":"你好，欢迎使用 WhisperMeet。","language":"%s","segments":[{"start":0.25,"end":2.5,"text":"你好，欢迎使用 WhisperMeet。"}]}' "$language" > "$output_dir/meeting.json"
        """#
        try makeExecutable(at: executableURL, script: script)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private func makeExecutable(at url: URL, script: String) throws {
    try Data(script.utf8).write(to: url)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: url.path
    )
}

private final class LaunchProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0

    var launchAttempts: Int { lock.withLock { attempts } }

    func recordLaunchAttempt() {
        lock.withLock { attempts += 1 }
    }
}

private final class LaunchBarrier: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let cancellationAttempted = DispatchSemaphore(value: 0)
    private let proceed = DispatchSemaphore(value: 0)

    func pauseInsideLaunchLock() {
        entered.signal()
        proceed.wait()
    }

    func waitUntilLaunchLockEntered() { entered.wait() }
    func recordCancellationAttempt() { cancellationAttempted.signal() }
    func waitUntilCancellationAttempted() { cancellationAttempted.wait() }
    func allowLaunch() { proceed.signal() }
}

private extension Array where Element: Equatable {
    func containsSubsequence(_ subsequence: [Element]) -> Bool {
        guard !subsequence.isEmpty, subsequence.count <= count else { return false }
        return indices.dropLast(subsequence.count - 1).contains { start in
            Array(self[start..<(start + subsequence.count)]) == subsequence
        }
    }
}

// F1099 — openai-whisper 20250625 accepts a title-cased language name for `--language`
// (`transcribe.py:538`: `sorted([k.title() for k in TO_LANGUAGE_CODE.keys()])`), and "german",
// "french" and "italian" are keys of `TO_LANGUAGE_CODE` (`tokenizer.py:13,17,26` map de/fr/it).
@Test("A German, French or Italian meeting is sent to Whisper with that language pinned (F1099)")
func pinsGermanFrenchAndItalianForWhisper() async throws {
    for (language, name, code) in [
        (WhisperLanguage.german, "German", "de"), (.french, "French", "fr"), (.italian, "Italian", "it"),
    ] {
        let fixture = try LocalWhisperFixture()
        defer { fixture.remove() }
        let client = LocalWhisperClient(
            executableURL: fixture.executableURL,
            modelDirectory: fixture.modelDirectory,
            scratchDirectory: fixture.scratchDirectory
        )
        let result = try await client.transcribe(
            recordingAt: fixture.audioURL,
            options: .accuracyFirst(model: .large, language: language)
        )
        let arguments = try String(contentsOf: fixture.argumentsURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(arguments.containsSubsequence(["--language", name]))
        #expect(arguments.containsSubsequence(["--task", "transcribe"]), "never translate")
        #expect(result.languageCode == code)
    }
}
