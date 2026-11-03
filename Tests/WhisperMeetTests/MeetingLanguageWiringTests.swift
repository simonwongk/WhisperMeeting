import Foundation
import Testing
@testable import WhisperCore
@testable import WhisperMeet

// F1099 — German, French and Italian are meeting languages. The `WhisperMeet` target has no
// view-render harness (F174), so the pickers are checked as source, comments stripped (F285).
// German, French and Italian are meeting languages only. The meeting picker lists every case;
// the dictation picker lists `dictationCases`, whose refinement is written for English and Mandarin.
@Test("Settings offers every language for meetings and only dictation's three for dictation (F1099)")
func settingsOffersMeetingLanguagesToMeetingsOnly() throws {
    let source = try SourceAssertion.uncommentedSource("Sources/WhisperMeet/ContentView.swift")
    let meeting = try #require(source.range(of: "Picker(\"Meeting language\", selection: $model.selectedLanguage)"))
    #expect(source[meeting.upperBound...].prefix(120).contains("WhisperLanguage.allCases"))
    let dictation = try #require(source.range(of: "Picker(\"Language\", selection: $dictation.language)"))
    #expect(source[dictation.upperBound...].prefix(120).contains("WhisperLanguage.dictationCases"))
}

// F1099: the stored dictation language is read back only if dictation offers it. Nothing in this build
// writes a meeting-only language there, but a hand-edited or future value must not pin dictation to a
// language its refinement cannot name.
@MainActor
@Test("A stored meeting-only language is read back as Automatic for dictation (F1099)")
func aMeetingOnlyLanguageIsNotADictationLanguage() throws {
    let suite = testSuiteName()
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("F1099-dictation-language-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    func load(_ stored: String) -> WhisperLanguage {
        defaults.set(stored, forKey: "dictationLanguage")
        return DictationController(
            defaults: defaults,
            engine: FixedTextDictationEngine(text: "x"),
            recorder: FakeDictationRecorder(outputURL: directory.appendingPathComponent("c.wav")),
            overlay: SilentDictationOverlay(),
            hotkeyMonitor: FakeHotkeyMonitor(),
            logStore: DictationLogStore(directory: directory),
            refiner: FakeRefiner(),
            textInjector: isolatedTextInjector(),
            activateOnInit: false
        ).language
    }
    #expect(load(WhisperLanguage.german.rawValue) == .automatic)
    #expect(load(WhisperLanguage.italian.rawValue) == .automatic)
    #expect(load(WhisperLanguage.chinese.rawValue) == .chinese)
    #expect(load(WhisperLanguage.english.rawValue) == .english)
}
