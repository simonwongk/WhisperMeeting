import Foundation

/// Post-transcription language checks supporting the "original language only, never translation"
/// invariant on the Qwen path (F32).
///
/// The *structural* guarantee is in the model, not here: Qwen3-ASR is transcription-only —
/// mlx-audio 0.3.1's `Qwen3ASR.generate(language:)` uses the language solely to build an ASR prompt
/// (`…/mlx_audio/stt/models/qwen3_asr/qwen3_asr.py:861`, `"…language {lang_name}<asr_text>"`) and
/// exposes no `translate` task, so translation cannot occur (verified empirically: forcing
/// `--language English` on a Mandarin clip still returns Mandarin text). This type does not add
/// structural enforcement; it is a lightweight **heuristic advisory** that runs after transcription
/// and changes nothing about the transcript or recording. It catches the residual risk — a
/// wrong-language *recognition* when the user pins a language the audio was not in, or a future
/// upstream change — by comparing the produced text's dominant script against the pinned language.
///
/// Scope and limits (see the F32 log): it only fires when the user has **explicitly** selected a
/// language. It compares scripts, Han characters or not, so a German, French or Italian pin (F1099)
/// is checked only against Mandarin text — German read back as English passes, because nothing here
/// can tell two Latin-script languages apart. Under `.automatic` (the default) it cannot fire — the
/// only label available is the helper's own `detected_language_code`, which is derived from this
/// same text by this same majority rule, so cross-checking it would be circular. Auto-mode language
/// fidelity therefore rests on the model plus the real-clip corpus evidence, not on this check.
public enum TranscriptLanguage: Sendable, Equatable {
    case english
    case chinese

    /// The dominant script of a transcript, or `nil` when there is no scorable text. Mirrors the
    /// Qwen helper's `detected_language_code` / `_cjk_is_majority` majority rule
    /// (`Scripts/qwen_transcribe.py`) **by token, not by character (F296, F468)**: each CJK
    /// ideograph (`U+3400…U+9FFF`) counts once, and each run of alphanumeric characters — however
    /// long the run — counts once, so a mostly-English sentence that mentions one Chinese term is
    /// still English (F41 parity), and a Mandarin sentence carrying one long English loanword is
    /// still Mandarin (F296 parity) rather than the loanword's letters outvoting the Chinese words.
    ///
    /// This used to count non-whitespace *characters*, which F296 found disagreed with the Python
    /// helper on exactly the code-switched sentences it fixed there — `test_a_code_switched_
    /// mandarin_sentence_is_zh` in `Scripts/tests/test_qwen_transcribe.py` calls
    /// `"这个 bug 已经 fix 了，可以 merge 了。"` "zh"; the character rule called it `.english`. Pinned
    /// against the Python helper directly by `swiftLanguageMajorityMatchesThePythonHelper`
    /// (`Tests/WhisperCoreTests/LanguageConsistencyTests.swift`) so the two cannot drift again
    /// unnoticed.
    public static func dominant(of text: String) -> TranscriptLanguage? {
        var cjk = 0
        var other = 0
        var inLatinRun = false
        var sawNonWhitespace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                inLatinRun = false
                continue
            }
            sawNonWhitespace = true
            if scalar.value >= 0x3400 && scalar.value <= 0x9FFF {
                cjk += 1
                inLatinRun = false
                continue
            }
            if CharacterSet.alphanumerics.contains(scalar) {
                // One token per run, so a long loanword does not outvote several Chinese words —
                // matching `_cjk_is_majority`'s `in_latin_run` exactly, apostrophe quirk included:
                // punctuation (including `'`) is neither script and always ends a run.
                if !inLatinRun {
                    other += 1
                    inLatinRun = true
                }
                continue
            }
            inLatinRun = false
        }
        guard sawNonWhitespace else { return nil }
        return cjk * 2 > (cjk + other) ? .chinese : .english
    }
}

extension WhisperLanguage {
    /// The language to pin a later pass over part of a meeting to, from the `requestedLanguage` the
    /// meeting stored (F471): the pin its own transcription ran under, or `.automatic` for a meeting
    /// that ran under Automatic, was transcribed before the field existed (nil), or names a language
    /// this build cannot pin — an unknown raw value is detected, never guessed at.
    ///
    /// This is the only thing a per-segment re-run may pin on. It is deliberately not derived from
    /// `languageCode`: under Automatic that is the detected majority language, and pinning it forces
    /// the majority language onto a minority-language line of a code-switched meeting — Whisper gets
    /// `--language Chinese`, Qwen's prompt gets `language Chinese`, and the line comes back in the
    /// wrong language with nothing said. That is the mistranslation this ticket is about.
    public init(storedRequestedLanguage raw: String?) {
        self = raw.flatMap(WhisperLanguage.init(rawValue:)) ?? .automatic
    }

