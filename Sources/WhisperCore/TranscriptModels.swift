import Foundation

public enum WhisperModel: String, Codable, CaseIterable, Sendable, Hashable {
    case large
    case turbo

    public var displayName: String {
        switch self {
        case .large: "Large — best accuracy"
        case .turbo: "Turbo — much faster"
        }
    }
}

public enum MeetingTranscriptionEngine: String, Codable, CaseIterable, Sendable, Hashable {
    case whisperLarge = "large"
    case whisperTurbo = "turbo"
    case qwenBalanced = "qwen3-asr-1.7b-8bit"

    public var displayName: String {
        switch self {
        case .whisperLarge: "Whisper Large — best-established"
        case .whisperTurbo: "Whisper Turbo — fast"
        case .qwenBalanced: "Qwen3-ASR 1.7B — fast + accurate"
        }
    }

    /// The engine's bare name, for use inside a sentence. `displayName` carries a trailing
    /// qualifier ("Whisper Large — best-established") that reads badly mid-message (F262).
    public var shortDisplayName: String {
        switch self {
        case .whisperLarge: "Whisper Large"
        case .whisperTurbo: "Whisper Turbo"
        case .qwenBalanced: "Qwen3-ASR"
        }
    }

    public var whisperModel: WhisperModel? {
        switch self {
        case .whisperLarge: .large
        case .whisperTurbo: .turbo
        case .qwenBalanced: nil
        }
    }

    public var isSupportedOnCurrentMac: Bool {
        switch self {
        case .whisperLarge, .whisperTurbo:
            return true
        case .qwenBalanced:
            #if arch(arm64)
            return true
            #else
            return false
            #endif
        }
    }

    public static var availableCases: [Self] {
        allCases.filter(\.isSupportedOnCurrentMac)
    }
}

/// The two engines suitable for short, latency-sensitive push-to-talk clips. This is intentionally
/// separate from meeting selection: Quick Dictation never offers Whisper Large, and changing one
/// workflow's preference must not silently change the other.
public enum DictationTranscriptionEngine: String, Codable, CaseIterable, Sendable, Hashable {
    case whisperTurbo = "turbo"
    case qwenBalanced = "qwen3-asr-1.7b-8bit"

    public var displayName: String {
        switch self {
        case .whisperTurbo: "Whisper Turbo"
        case .qwenBalanced: "Qwen3-ASR 1.7B"
        }
    }

    /// Whisper exposes `initial_prompt`; the current Qwen MLX API does not. Keeping the capability
    /// explicit prevents the UI from promising vocabulary guidance that the selected engine ignores.
    public var supportsVocabularyPrompt: Bool {
        self == .whisperTurbo
    }

    public var isSupportedOnCurrentMac: Bool {
        switch self {
        case .whisperTurbo:
            return true
        case .qwenBalanced:
            #if arch(arm64)
            return true
            #else
            return false
            #endif
        }
    }

    public static var availableCases: [Self] {
        allCases.filter(\.isSupportedOnCurrentMac)
    }
}

/// A language a meeting can be pinned to, or automatic detection.
///
/// German, French and Italian are meeting languages since F1099. Both engines take them: openai-whisper
/// 20250625 accepts the title-cased name for `--language` (`transcribe.py:538`), and the installed
/// Qwen3-ASR model and forced aligner list all three in `support_languages`. Dictation offers only
/// `dictationCases`. The raw values are persisted as `MeetingRecord.requestedLanguage` and in Settings,
/// and a build that does not know one reads it as `.automatic` (`init(storedRequestedLanguage:)`), so
/// adding a case is safe in both directions.
public enum WhisperLanguage: String, Codable, CaseIterable, Sendable, Hashable {
    case automatic
    case english
    case chinese
    case german
    case french
    case italian

    /// The languages dictation offers. Its refinement prompt, filler words and Chinese-script handling
    /// are written for English and Mandarin, so it does not offer a language it cannot refine (F1099).
    public static let dictationCases: [WhisperLanguage] = [.automatic, .english, .chinese]

    public var displayName: String {
        switch self {
        case .automatic: "Detect automatically"
        case .english: "English"
        case .chinese: "Chinese (Mandarin)"
        case .german: "German"
        case .french: "French"
        case .italian: "Italian"
        }
    }

    /// What a sentence calls this language — "Mandarin", as the app's advisories say, not the picker's
    /// "Chinese (Mandarin)". Nil for automatic, which names no language.
    public var spokenName: String? {
        switch self {
        case .automatic: nil
        case .chinese: "Mandarin"
        case .english, .german, .french, .italian: displayName
        }
    }

