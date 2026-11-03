import Foundation

extension TranscriptLanguage {
    /// The name the app uses for this language in a sentence — "Mandarin", as `LanguageConsistency`
    /// already says, not "Chinese".
    public var displayName: String {
        switch self {
        case .english: return "English"
        case .chinese: return "Mandarin"
        }
    }

    /// The language of one transcript line, judged by **words** (F424), or nil when the line has
    /// none or is an exact tie.
    ///
    /// `dominant(of:)` counts characters, which is right for a whole transcript and wrong for one
    /// line: an English word is several letters and a Chinese word one or two characters, so by
    /// characters "我们用 flash card 来复习" is English. Here each CJK ideograph is a word and each
    /// run of other letters is one word. Digits and punctuation are not words, so `操！` is Mandarin
    /// and "2026" is nothing. A tie has no answer rather than a guess, which keeps the line.
    ///
    /// Uses the same ideograph range as `dominant(of:)` and the Qwen helper, so the three agree on
    /// what a Mandarin character is.
    public static func ofLine(_ text: String) -> TranscriptLanguage? {
        var ideographs = 0
        var otherWords = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x3400 && scalar.value <= 0x9FFF {
                ideographs += 1
                inWord = false
            } else if scalar.properties.isAlphabetic {
                if !inWord { otherWords += 1 }
                inWord = true
            } else if inWord, scalar == "'" || scalar == "\u{2019}" {
                // "don't" is one word, not two.
                continue
            } else {
                inWord = false
            }
        }
        guard ideographs != otherWords else { return nil }
        return ideographs > otherWords ? .chinese : .english
    }
}

/// Picks the transcript lines spoken in a language the meeting is not in (F424) — a lecture's
/// side-conversation, typically. It only *picks*: removal is the caller's, after the user has seen
/// the list and confirmed it.
public enum TranscriptLanguageFilter {
    /// The meeting's language: its stored code when it has one ("en", "zh", "zh-CN", "de"), otherwise
    /// the language most of its lines are in. Nil when neither says anything.
    ///
    /// This is a script, as everything in this filter is: a German, French or Italian meeting (F1099)
    /// is `.english`, "not Han", and its other-script lines are the Mandarin ones. What the sheet calls
    /// the meeting is `meetingLanguageName`.
    public static func meetingLanguage(
        languageCode: String?,
        segments: [TranscriptSegment]
    ) -> TranscriptLanguage? {
        if let script = storedLanguage(languageCode)?.script { return script }
        var english = 0
        var chinese = 0
        for segment in segments {
            switch TranscriptLanguage.ofLine(segment.text) {
            case .english: english += 1
            case .chinese: chinese += 1
            case nil: break
            }
        }
        guard english != chinese else { return nil }
        return english > chinese ? .english : .chinese
    }

    /// What to call the meeting's language in a sentence: "German" for a meeting stored as German
    /// (F1099), otherwise the script's own name, as before. Nil exactly when `meetingLanguage` is.
    public static func meetingLanguageName(languageCode: String?, segments: [TranscriptSegment]) -> String? {
        if let name = storedLanguage(languageCode)?.spokenName { return name }
        return meetingLanguage(languageCode: languageCode, segments: segments)?.displayName
    }

    /// The pinnable language a stored code names, reading only its primary subtag ("zh-CN" is "zh").
    /// Codes only, never a name like "Chinese": `everyPinnedMeetingLanguageIsStoredAsACode` (F535) uses
    /// this filter as its oracle precisely because it refuses a name.
    private static func storedLanguage(_ languageCode: String?) -> WhisperLanguage? {
        guard let primary = languageCode?.split(separator: "-").first else { return nil }
        return WhisperLanguage.allCases.first { $0.isoCode?.caseInsensitiveCompare(primary) == .orderedSame }
    }

    /// Indices, in transcript order, of the lines whose language is known and is not `language`.
    /// A line with no language (`TranscriptLanguage.ofLine` is nil) is never picked.
    public static func indices(notIn language: TranscriptLanguage, segments: [TranscriptSegment]) -> [Int] {
        segments.indices.filter { index in
            guard let lineLanguage = TranscriptLanguage.ofLine(segments[index].text) else { return false }
            return lineLanguage != language
        }
    }
}