    /// The language a meeting's transcript came back in, read back from the `languageCode` it stored
    /// (F471). Keys the re-run advisory only — never the re-run's pin, which is
    /// `init(storedRequestedLanguage:)` above — so a line that comes back in the other script is
    /// still reported for a meeting that was detected rather than pinned.
    ///
    /// The stored value is what the engine returned, spelled either way: Whisper has stored an ISO
    /// code ("en", "zh") or a name ("English", "Chinese"); Qwen's helper stores the code. Both map,
    /// and which spelling means what is not read into — nothing here depends on it. Anything else —
    /// nil, empty, or a language this app does not offer — is `.automatic`, and the advisory stays
    /// silent. Matched against `allCases`, so German, French and Italian (F1099) map without a second
    /// table to keep in step.
    public init(storedLanguageCode code: String?) {
        guard let code, !code.isEmpty else {
            self = .automatic
            return
        }
        self = WhisperLanguage.allCases.first { language in
            [language.isoCode, language.commandLineValue].contains {
                $0?.caseInsensitiveCompare(code) == .orderedSame
            }
        } ?? .automatic
    }
}

public enum LanguageConsistency {
    /// An advisory when a re-transcribed segment reads as the other language from the one its
    /// meeting's transcript came back in, or nil (F471).
    ///
    /// **Advisory, not a refusal, and deliberately so.** `meetingLanguage` is the language the
    /// transcript came back in (`languageCode`), whether the meeting was pinned or detected — not
    /// the re-run's pin, which is `requestedLanguage` and is `.automatic` for most meetings. Under
    /// a pin, a line that still comes back in the other script is one where the audio won over the
    /// pin; under Automatic the re-run detected for itself, and a line in the other script is a
    /// switch the audio really has or a misdetection over a short clip. Either way the user should
    /// look, and in a meeting that switches language it is the faithful reading — refusing would
    /// throw exactly those lines away. What this cannot catch is the opposite case, a model that
    /// obeyed a pin and translated; no script check can, because the translation reads as the
    /// pinned language. That is why the re-run pins only what the meeting's own run pinned.
    ///
    /// Worded without F32's "You selected …": nobody selected this language for this re-run, it
    /// came from the meeting.
    ///
    /// Names the meeting's own language — "French", not the script's "English" (F1099).
    public static func segmentRerunWarning(meetingLanguage: WhisperLanguage, replacementText: String) -> String? {
        guard let expected = meetingLanguage.script, let expectedName = meetingLanguage.spokenName,
              let actual = TranscriptLanguage.dominant(of: replacementText), actual != expected else { return nil }
        return "The re-transcribed line reads as \(displayName(actual)), but this meeting was transcribed as "
            + "\(expectedName). Check the new line against the audio — the recording is unchanged."
    }

    private static func displayName(_ language: TranscriptLanguage) -> String {
        language == .chinese ? "Mandarin" : "English"
    }

    /// A plain-language advisory when an explicitly requested language disagrees with the
    /// transcript's dominant script (F32). Returns `nil` for `.automatic` (no user-stated intent to
    /// contradict — see the type doc), when the scripts match, or when the text is empty.
    ///
    /// A German, French or Italian pin (F1099) is checked by script like the others: it is flagged when
    /// the transcript reads as Mandarin, and named as the language the user chose.
    public static func mismatchWarning(requested: WhisperLanguage, transcript: String) -> String? {
        guard let expected = requested.script, let requestedName = requested.spokenName,
              let actual = TranscriptLanguage.dominant(of: transcript), actual != expected else {
            return nil
        }
        let actualName = displayName(actual)
        return "You selected \(requestedName), but this transcript reads as \(actualName). "
            + "The recording is unchanged — re-transcribe with the correct language if the audio was "
            + "\(requestedName)."
    }

    /// An advisory when a summary's language or Chinese script disagrees with its transcript's
    /// (F467 Part 2). Unlike a re-transcription, a summary has no raw fallback the user can already
    /// see beside it, so this is a warning, not the answer/passages refusal `MeetingAnswerPolicy`
    /// can afford — the summary is still shown, with the caveat that it may not be trustworthy.
    ///
    /// Checks language first (a full translation), then script within Chinese (Traditional read
    /// back as Simplified or vice versa) — the same two-question split `MeetingAnswerPolicy.evaluate`
    /// makes for Ask answers, for the same reason: `TranscriptLanguage.dominant` calls both Chinese
    /// scripts "chinese", so a script-only drift would never trip the language check, and
    /// `ScriptDrift.form` answers nil for English, so it would never catch a translation either.
    /// Nil when the transcript has no scorable text, the summary is empty, or the two agree.
    public static func summaryMismatchWarning(transcript: String, summary: MeetingSummary) -> String? {
        let summaryText = ([summary.summary] + summary.keyPoints + summary.actionItems.map(\.text))
            .joined(separator: "\n")
        if let transcriptLanguage = TranscriptLanguage.dominant(of: transcript),
           let summaryLanguage = TranscriptLanguage.dominant(of: summaryText),
           transcriptLanguage != summaryLanguage {
            return "This summary reads as \(displayName(summaryLanguage)), but the transcript reads as "
                + "\(displayName(transcriptLanguage)). Check it against the transcript — the transcript "
                + "is unchanged."
        }
        if let transcriptScript = ScriptDrift.form(of: transcript),
           let summaryScript = ScriptDrift.form(of: summaryText),
           transcriptScript != summaryScript {
            func scriptName(_ form: ChineseScriptForm) -> String {
                form == .traditional ? "Traditional" : "Simplified"
            }
            return "This summary is in \(scriptName(summaryScript)) Chinese characters, but the "
                + "transcript is in \(scriptName(transcriptScript)). Check it against the transcript "
                + "— the transcript is unchanged."
        }
        return nil
    }
}