    /// The script this language is written in, as the app's script checks tell them apart: Han
    /// characters, or anything else (`TranscriptLanguage.english` is "not Han"). Nil for automatic.
    public var script: TranscriptLanguage? {
        switch self {
        case .automatic: nil
        case .chinese: .chinese
        case .english, .german, .french, .italian: .english
        }
    }

    public var commandLineValue: String? {
        switch self {
        case .automatic: nil
        case .english: "English"
        case .chinese: "Chinese"
        case .german: "German"
        case .french: "French"
        case .italian: "Italian"
        }
    }

    /// The ISO 639-1 code a transcript in this language is stored and compared under: what the Qwen
    /// meeting helper reports, what `lang:` searches for and what `DictationRefinePrompt` keys on.
    /// Nil for automatic, which names no language.
    public var isoCode: String? {
        switch self {
        case .automatic: nil
        case .english: "en"
        case .chinese: "zh"
        case .german: "de"
        case .french: "fr"
        case .italian: "it"
        }
    }

    /// A language as an engine reported it, as the ISO 639-1 code the app compares on (F447, F535).
    ///
    /// A pinned language is sent to every engine as `commandLineValue`, and the engines hand that
    /// same string back as the result's language: openai-whisper returns `decode_options["language"]`
    /// unchanged (20250625, `transcribe.py:159`, returned at `:513`), mlx-whisper copies
    /// `options.language` (0.4.3, `decoding.py:558`), and the Qwen dictation helper echoes its
    /// request. Detected languages arrive as codes already and pass through unchanged, as does
    /// anything the app never sends. Matched against `allCases`, so a language added later maps
    /// without a second table to keep in step.
    public static func code(forReported reported: String?) -> String? {
        guard let reported else { return nil }
        let pinned = allCases.first {
            $0.commandLineValue?.caseInsensitiveCompare(reported) == .orderedSame
        }
        return pinned?.isoCode ?? reported
    }
}

public struct LocalTranscriptionOptions: Sendable, Equatable {
    public let model: WhisperModel
    public let language: WhisperLanguage
    public let keyterms: [String]

    public static func accuracyFirst(
        model: WhisperModel = .large,
        language: WhisperLanguage = .automatic,
        keyterms: [String] = []
    ) -> Self {
        Self(model: model, language: language, keyterms: keyterms)
    }
}

/// Live progress of a local Whisper run, derived from the CLI's own output. `fractionCompleted`
/// and `estimatedSecondsRemaining` are populated once the CLI starts reporting a progress bar;
/// before that they are `nil` and the UI shows an indeterminate indicator.
public struct LocalTranscriptionProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        /// The app has spawned the process but Whisper has not reported anything yet.
        case preparing
        /// Whisper is loading a model that already exists on disk.
        case loadingModel
        /// Whisper is downloading a model for the first time (only on first use of a model).
        case downloadingModel
        /// Whisper is transcribing audio.
        case transcribing
    }

    public var phase: Phase
    public var fractionCompleted: Double?
    public var estimatedSecondsRemaining: TimeInterval?

    public init(
        phase: Phase,
        fractionCompleted: Double? = nil,
        estimatedSecondsRemaining: TimeInterval? = nil
    ) {
        self.phase = phase
        self.fractionCompleted = fractionCompleted.map { min(1, max(0, $0)) }
        self.estimatedSecondsRemaining = estimatedSecondsRemaining.map { max(0, $0) }
    }

    public static let preparing = LocalTranscriptionProgress(phase: .preparing)
    public static let loadingModel = LocalTranscriptionProgress(phase: .loadingModel)
    public static let transcribing = LocalTranscriptionProgress(phase: .transcribing)
}

public struct TranscriptSegment: Codable, Sendable, Equatable, Identifiable {
    public var id: String {
        "\(speaker ?? "")-\(start ?? -1)-\(end ?? -1)-\(text)"
    }

    public var speaker: String?
    public var start: Double?
    public var end: Double?
    public var text: String

    /// Whisper per-segment confidence metrics, retained for quality review.
    /// `nil` on transcripts produced before this feature (and on the dictation path);
    /// consumers treat a segment without metrics as *unscored*, never as flagged.
    public var avgLogprob: Double?
    public var noSpeechProb: Double?
    public var compressionRatio: Double?

