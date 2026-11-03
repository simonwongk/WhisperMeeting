import Foundation
import Testing
@testable import WhisperCore

// F1099 — a meeting can be pinned to German, French or Italian as well as English or Mandarin. Both
// engines already take all three: openai-whisper 20250625 builds `--language`'s choices from
// `TO_LANGUAGE_CODE` (`transcribe.py:538`), and the installed Qwen3-ASR model and forced aligner list
// German, French and Italian in their `support_languages`. What was missing is the app side — the
// cases themselves, and every check that named a language by assuming "not Mandarin" meant English.

private let german = "Guten Morgen zusammen. Der Umsatz ist um zwölf Prozent gestiegen."
private let french = "Bonjour à tous. Les ventes ont augmenté de douze pour cent."
private let italian = "Buongiorno a tutti. Le vendite sono cresciute del dodici per cento."
private let mandarin = "这个季度的销售数据看起来很不错。"

@Test("German, French and Italian are meeting languages with the names both engines accept (F1099)")
func germanFrenchAndItalianArePinnable() {
    #expect(WhisperLanguage.german.commandLineValue == "German")
    #expect(WhisperLanguage.french.commandLineValue == "French")
    #expect(WhisperLanguage.italian.commandLineValue == "Italian")
    #expect(WhisperLanguage.german.isoCode == "de")
    #expect(WhisperLanguage.french.isoCode == "fr")
    #expect(WhisperLanguage.italian.isoCode == "it")
    #expect(WhisperLanguage.german.displayName == "German")
    #expect(WhisperLanguage.french.displayName == "French")
    #expect(WhisperLanguage.italian.displayName == "Italian")
    // What an engine hands back for a pin is the name it was sent; the app stores the code.
    #expect(WhisperLanguage.code(forReported: "German") == "de")
    #expect(WhisperLanguage.code(forReported: "french") == "fr")
    #expect(WhisperLanguage.code(forReported: "it") == "it")
}

@Test("Dictation keeps offering only Automatic, English and Mandarin (F1099)")
func dictationKeepsItsThreeLanguages() {
    // The request was for meetings. Dictation's refinement prompt, filler list and Chinese-script
    // handling are written for English and Mandarin, so it does not offer a language it cannot
    // refine.
    #expect(WhisperLanguage.dictationCases == [.automatic, .english, .chinese])
    #expect(Set(WhisperLanguage.allCases).isSuperset(of: WhisperLanguage.dictationCases))
}

@Test("A stored German, French or Italian code or name maps back to that language (F1099)")
func storedCodesMapBackToTheNewLanguages() {
    #expect(WhisperLanguage(storedLanguageCode: "de") == .german)
    #expect(WhisperLanguage(storedLanguageCode: "German") == .german)
    #expect(WhisperLanguage(storedLanguageCode: "FR") == .french)
    #expect(WhisperLanguage(storedLanguageCode: "french") == .french)
    #expect(WhisperLanguage(storedLanguageCode: "it") == .italian)
    #expect(WhisperLanguage(storedLanguageCode: "Italian") == .italian)
    // A language the app does not offer is still nothing, as before.
    #expect(WhisperLanguage(storedLanguageCode: "ja") == .automatic)
    #expect(WhisperLanguage(storedLanguageCode: "es") == .automatic)
    #expect(WhisperLanguage(storedRequestedLanguage: "german") == .german)
    #expect(WhisperLanguage(storedRequestedLanguage: "de") == .automatic, "a code is not a requested language")
}

@Test("A German, French or Italian pin is not flagged when the transcript is in its own script (F1099)")
func latinLanguagePinsAreNotFlaggedForLatinText() {
    #expect(LanguageConsistency.mismatchWarning(requested: .german, transcript: german) == nil)
    #expect(LanguageConsistency.mismatchWarning(requested: .french, transcript: french) == nil)
    #expect(LanguageConsistency.mismatchWarning(requested: .italian, transcript: italian) == nil)
}

@Test("A German pin that comes back Mandarin is flagged, naming German (F1099)")
func latinLanguagePinThatComesBackMandarinNamesTheLanguage() throws {
    let warning = try #require(LanguageConsistency.mismatchWarning(requested: .german, transcript: mandarin))
    #expect(warning.contains("You selected German"))
    #expect(warning.contains("Mandarin"))
    #expect(!warning.contains("English"), "nobody selected English: \(warning)")
}

@Test("A re-run line in a French meeting that reads as Mandarin names French, not English (F1099)")
func segmentRerunAdvisoryNamesTheMeetingsOwnLanguage() throws {
    let warning = try #require(
        LanguageConsistency.segmentRerunWarning(meetingLanguage: .french, replacementText: mandarin)
    )
    #expect(warning.contains("transcribed as French"))
    #expect(!warning.contains("English"), "the meeting was French: \(warning)")
    #expect(LanguageConsistency.segmentRerunWarning(meetingLanguage: .italian, replacementText: italian) == nil)
}

@Test("A German, French or Italian meeting's language is known, and is named for what it is (F1099)")
func theLineFilterKnowsTheNewLanguages() {
    for (code, name) in [("de", "German"), ("fr", "French"), ("it", "Italian"), ("en", "English"), ("zh", "Mandarin")] {
        let language = TranscriptLanguageFilter.meetingLanguage(languageCode: code, segments: [])
        #expect(language != nil, "\(code) was not recognised")
        #expect(TranscriptLanguageFilter.meetingLanguageName(languageCode: code, segments: []) == name)
    }
    // The filter separates scripts. A German meeting's other-script lines are the Mandarin ones.
    let segments = [
        TranscriptSegment(speaker: nil, start: 0, end: 1, text: german),
        TranscriptSegment(speaker: nil, start: 1, end: 2, text: mandarin),
    ]
    let language = TranscriptLanguageFilter.meetingLanguage(languageCode: "de", segments: segments)
    #expect(language.map { TranscriptLanguageFilter.indices(notIn: $0, segments: segments) } == [1])
    // With no code, the name is the script's, as before.
    #expect(TranscriptLanguageFilter.meetingLanguageName(languageCode: nil, segments: segments) == nil)
    #expect(TranscriptLanguageFilter.meetingLanguageName(languageCode: nil, segments: [segments[1]]) == "Mandarin")
}

@Test("An exported German, French or Italian page is tagged with its code, spelled either way (F1099)")
func exportedPagesAreTaggedWithTheNewLanguages() {
    func html(_ code: String) -> String {
        TranscriptExporter.render(.html, TranscriptExportRequest(
            title: "t", languageCode: code, durationSeconds: 0, transcriptText: german, segments: []
        ))
    }
    for (stored, tag) in [("de", "de"), ("German", "de"), ("French", "fr"), ("it", "it"), ("Italian", "it")] {
        #expect(html(stored).contains("<html lang=\"\(tag)\">"), "\(stored)")
    }
}