    public init(
        speaker: String?,
        start: Double?,
        end: Double?,
        text: String,
        avgLogprob: Double? = nil,
        noSpeechProb: Double? = nil,
        compressionRatio: Double? = nil
    ) {
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.avgLogprob = avgLogprob
        self.noSpeechProb = noSpeechProb
        self.compressionRatio = compressionRatio
    }
}

public enum TranscriptFormatter {
    /// Renders segments as one line per segment, each prefixed with an `MM:SS` timestamp.
    public static func timestamped(_ segments: [TranscriptSegment]) -> String {
        timestamped(segments, stamp: timestamp)
    }

    /// `segments` as a build before F287 (`9bfd595`, 2026-09-17) wrote them, every start rounded
    /// down (`legacyTimestamp`). Only ever compared with stored text, never written (F873).
    static func legacyTimestamped(_ segments: [TranscriptSegment]) -> String {
        timestamped(segments, stamp: legacyTimestamp)
    }

    private static func timestamped(_ segments: [TranscriptSegment], stamp: (Double) -> String) -> String {
        segments
            .map { segment -> String in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let start = segment.start else { return text }
                return "\(stamp(start))  \(text)"
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Whether `transcriptText` has diverged from what the Whisper `segments` render to — i.e. the
    /// user edited it. Once true, segment-derived overlays (quality flags, marker context) no longer
    /// describe the shown text and should be dropped. False when there are no segments to compare
    /// against.
    ///
    /// Empty (or whitespace-only) text over segments that render to something IS an edit: the user
    /// cleared the transcript (F837). This used to return false for empty text, so the strongest
    /// redaction there is read as "unedited" — Ask cited the original lines, a new summary quoted
    /// them, notes.md carried them as marker context, and the line tools rebuilt the text from them.
    /// "Never transcribed" is told apart by having no segments, not by the text: the only write that
    /// leaves segments under empty text is the editor's (`MeetingStore.editTranscript`).
    ///
    /// Text that matches the segments as a build before F287 rendered them — every start rounded
    /// down — is not an edit either (F873). F287 (`9bfd595`, 2026-09-17) made `timestamp` round to
    /// the nearest second, but a meeting transcribed before then keeps the text it was written with,
    /// so a line starting at 30.7 s reads "00:30" in it and "00:31" in today's rendering. Comparing
    /// only with today's rendering called every such untouched meeting hand-edited — its quality
    /// flags hidden, its Improve tools refused, and Ask reading its lines instead of its segments.
    /// The stored text is never rewritten to today's format; both renderings are accepted instead.
    public static func isEdited(transcriptText: String, segments: [TranscriptSegment]) -> Bool {
        guard !segments.isEmpty else { return false }
        let shown = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard shown != timestamped(segments).trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return shown != legacyTimestamped(segments).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the text already begins (on its first non-empty line) with an `MM:SS` prefix.
    public static func isTimestamped(_ text: String) -> Bool {
        guard let firstLine = text
            .split(whereSeparator: \.isNewline)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return false
        }
        return String(firstLine).range(
            of: #"^\s*\d{1,3}:\d{2}(:\d{2})?\s"#,
            options: .regularExpression
        ) != nil
    }

    /// Whole seconds, clamped in Double space BEFORE the conversion (F287).
    ///
    /// `Int(Double)` traps rather than saturating, so `max(0, Int(seconds))` — which is what these
    /// two formatters did — never gets to clamp anything: the conversion crashes first. `isFinite`
    /// is not the guard either, because 1e30 is perfectly finite and still far past `Int.max`.
    ///
    /// This is reachable from a *decodable* index, which is what makes it worse than the cases F250
    /// and F187 handle. `MeetingRecord.duration` is a plain `Double`, so a corrupt or hand-edited
    /// `meetings.json` carrying `1e30` decodes cleanly, reports `.complete` health, and then takes
    /// the app down while it draws the sidebar. Lenient decoding cannot help: the value decoded
    /// fine. Same shape as the three F287 siblings in the capture path, where a 30-second cap was
    /// applied after the conversion it was meant to bound.
    ///
    /// A clamped value is deliberately still formatted as a duration rather than as an error. The
    /// index said something impossible and nothing here can know what was meant; showing an
    /// implausibly long time is honest about that, and showing a small one would not be.
    private static func wholeSeconds(_ seconds: Double) -> Int {
        // 1e15 seconds is ~31 million years — beyond any real recording, and far enough inside
        // `Int.max` that the arithmetic below cannot overflow either. Picking the cap in Double
        // space is the whole point: `Double(Int.max)` is not exactly representable, so comparing
        // against it is its own trap waiting to happen.
        // The conversion goes through `Int(saturating:)` (F287's shared helper) rather than a
        // second local implementation of the same clamp — one of a matched pair being fixed alone
        // is the F278/F282 failure, and this file had the pair's other half.
        //
        // The 1e15 cap stays on top of it, and is this formatter's own concern rather than the
        // conversion's: `Int.max` seconds would print an hour field of 2.5 quintillion, and the
        // cap also guarantees the `/ 3600` arithmetic below has headroom. ~31 million years is
        // already unmistakably absurd to a reader.
        // Both bounds explicit. Delegating the conversion dropped the negative floor the old
        // `guard seconds > 0` provided — `Int(saturating:)` saturates at the type's bounds, which
        // is its job, and says nothing about what a *duration* may be. Caught by the assertion that
        // a clamped value still reads as a duration, which printed "0:-5".
        return max(0, min(Int(saturating: seconds), 1_000_000_000_000_000))
    }

    public static func timestamp(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds)
        // `%02ld` for the same reason as `clock` below: the minute field here is unbounded, because
        // this format has no hours component at all.
        return String(format: "%02ld:%02d", total / 60, total % 60)
    }

    /// `timestamp` as it was before F287: whole seconds rounded DOWN, so 30.7 s reads "00:30" where
    /// `timestamp` now says "00:31" (F873). Text stored by those builds is written this way, and is
    /// compared with it, never rewritten. Through the same clamp as `timestamp`, so it cannot trap
    /// where the original `max(0, Int(seconds))` did.
    static func legacyTimestamp(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds.rounded(.down))
        return String(format: "%02ld:%02d", total / 60, total % 60)
    }

    /// A duration as `M:SS`, or `H:MM:SS` once it reaches an hour.
    public static func clock(_ seconds: Double) -> String {
        let total = wholeSeconds(seconds)
        let secs = total % 60
        let minutes = (total / 60) % 60
        let hours = total / 3600
        // `%ld`, not `%d`: `String(format:)` reads `%d` as 32-bit off the varargs list, so an hour
        // count past `Int32.max` wraps to a negative number. Found by the clamp test above, which
        // printed "-1395096463:46:40" for a clamped value — the trap was fixed and the formatting
        // was still wrong, one layer down. `%ld` matches `Int`'s width on every platform this ships
        // to. Minutes and seconds stay `%02d` because they are always 0-59.
        return hours > 0
            ? String(format: "%ld:%02d:%02d", hours, minutes, secs)
            : String(format: "%ld:%02d", minutes, secs)
    }

    /// Removes a leading `MM:SS`/`H:MM:SS` timestamp from each line, for a clean plain-text export.
    public static func stripTimestamps(_ text: String) -> String {
        text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                String(line).replacingOccurrences(
                    of: #"^\s*\d{1,3}:\d{2}(:\d{2})?\s+"#,
                    with: "",
                    options: .regularExpression
                )
            }
            .joined(separator: "\n")
    }
}

public struct TranscriptionResult: Sendable, Equatable {
    public let id: String
    public let text: String
    /// An ISO 639-1 code whenever the engine named a language the app pins ("en", "zh"), because
    /// `init` normalises through `WhisperLanguage.code(forReported:)` (F535). openai-whisper writes
    /// a pinned language back as the name it was passed, and this value becomes the meeting's
    /// stored `languageCode`, which `lang:` search and the language filter compare as a code — so
    /// doing it here means no engine can store a name.
    public let languageCode: String?
    public let audioDuration: Double?
    public let confidence: Double?
    public let segments: [TranscriptSegment]
    /// A plain-language note when timestamp alignment was unavailable but the complete text was
    /// preserved. Surfaced through the result (not an OSLog side effect) so callers/tests can observe
    /// it and the UI can explain it (F28). `nil` on the Whisper path.
    public let alignmentWarning: String?

    public init(
        id: String,
        text: String,
        languageCode: String?,
        audioDuration: Double?,
        confidence: Double?,
        segments: [TranscriptSegment],
        alignmentWarning: String? = nil
    ) {
        self.id = id
        self.text = text
        self.languageCode = WhisperLanguage.code(forReported: languageCode)
        self.audioDuration = audioDuration
        self.confidence = confidence
        self.segments = segments
        self.alignmentWarning = alignmentWarning
    }
}
