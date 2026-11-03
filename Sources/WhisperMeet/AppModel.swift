import AVFoundation
import AppKit
import CoreGraphics
import Combine
import Foundation
import UserNotifications
import WhisperCore

struct RecordingPreflightStatus: Equatable {
    enum Access: Equatable {
        case granted
        case permissionNeeded
        case notGranted
        case denied
        case unavailable
    }

    let microphoneAccess: Access
    let systemAudioAccess: Access
    let microphoneName: String
    let availableStorageBytes: Int64?

    static let checking = RecordingPreflightStatus(
        microphoneAccess: .permissionNeeded,
        systemAudioAccess: .permissionNeeded,
        microphoneName: "Default microphone",
        availableStorageBytes: nil
    )

    static func inspect(storageDirectory: URL) -> RecordingPreflightStatus {
        let microphone = AVCaptureDevice.default(for: .audio)
        let microphoneAccess: Access
        if microphone == nil {
            microphoneAccess = .unavailable
        } else {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                microphoneAccess = .granted
            case .notDetermined:
                microphoneAccess = .permissionNeeded
            case .denied, .restricted:
                microphoneAccess = .denied
            @unknown default:
                microphoneAccess = .denied
            }
        }
        let values = try? storageDirectory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ])
        return RecordingPreflightStatus(
            microphoneAccess: microphoneAccess,
            systemAudioAccess: CGPreflightScreenCaptureAccess() ? .granted : .notGranted,
            microphoneName: microphone?.localizedName ?? "No microphone available",
            availableStorageBytes: values?.volumeAvailableCapacityForImportantUsage
        )
    }
}

@MainActor
final class RecordingMeterViewModel: ObservableObject {
    @Published private(set) var snapshot = RecordingMeterSnapshot.silent

    func update(_ snapshot: RecordingMeterSnapshot) {
        guard self.snapshot != snapshot else { return }
        self.snapshot = snapshot
    }

    func reset() {
        update(.silent)
    }
}

/// Why a per-segment re-run could not slice a clip (F92 audit fixes).
enum SegmentReRunError: LocalizedError {
    case unsupportedRecordingFormat
    case unsupportedAudioLayout
    case unreadableRecording
    /// An import with more than one audio track (F660): its transcription heard every track mixed
    /// (F942), and a slice decoder reads the first track only.
    case severalAudioTracks

    var errorDescription: String? {
        switch self {
        case .unsupportedRecordingFormat:
            return "This recording's format couldn't be decoded, so a single segment can't be re-transcribed in place. Re-transcribe the whole meeting instead."
        case .severalAudioTracks:
            return "This recording has several audio tracks, so a single segment can't be cut from it the way the meeting was transcribed. Re-transcribe the whole meeting instead."
        case .unsupportedAudioLayout:
            return "This recording's audio format couldn't be decoded, so a single segment can't be cut from it. Re-transcribe the whole meeting instead."
        case .unreadableRecording:
            return "The recording could not be read for re-transcription."
        }
    }
}

/// What the speaker-analysis seam needs (F219). Deliberately NOT the `MeetingRecord`: the runtime is
/// handed a path and a duration, never the transcript, the title, the notes, or anything else about
/// the meeting — there is nothing about a person for it to learn from.
struct SpeakerDiarizationRequest: Sendable {
    let meetingID: UUID
    let audioURL: URL
    let durationSeconds: TimeInterval
}

/// Everything the summary's "Not mentioned" note reads (F437). The view keys `.task(id:)` on it, so
/// the note is worked out again exactly when one of these changes, and never because the body ran.
struct SummaryCoverageInput: Equatable, Sendable {
    let summary: MeetingSummary
    let transcript: String
    let terms: [String]
}

/// Everything a view needs to render anonymous speaker labels for one meeting, recomputed from the
/// CURRENT segments (F219). Display only: nothing here is ever written into `TranscriptSegment`,
/// `transcriptText`, or `meetings.json`.
struct SpeakerOverlayPresentation: Sendable, Equatable {
    /// One row per segment, in segment order.
    let rows: [SpeakerOverlayRow]
    /// The distinct clusters actually shown, in first-appearance order — the legend's row order.
    let clusterIDs: [Int]
    /// Cluster id -> the label a person typed for it, for this one meeting.
    let aliases: [Int: String]
    /// The stored analysis was computed against different transcript timings, so no label may be
    /// shown. The result itself is KEPT: the user is told why, and can analyze again.
    let isStale: Bool
    /// Exactly one voice could be told apart. Labelling every row "Speaker 1" is worthless for a real
    /// monologue and actively misleading for a failed separation, and renaming that single cluster
    /// would attribute the other person's words to the name typed — so nothing is labelled and rename
    /// is refused (the F216/F217 single-cluster rule).
    let isSingleCluster: Bool
    /// How many intervals the stored result contains. Zero means the analysis found no speech at all,
    /// which the review surface has to say differently from "one voice" — "a single speaker" would be
    /// a claim about a recording in which nothing was found (F220).
    let turnCount: Int
    /// How many distinct clusters the stored TURNS carry, before the overlay's conservative rule runs.
    /// Two or more of these with an empty `clusterIDs` means voices WERE told apart and no line could
    /// be attributed — which must not be reported as "only one voice", because that is false (F220).
    let distinguishedVoiceCount: Int
    /// A saved result exists but could not be read. Kept distinct from "no result at all" so someone
    /// who already ran an analysis is told their file is unreachable rather than being quietly invited
    /// to run one for the first time (F220).
    let isUnreadable: Bool
}

@MainActor
final class AppModel: ObservableObject {
    private enum EngineAdmissionError: LocalizedError {
        case dictationActive

        var errorDescription: String? {
            switch self {
            case .dictationActive:
                return "Finish the current Quick Dictation before starting a meeting transcription."
            }
        }
    }

    enum RecordingState: Equatable {
        case idle
        case starting
        case recording(startedAt: Date)
        case stopping

        /// Whether a capture is running right now — the phase a restart may act on (F275).
        var isLive: Bool {
            if case .recording = self { return true }
            return false
        }

        /// This phase as `WhisperCore` sees it, for the pure policies that cannot import `AppModel`.
        var policyState: RecordingSleepPolicy.State {
            switch self {
            case .idle: .idle
            case .starting: .starting
            case .recording: .recording
            case .stopping: .stopping
            }
        }
    }

    /// The lifecycle of a disposable "test recording" that verifies both channels before a real
    /// meeting. Kept entirely separate from the recording state machine and the meeting library.
    enum PreflightTestPhase: Equatable {
        case idle
        case recording(secondsRemaining: Int)
        case analyzing
        case result(PreflightReport, playbackURL: URL?)
        case failed(String)
    }

    @Published private(set) var recordingState: RecordingState = .idle
    @Published private(set) var preflightTest: PreflightTestPhase = .idle
    /// Markers dropped during the current recording (offsets from its start). Persisted into the
    /// `MeetingRecord` on stop; discarded on cancel. See `docs/RECORDING_MARKERS.md`.
    @Published private(set) var pendingMarkers: [RecordingMarker] = []
    /// The title being typed for the current recording (F298).
    ///
    /// On the model rather than in `ContentView`'s `@State` because a view-local value exists
    /// nowhere but the view: F258 built a sidecar to survive a crash, ⌘Q or a shutdown, and every
    /// caller wrote its `title` empty because the title had not reached the model yet. Often the
    /// only thing distinguishing two meetings recorded the same afternoon.
    ///
    /// Not `private(set)`: the recording sheet's text field binds to it directly, which is the
    /// point — there is no second copy to keep in step.
    ///
    /// Mirrored to the sidecar from `didSet`, not from a `$recordingTitle` sink. `@Published`
    /// publishes in *willSet*, so a sink that asked `updateRecordingSession` to mirror the property
    /// would write the value the user just replaced — and its first draft did, silently, because the
    /// file it wrote was still well-formed. `didSet` runs after the assignment, needs no observer to
    /// be wired up, and keeps the mirror in the one place that knows the file reflects the model.
    @Published var recordingTitle: String = "" {
        didSet {
            // Per keystroke, but `updateRecordingSession` returns immediately when nothing is
            // recording, so idle typing costs a guard.
            //
            // While recording it is a sidecar read plus a whole-file write, which is exactly the
            // shape the F160 rule exists to keep off a tick — so it is **measured**, not assumed:
            // **269 µs** per read+write with twelve markers, so ~0.27% of main-thread time at ten
            // keystrokes a second. A marker drop already pays the same call; the difference is only
            // that markers are dropped by hand. If that ever stops being true — a much larger
            // sidecar, a pressured filesystem — coalescing the writes is the fix, not dropping them.
            guard oldValue != recordingTitle else { return }
            updateRecordingSession { _ in }
        }
    }
    @Published private(set) var activeMeetingID: UUID?
    @Published private(set) var transcription = TranscriptionQueue()
    @Published private(set) var transcriptionProgress: [UUID: LocalTranscriptionProgress] = [:]
    @Published private(set) var activeSummarizationID: UUID?
    @Published private(set) var hasClaudeAPIKey: Bool = false
    /// Where the Claude API key is read and written (F442). Fixed at construction.
    let claudeKeyStore: ClaudeKeyStore
    @Published private(set) var runtimeExecutableURL: URL?
    /// Whether `runtimeExecutableURL` accepts `--carry_initial_prompt` (F509). `true` whenever no
    /// executable is installed at all — there is nothing to warn about yet, and the "not installed"
    /// state already says what to do. `nil` means "not yet known": `supportsCarryInitialPrompt(at:)`
    /// spawns `whisper --help` and blocks on it for roughly a second (measured against the real
    /// installed executable — see that function's doc comment), so the first probe against a given
    /// executable never runs on the main actor. Until it lands, this is `nil` and every reader
    /// treats that exactly like `false` — omit the vocabulary, show no caveat — never blocking to
    /// find out. `updateVocabularyPromptSupport(for:)` recomputes this from a per-executable cache
    /// (keyed on path + modification date) in `init` and every `refreshRuntime()`, so a discovered
    /// executable is probed once — not once per queued meeting, which is what made
    /// `beginTranscriptionForAllReady()` spawn one blocking subprocess per meeting before this fix.
    @Published private(set) var runtimeSupportsVocabularyPrompt: Bool? = true
    /// Per-executable memo for `runtimeSupportsVocabularyPrompt`, keyed so a replaced binary at the
    /// same path (a "Repair or Update") is re-probed rather than trusting a stale answer forever.
    private struct CarryInitialPromptCacheKey: Hashable {
        let path: String
        let modificationDate: Date?
    }
    private var carryInitialPromptCache: [CarryInitialPromptCacheKey: Bool] = [:]
    /// Keys with a probe already in flight, so N calls to `refreshRuntime()` for the same
    /// executable (e.g. `beginTranscriptionForAllReady()` over many queued meetings) start exactly
    /// one detached probe rather than one per call.
    private var carryInitialPromptProbesInFlight: Set<CarryInitialPromptCacheKey> = []
    @Published private(set) var isInstallingRuntime = false
    @Published private(set) var installationMessage: String?
    @Published private(set) var isQwenInstalled = false
    @Published private(set) var isInstallingQwenRuntime = false
    @Published private(set) var qwenInstallationMessage: String?
    @Published private(set) var isSummarizerInstalled = false
    @Published private(set) var isInstallingSummarizer = false
    @Published private(set) var summarizerInstallationMessage: String?
    /// The meeting currently being corrected by the local model, or nil. Scoped to an ID (not a
    /// global Bool) so another meeting's view never shows this run as its own (F173, mirroring
    /// F156's `secondOpinionRunningID`).
    @Published private(set) var proposingCorrectionsID: UUID?

    /// Whether any correction run is active — the "don't start a second run" convenience.
    var isProposingCorrections: Bool { proposingCorrectionsID != nil }
    @Published private(set) var recordingPreflight = RecordingPreflightStatus.checking
    @Published private(set) var recordingHealth: RecordingHealthSnapshot?

    /// Whether the menu-bar icon should show the at-risk warning (F337). The same rule the menu's
    /// own health line uses, so the two cannot disagree.
    var isRecordingAtRisk: Bool {
        MenuBarRecording.isAtRisk(
            isRecording: isRecordingActive,
            isStopping: recordingState == .stopping,
            health: recordingHealth
        )
    }

    #if DEBUG
    /// Test seam: health otherwise only arrives from a live capture's 1 Hz tick.
    func setRecordingHealthForTesting(_ snapshot: RecordingHealthSnapshot?) { recordingHealth = snapshot }
    #endif
    /// Which at-risk problems this recording has already announced (F294). Reset per recording.
    private var riskAnnouncer = RecordingRiskAnnouncer()
    @Published private(set) var isImporting = false
    @Published var selectedEngine: MeetingTranscriptionEngine {
        didSet { defaults.set(selectedEngine.rawValue, forKey: Self.modelKey) }
    }
    @Published var selectedLanguage: WhisperLanguage {
        didSet { defaults.set(selectedLanguage.rawValue, forKey: Self.languageKey) }
    }
    /// The summarization engine. `.local` (on-device, keyless) is the default where it can run, and
    /// `.claude` the default on a Mac without local summaries (F566); otherwise `.claude` is opt-in
    /// cloud (F164). Persisted like `selectedEngine` — but only once the user picks: the initial
    /// assignment in `init` does not fire `didSet`.
    @Published var summarizationEngine: SummarizationEngine {
        didSet { defaults.set(summarizationEngine.rawValue, forKey: Self.summarizationEngineKey) }
    }
    /// Whether this Mac can run the local summarizer at all (Apple silicon). An init parameter, not
    /// a seam assigned after construction, because `init` needs it to pick the default engine
    /// (F566); `summarize` reads it to word the refusal of a `.local` choice whose model is missing.
    let localSummariesSupported: Bool
    /// The single in-window alert surface. **Set through `report(_:)`, not directly** (F257).
    ///
    /// The `.alert` host lives in `ContentView` inside the `WindowGroup`, so with the window closed
    /// — a normal state while recording from the menu bar — assigning this shows nobody anything.
    /// Every existing assignment stays valid for the windowed case; `report` adds the other one.
    @Published var alertMessage: String?

    /// Holds the `storageErrorMessage` subscription for the app's lifetime (F257).
    private var storageErrorObserver: AnyCancellable?

    /// Crash reports macOS wrote since a given instant (F370).
    ///
    /// Injected so a test points at a fixture directory rather than at the user's own
    /// `~/Library/Logs/DiagnosticReports`, which a test must never read: it is real crash data
    /// about real applications, and the F70 rule against touching a user's own files covers it as
    /// much as it covers their meetings.
    ///
    /// A test process that does not inject gets no reports rather than the real directory: the default
    /// refuses there, and records that it did (`TestProcess`, F442).
    var crashReportsSince: @Sendable (Date) -> [CrashReportRecord] = { since in
        guard TestProcess.allowsRealAccess(to: "DiagnosticReports") else { return [] }
        return CrashReportInventory.reports(in: CrashReportInventory.defaultDirectory(), newerThan: since)
    }

    /// Notices a crash that happened while the app was not running, and says so once (F370).
    ///
    /// Before this, the app could crash and nobody found out: macOS wrote two `WhisperMeet-*.ips`
    /// files for F356 and nothing ever looked at them, so the bug ran in the field for months and
    /// was diagnosed only because the user pasted a report by hand.
    ///
    /// The launch stamp is written **whatever** the sweep found, including when it found nothing
    /// and when reading the directory failed. A stamp written only on success would re-report the
    /// same crash on every launch until one succeeded.
    ///
    /// Returns the notice rather than reporting it directly (F476). It used to call `report(_:)`
    /// itself, which is a single `alertMessage` slot — and `performStartupRecovery` ends with its
    /// own `report(messages.joined(...))` whenever there is anything else to say (a recovered
    /// recording, a salvage message, a read-only library, an integrity finding). That later call
    /// silently overwrote this one, so a crash notice reached nobody the moment the SAME launch
    /// also had something else worth reporting — which is exactly the launch this feature is for
    /// (F356's shape: crash mid-meeting, relaunch, the orphan loop rebuilds it). The caller now
    /// folds this into the one combined summary, first.
    func reportCrashesSinceLastLaunch(now: Date = Date()) -> String? {
        CrashReportInventory.notice(for: crashReportsSinceLastLaunch(now: now))
    }

    /// The sweep and the stamp behind `reportCrashesSinceLastLaunch`, without the wording (F640):
    /// `performStartupRecovery` runs this early, for the stamp, and words the notice last, once it
    /// knows whether the notice is all the launch has to say.
    func crashReportsSinceLastLaunch(now: Date = Date()) -> [CrashReportRecord] {
        let previous = defaults.object(forKey: Self.lastLaunchKey) as? Double
        // The stamp is written FIRST and unconditionally, including on the branch below that
        // reports nothing. A stamp written only on success would re-report the same crash on
        // every launch until one sweep succeeded.
        defaults.set(now.timeIntervalSince1970, forKey: Self.lastLaunchKey)
        // **A first launch is silent, and that is a decision rather than an oversight.** With no
        // stamp there is no "since", so the only honest sweep is the whole directory — every
        // crash the Mac still has on disk, from builds that predate this feature, announced as
        // though it had just happened. That is noise, not news, and it would make the notice the
        // kind a user learns to dismiss.
        //
        // It also makes the behaviour depend on the machine: every test that builds an `AppModel`
        // does so on a fresh `UserDefaults` suite, so each of them would read the user's real
        // `~/Library/Logs/DiagnosticReports` and pass or fail according to what was in it. There
        // happen to be zero WhisperMeet reports there today, which is luck, not a property.
        guard let previous else { return [] }
        return crashReportsSince(Date(timeIntervalSince1970: previous))
    }

    /// The one startup summary: the crash notice first (F476), then everything else, or nil when
    /// there is nothing to say. The notice reassures only when it is the whole summary (F640).
    nonisolated static func startupSummary(crashes: [CrashReportRecord], messages: [String]) -> String? {
        let crashNotice = CrashReportInventory.notice(for: crashes, isTheWholeSummary: messages.isEmpty)
        let all = (crashNotice.map { [$0] } ?? []) + messages
        return all.isEmpty ? nil : all.joined(separator: "\n\n")
    }

    /// Tells the user something, wherever they can be reached (F257).
    ///
    /// With a window, this is the alert it always was. Without one, it also posts a notification —
    /// because the messages that arrive in this channel are the recovery and storage failures
    /// `PRODUCT_SPEC.md` promises to "surface in plain language", and a promise kept only while a
    /// window happens to be open is not kept.
    ///
    /// `alertMessage` is set either way, so a user who opens the window afterwards still sees it.
    /// The notification is an addition, never a replacement — dropping the alert when windowless
    /// would trade one silent path for another.
    func report(_ message: String) {
        alertMessage = message
        postWindowlessAlert(message)
    }

    /// Mirrors the store's write failures into the windowless channel (F257).
    ///
    /// `storageErrorMessage` lives on `MeetingStore` and is rendered by the same `.alert` host, so
    /// it was invisible in exactly the same state — and it is the "changes could not be saved"
    /// message, which is the one a user most needs while recording from the menu bar.
    ///
    /// Observed here rather than posted by the store: the store is a data layer and has no business
    /// knowing about `NSApp` or Notification Centre. It reports; this decides how to reach someone.
    /// Combine rather than a callback because `storageErrorMessage` is `private(set)` and set from a
    /// dozen places, so a callback would need threading through every one of them.
    func observeStorageErrors() {
        guard storageErrorObserver == nil else { return }
        // `removeDuplicates()` BEFORE `compactMap` (F476), deliberately the other way round from
        // the obvious order. Dropping the nils first collapses the sequence A, nil, A (a failure,
        // then a successful save or a dismissal, then the SAME failure again) into just A, A — two
        // adjacent equal elements once the nil is gone — so `removeDuplicates()` swallowed the
        // second one and a repeat of an already-cleared failure never reached a user with no
        // window open. Deduplicating the OPTIONAL stream first sees nil as a real, distinct value
        // in between, so the same message crossing a clear still emits twice; only truly adjacent
        // repeats (no clear in between) collapse to one.
        storageErrorObserver = store.$storageErrorMessage
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] message in
                MainActor.assumeIsolated { self?.postWindowlessAlert(message) }
            }
    }

    /// Posts `message` as a notification when there is no window to show it in (F257).
    /// The last message offered to the windowless channel, whether or not a notification could be
    /// posted — so tests can see what a user with no window would have been sent (F292).
    private(set) var lastWindowlessMessage: String?
    /// How many times the windowless channel has been offered a message (F476). `lastWindowlessMessage`
    /// alone cannot tell a test whether a REPEAT of the same message was offered again after a clear —
    /// the value would read identically either way — so this counts every offer regardless of content.
    private(set) var windowlessAlertCount = 0

    private func postWindowlessAlert(_ message: String) {
        windowlessAlertCount += 1
        lastWindowlessMessage = message
        // Nil when there is no `NSApp` — a headless test process, the same reason
        // `postTranscriptionNotification` binds rather than force-unwraps. A test asserting `report`
        // cannot and should not post to the user's Notification Centre.
        guard let presence = currentWindowPresence() else { return }
        guard WindowlessAlert.shouldPost(hasVisibleWindow: presence != .noReadableWindow, message: message) else {
            return
        }
        let content = WindowlessAlert.content(for: message)
        deliverUserNotification(content.title, content.body)
    }

    /// WhisperMeet's windows and whether it is the active app, or nil with no `NSApp` (F528, F674).
    /// A seam so a test can arrange windows — a library window behind another app, only a Settings
    /// window — without any existing.
    var windowFacts: @MainActor () -> (windows: [WindowlessAlert.WindowFacts], appIsActive: Bool)? = {
        AppModel.liveWindowFacts()
    }

    /// The app's login item, for Settings' Launch at login (F792). A seam so a test never registers
    /// the real app.
    var loginItem: LoginItemControl = .mainApp

    /// Whether `WHISPERMEET_LIBRARY` moved this process's library (F749): a rehearsal copy. Read once;
    /// a test sets it. Launch at login belongs to the app bundle, not to a library, so a rehearsal
    /// must not switch it.
    var libraryIsMoved: Bool = WhisperMeetLibrary.isMoved()

    /// Where the windows stand for the user right now, or nil with no `NSApp` (F528).
    private func currentWindowPresence() -> WindowlessAlert.WindowPresence? {
        windowFacts().map { WindowlessAlert.presence(of: $0.windows, appIsActive: $0.appIsActive) }
    }

    /// Posts one notification. A seam so a test sees a post without touching Notification Centre,
    /// which a process with no app bundle cannot even open (F528).
    var deliverUserNotification: @MainActor (_ title: String, _ body: String) -> Void = { title, body in
        AppModel.deliverNotification(title: title, body: body)
    }

    private static func liveWindowFacts() -> (windows: [WindowlessAlert.WindowFacts], appIsActive: Bool)? {
        guard let app = NSApp else { return nil }
        let windows = app.windows.map { window in
            WindowlessAlert.WindowFacts(
                isLibraryWindow: LibraryWindowRegistry.contains(window),
                isReadable: WindowlessAlert.isReadable(
                    isVisible: window.isVisible, canBecomeMain: window.canBecomeMain,
                    isMiniaturized: window.isMiniaturized, isOnActiveSpace: window.isOnActiveSpace
                ),
                isKey: window.isKeyWindow
            )
        }
        return (windows, app.isActive)
    }

    /// Says a recording is at risk, once per problem (F294) — again each time the write-failure
    /// warning's advice changes to a sentence not yet said in this recording, so up to four times
    /// for its four wordings, and at most seven at-risk notifications in a recording (F960) — where
    /// the user can see it (F528).
    ///
    /// This used to go through `postWindowlessAlert`, which holds back whenever a readable window
    /// exists on the premise that the window's alert shows the message — but an announcement was
    /// never put on the alert, and the only in-window sign was the health panel on the New Meeting
    /// pane. So the warning reached nobody with Zoom in front of the window, or with the window
    /// showing notes or Settings. Now: a library window in front (F674) shows
    /// `recordingRiskBannerLine` on every pane, and anything else gets the notification. Never
    /// twice: the banner is live state rather than a post, and the announcer still says each problem
    /// once. (Both appear whenever a library window can be read but something of WhisperMeet's own
    /// is key in front of it: Settings, Keyboard Shortcuts, or a sheet, file importer or alert on
    /// that window. That is deliberate: what is in front may cover the banner, so neither alone is
    /// sure to be seen.)
    func announceRecordingRisk(from snapshot: RecordingHealthSnapshot) {
        guard let announcement = riskAnnouncer.announcement(for: snapshot) else { return }
        windowlessAlertCount += 1
        lastWindowlessMessage = announcement
        guard let presence = currentWindowPresence(),
              WindowlessAlert.shouldAnnounceRecordingRisk(presence: presence) else { return }
        let content = WindowlessAlert.content(for: announcement)
        deliverUserNotification(content.title, content.body)
    }

    /// The at-risk line every pane of a window shows while a recording is at risk (F528). Live:
    /// it clears when the problem does, and when the recording stops being live.
    var recordingRiskBannerLine: String? {
        MenuBarRecording.riskBannerLine(
            isRecording: isRecordingActive,
            isStopping: recordingState == .stopping,
            health: recordingHealth
        )
    }

    /// Posts one user-facing notification, sequencing the post **after** the authorization result.
    ///
    /// F294. Both callers used to do this:
    ///
    /// ```swift
    /// center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    /// center.add(UNNotificationRequest(...))          // immediately, not in the completion
    /// ```
    ///
    /// `requestAuthorization` is asynchronous. On a first run the `add` is therefore evaluated while
    /// the user is still looking at the system prompt, against settings that are not yet
    /// authorized — so the post is not sequenced after their decision, and the notification most
    /// likely to be lost is the **first** one. For `postWindowlessAlert` that is precisely the
    /// notice F257 exists to deliver: the one telling a user with no window open that something
    /// went wrong.
    ///
    /// Adding inside the completion is correct for every case: an already-authorized user's
    /// callback returns immediately, a first-time grant now delivers, and a denial skips an `add`
    /// that would have been dropped anyway.
    ///
    /// **There is no unit test for this, and there cannot be one here.** It is two
    /// `UNUserNotificationCenter` calls behind a `guard let app = NSApp`, which is nil in a
    /// headless test process — the same boundary F257 closed `partial` over, where "the delegate
    /// fires without a window is AppKit's contract, taken on trust". What *is* tested is the
    /// decision: `WindowlessAlert.shouldPost` and `.content`. The physical confirmation is the run
    /// already waiting in `NEEDS_HUMAN.md`, and this fix is what makes that run meaningful — it
    /// could otherwise have failed for a reason unrelated to what it was testing.
    private static func deliverNotification(title: String, body: String) {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else { return }
                let notification = UNMutableNotificationContent()
                notification.title = title
                notification.body = body
                // `current()` again rather than a captured `center`: the completion handler is
                // `@Sendable` and `UNUserNotificationCenter` is not `Sendable`, so capturing it is
                // an error under `-warnings-as-errors`. Only the release build says so — the debug
                // build and the whole test suite passed with the capture in place, which is why the
                // gate's step 4 exists and `swift test` is not a substitute for it.
                UNUserNotificationCenter.current().add(
                    UNNotificationRequest(
                        identifier: UUID().uuidString, content: notification, trigger: nil
                    )
                )
            }
    }

    /// A request to open a meeting (and optionally seek it) from another view — the "Ask Meetings"
    /// cited results (F180). It lives on the model, not on a view, because the detail view is recreated
    /// per selection (`.id(meetingID)`), so a view-local seek would be wiped by the navigation itself.
    /// `ContentView` drives the sidebar selection from it; `TranscriptDetailView` consumes the seek on
    /// appear and clears it.
    struct MeetingNavigationRequest: Equatable {
        let meetingID: UUID
        let seek: Double?
    }
    @Published var pendingNavigation: MeetingNavigationRequest?

    // MARK: - Link import (F183)

    /// Live download progress for the link-import sheet. Nil when no download is running.
    @Published var mediaDownloadProgress: MediaDownloadProgress?
    /// Every link import started through `startLinkImport` that has not ended, so Quit can stop them
    /// (F893). Each removes itself when it ends.
    private var runningLinkImports: [UUID: Task<LinkImportOutcome, Never>] = [:]
    /// How many Add from a Link sheets are open, in any window (F836). While one is, a link import's
    /// no-engine notice waits in `noticeAfterLinkImportSheet` for it to close.
    private var openLinkImportSheets = 0
    /// The notice a link import finished with while its sheet was open (F836).
    private var noticeAfterLinkImportSheet: String?
    /// Interrupted link imports whose recovery conversion outlasted the launch's wait and goes on in
    /// the background (F912), by meeting id, so Quit can stop them. Each removes itself when it ends.
    var deferredLinkImportConversions: [UUID: Task<Void, Never>] = [:]
    /// Every recovery conversion of an interrupted link import from the moment it starts until it ends
    /// (F961), by a token of its own, so Quit can stop one the launch is still waiting for: the launch's
    /// wait is up to `linkImportConversionTimeLimit`, and a quit inside it reached only
    /// `deferredLinkImportConversions`, which holds a conversion only once the wait has given it up, so
    /// the ffmpeg ran on to the end of the download after the app was gone. Each removes itself when
    /// it ends; a conversion the wait gives up stays here as well as there until then.
    var runningLinkImportConversions: [UUID: Task<URL, Error>] = [:]
    /// What a link import is doing once its audio has downloaded, for the link-import sheet (F895).
    /// Nil before the download has finished and once the import has ended, however it ended.
    @Published private(set) var linkImportStage: LinkImportStage?

    /// The steps of a link import after its download (F895). The sheet shows "Checking the link…"
    /// while it is working with no download progress, which is right while the link is probed and
    /// was wrong here: the caption fetch takes seconds, and that is when a user is likeliest to press
    /// Stop.
    enum LinkImportStage: Equatable {
        /// yt-dlp is fetching the video's own captions, a reference for the transcript.
        case fetchingCaptions
        /// The recording is being measured and added to the library.
        case addingMeeting

        /// The sheet's words for it.
        var label: String {
            switch self {
            case .fetchingCaptions: return "Fetching captions…"
            case .addingMeeting: return "Adding the meeting…"
            }
        }
    }
    /// A probed link whose duration is above `longMediaDurationThreshold`, awaiting explicit
    /// confirmation. Never a hard cap — a legitimate 4-hour conference recording stays possible.
    @Published var pendingLongMediaConfirmation: MediaProbe?
    /// Retained index generations offered for review while a recovery decision is pending (F193),
    /// newest first. Non-nil only between `requestLibraryRecovery()` and the user acting on it,
    /// which is what makes recovery explicit: the ticket requires it "never run automatically", so
    /// the offer and the act are two separate calls. Deliberately the same shape as
    /// `pendingLongMediaConfirmation` above, so this model has one confirmation idiom, not two.
    @Published var pendingLibraryRecovery: [RetainedGeneration]?
    /// A folder rebuild awaiting the user's review (F289). Offered by `requestLibraryRecovery` when
    /// a read-only library has no retained generation to restore — F252's dead end — and applied
    /// only by `rebuildLibraryFromFolders(confirmed: true)`.
    @Published var pendingFolderRebuild: FolderRebuild.Proposal?
    /// The restore safety copies Settings lists (F855), newest first. Read from disk by
    /// `refreshRestoreSnapshots()` — when Settings shows the section, after a restore, after a removal
    /// — never in a view body, because measuring them walks every file in each.
    @Published private(set) var restoreSnapshots: [MeetingStore.RestoreSnapshot] = []
    /// A listed safety copy awaiting the user's answer to "remove it permanently?" (F855), in
    /// `pendingLibraryRecovery`'s confirmation idiom: the offer and the act are separate calls.
    @Published var pendingRestoreSnapshotRemoval: MeetingStore.RestoreSnapshot?
    /// The reviewed rebuild offer awaiting the user's answer (F267). Nil when none is pending.
    @Published var pendingSourceRebuild: SourceRebuildRequest?
    /// The meeting whose confirmed source-tracks rebuild is in flight, or nil (F459). Both raw
    /// Float32 tracks are read in full and a new WAV is written — gigabytes, for a multi-hour
    /// meeting — so this is the UI-facing signal that the work is running, the way
    /// `diarizationRunningID`/`segmentReTranscriptionRunningID` are for their own long passes.
    @Published private(set) var sourceRebuildRunningID: UUID?

    // Shrink (F795). See AppModel+Shrink.swift and docs/MEETING_STORAGE_DESIGN.md.
    @Published var pendingShrink: ShrinkRequest?
    /// Set only by `AppModel+Shrink.swift`; internal because a `private(set)` setter cannot be
    /// reached from an extension in another file.
    @Published var shrinkRunningID: UUID?
    /// True while a library backup runs. Nothing recorded this before F795; Shrink must not
    /// delete files a backup is reading, and a backup must not start while Shrink deletes.
    @Published private(set) var isBackingUp = false
    @Published var storageFacts: [UUID: MeetingStoragePlan.DiskFacts] = [:]
    /// How many readings `refreshStorage` has taken, and which one published each meeting's current
    /// `storageFacts` (F802), so an older reading published last cannot replace a newer one, nor any
    /// reading replace one a Shrink wrote while it was being taken. Set only by `refreshStorage`.
    var storageRefreshCount = 0
    var storageFactsByRefresh: [UUID: (sequence: Int, facts: MeetingStoragePlan.DiskFacts?)] = [:]
    /// The refusals Shrink found only after a whole encode and remembers for the session, by meeting: a file whose
    /// two channels cancel when mixed into one, with that file's identity then (F1006). While the file is unchanged
    /// the refusal is the meeting's reason up front, so nothing is encoded again only to be refused again.
    @Published var rememberedShrinkRefusals: [UUID: RememberedShrinkRefusal] = [:]
    /// True while the Storage sheet is on screen, so the meeting page's Shrink dialog stands down
    /// and only the sheet's presents (F795).
    @Published var isStorageSheetOpen = false
    /// Whether Shrink mixes a recording with several audio tracks or more than two channels into its copy:
    /// `MeetingStoragePlan.shrinkMixesRecordings`, the switch, on since F1071. The tests of the refusal it
    /// replaced set it off, so that path keeps running.
    var shrinkMixesRecordings = MeetingStoragePlan.shrinkMixesRecordings
    var encodeForShrink: @Sendable (_ input: URL, _ output: URL, _ workingWAV: URL) throws -> Void = {
        try AudioCompressor.compressSpeech(input: $0, output: $1, workingWAV: $2)
    }
    /// Decodes every packet of a file for Shrink's checks: the compressed copy's length and level, and
    /// the original's level to compare it with (F795, F801) — every track's, and each channel's by
    /// itself, for a recording with several (F942).
    var decodeForShrink: @Sendable (URL) async throws -> DecodedAudio.Decoded = {
        try await DecodedAudio.fullyDecodedEveryTrack(of: $0)
    }
    /// Mixes every channel of every track of a recording with several tracks or more than two channels
    /// into the 16 kHz mono WAV Shrink then encodes (F942).
    var mixForShrink: @Sendable (_ input: URL, _ output: URL) async throws -> RecordingMixer.Result = {
        // F998: keeping its read beside the mix, for the audit to fit the copy against.
        try await RecordingMixer.mixEveryChannel(of: $0, to: $1, lanes: RecordingMixer.lanes(beside: $1))
    }
    /// Measures a mono copy against the channels a mix kept of its own read (F998,
    /// `RecordingMixer.audit(lanes:trackChannels:frames:against:)`), for `RecordingMixPlan.firstFinding` to judge.
    var auditLanesForShrink: @Sendable (_ lanes: URL, _ trackChannels: [Int], _ frames: Int, _ copy: URL) throws -> RecordingMixPlan.Audit = {
        try RecordingMixer.audit(lanes: $0, trackChannels: $1, frames: $2, against: $3)
    }
    /// The mix's kept read and a read of the recording of its own, lined up, each channel's level per
    /// second (F1072, F1073, `RecordingMixer.readsCompared(of:lanes:trackChannels:frames:)`), for
    /// `RecordingMixPlan.firstReadDisagreement` to hold the one to the other.
    var compareReadsForShrink: @Sendable (_ original: URL, _ lanes: URL, _ trackChannels: [Int], _ frames: Int) async throws
        -> (kept: RecordingMixPlan.ChannelLevels, again: RecordingMixPlan.ChannelLevels) = {
        try await RecordingMixer.readsCompared(of: $0, lanes: $1, trackChannels: $2, frames: $3)
    }
    /// Measures a mono copy against every channel of every track of the recording it was made from, for
    /// `RecordingMixPlan.firstFinding` to judge before Shrink deletes anything (review of F942, R2). Where
    /// the mix kept no read of its own, or one that does not add up (F998).
    var auditForShrink: @Sendable (_ original: URL, _ copy: URL) async throws -> RecordingMixPlan.Audit = {
        try await RecordingMixer.audit(of: $0, against: $1)
    }
    /// Measures, stretch by stretch and frequency by frequency, whether a two-channel recording's channels
    /// cancel each other when mixed into one, and how much of their mix the copy holds, for
    /// `RecordingMixPlan.firstChannelNotInCopy` to judge before Shrink deletes the recording (F1001).
    var channelPresenceForShrink: @Sendable (_ original: URL, _ copy: URL) async throws -> RecordingMixPlan.ChannelPresence = {
        try await RecordingMixer.channelPresence(of: $0, against: $1)
    }
    /// How many audio tracks an import's container holds, or nil when it cannot be read (F801).
    var audioTrackCountForShrink: @Sendable (URL) async -> Int? = { await DecodedAudio.audioTrackCount(of: $0) }
    /// What each audio track holds, read when the recording has several or more than two channels, so
    /// the planner can tell whether they can be mixed into the copy (F942). Nil when unreadable.
    var audioTracksForShrink: @Sendable (URL) async -> [RecordingMixPlan.Track]? = { await RecordingMixer.tracks(of: $0) }
    var declaredDurationForShrink: @Sendable (URL) -> TimeInterval? = { DecodedAudio.declaredDuration(of: $0) }
    /// The length of a recording AVAudioFile opens and counts no frames in — an MP4 holding Opus, which a local import
    /// keeps as it came (F1062) — from the reader that decodes it, or nil when that cannot read it either.
    var uncountedDurationForShrink: @Sendable (URL) async -> TimeInterval? = { await DecodedAudio.readerMeasuredDuration(of: $0) }

    /// How Shrink measures a link import's download that AVAudioFile cannot open and that carries no
    /// record of recovery's conversion (F962): a WebM in a folder recovered by a build before F947
    /// wrote `download-conversion.json`. The default asks the installed `ffprobe`
    /// (`InterruptedLinkImportExtraction.measureDownload`); what it answers is recorded beside the
    /// download, so it runs at most once per folder it can measure, and a folder it cannot measure is
    /// not asked again this session (`downloadsShrinkCouldNotMeasure`). In a test process it answers
    /// nil without spawning anything (F442); a test that wants a length stubs it.
    var measureDownloadForShrink: @Sendable (URL) async -> TimeInterval? = { download in
        guard TestProcess.allowsRealAccess(to: "ffprobe") else { return nil }
        return await InterruptedLinkImportExtraction.measureDownload(download, ffprobe: MediaDownloadRuntime.findFFprobe())
    }

    /// Decodes a `recording.<ext>` Shrink would remove that AVFoundation cannot read — a link import's WebM/Opus
    /// download — into a 16 kHz WAV that keeps its channels, so the copy is checked against them before it is
    /// deleted (F1004). The default runs the installed ffmpeg
    /// (`InterruptedLinkImportExtraction.decodeForChannelCheck`) and throws without one, so Shrink keeps the file.
    /// In a test process it throws without spawning anything (F442); a test that wants a decode stubs it.
    var decodeUnreadableForShrink: @Sendable (_ input: URL, _ output: URL) async throws -> Void = { input, output in
        guard TestProcess.allowsRealAccess(to: "ffmpeg decode") else { throw CocoaError(.fileReadUnknown) }
        try await InterruptedLinkImportExtraction.decodeForChannelCheck(input, to: output, ffmpeg: MediaDownloadRuntime.findFFmpeg())
    }

    /// Downloads `measureDownloadForShrink` answered nil for this session, by path, so a refresh of
    /// the Storage sheet does not spawn the same failing probe again (F962).
    var downloadsShrinkCouldNotMeasure: Set<String> = []
    var storageEntries: @Sendable (URL) -> [MeetingStoragePlan.FolderEntry] = { MeetingStorageMeter.entries(in: $0) }
    var availableBytesForShrink: @Sendable (URL) -> Int64? = { url in
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }
    /// Flushes the new file, then its folder, to stable storage before any original is removed.
    var flushForShrink: @Sendable (URL) throws -> Void = { try DurableFlush.flush($0) }
    /// Called before each file Shrink removes. Lets a test observe the order (F795).
    var willRemoveForShrink: (String) -> Void = { _ in }
    /// Called off the main actor at the moment of each removal, after its last identity check and before the file is
    /// set aside and compared (F1005): lets a test change the file where only that comparison can see it.
    var willUnlinkForShrink: @Sendable (URL) -> Void = { _ in }
    /// The zone a new meeting is stamped with (F786), read fresh each time (F1061): `TimeZone.current`
    /// keeps the zone the process first saw until `NSTimeZone.resetSystemTimeZone()` is called, so an app
    /// left running across a trip stamped the zone it left. Injectable so a test can choose the zone.
    var currentTimeZone: () -> TimeZone = {
        NSTimeZone.resetSystemTimeZone()
        return TimeZone.current
    }
    /// Moves a file Shrink removes to the Trash, already renamed for it, and says where it landed (F1040, the
    /// user's decision of 2026-10-17): a check that missed a sound can then be undone from the Trash. A Trash that
    /// refuses — a volume with none, a network share — throws, and Shrink keeps the file; it never deletes one in
    /// its place. In a test process it refuses without touching anything (F442), so no test reaches the user's
    /// Trash; a test that shrinks injects a stand-in.
    var trashForShrink: @Sendable (URL) throws -> URL? = { url in
        guard TestProcess.allowsRealAccess(to: "the Trash") else { throw CocoaError(.fileWriteNoPermission) }
        var landed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &landed)
        return landed as URL?
    }
    #if DEBUG
    var isBackingUpForTesting: Bool {
        get { isBackingUp }
        set { isBackingUp = newValue }
    }
    #endif
    /// Whether the user has opted into the link-import feature. Off by default: every other
    /// boundary-crossing capability in this app is opt-in (Qwen, Claude summaries), so the network
    /// path is explicit rather than ambient.
    @Published var linkImportEnabled: Bool {
        didSet { defaults.set(linkImportEnabled, forKey: Self.linkImportEnabledKey) }
    }
    /// When this app last launched, so a crash report written since then can be noticed exactly
    /// once (F370). Epoch seconds; absent before the first launch that shipped this.
    static let lastLaunchKey = "lastLaunchAtEpoch"
    static let linkImportEnabledKey = "linkImportEnabled"

    // MARK: - Watched folder (F318)

    /// Off by default. When on, new finished recordings dropped into `watchedFolderPath` are
    /// imported like any other file. It never records, and never touches what was already there.
    @Published var watchedFolderEnabled: Bool {
        didSet {
            defaults.set(watchedFolderEnabled, forKey: Self.watchedFolderEnabledKey)
            // Turning it ON starts a fresh baseline (F323). The record from the last time it was on
            // is a month stale after a month off, so every file added meanwhile would count as new
            // and import again — duplicate meetings and a queued transcription each, on a plain
            // settings toggle. F318's own rule is that what is already in the folder when watching
            // starts is never imported.
            if didLoadWatchedFolderSettings, watchedFolderEnabled, !oldValue, let path = watchedFolderPath {
                Self.setWatchedFolderKnownFiles(nil, for: path, in: defaults)
            }
            restartWatchedFolder()
        }
    }
    @Published var watchedFolderPath: String? {
        didSet {
            defaults.set(watchedFolderPath, forKey: Self.watchedFolderPathKey)
            // A newly chosen folder is baselined the same way, for the same reason (F323).
            if didLoadWatchedFolderSettings, let path = watchedFolderPath, path != oldValue {
                Self.setWatchedFolderKnownFiles(nil, for: path, in: defaults)
            }
            restartWatchedFolder()
        }
    }

    /// False until `init` has loaded both settings from disk.
    ///
    /// Load-bearing, not defensive: `@Published` assignments in `init` go through the setter, so
    /// without this every launch would take the "the user just turned this on" branch above and
    /// discard the folder's record — the same shape as the bug that made the first version forget
    /// its saved date on every launch, found on a real relaunch rather than by a unit test.
    private var didLoadWatchedFolderSettings = false

    static let watchedFolderEnabledKey = "watchedFolderEnabled"
    static let watchedFolderPathKey = "watchedFolderPath"
    static let watchedFolderKnownFilesKey = "watchedFolderKnownFiles"

    /// What each watched folder was known to hold at its last look (F320).
    ///
    /// Replaces the `[folder: Date]` last-look of the first version — see `WatchedFolderInbox` for
    /// why a modification date cannot answer "did this arrive while I was away". Stored as one
    /// `[folder: [path: version]]` blob so that writing folder B's record cannot erase folder A's:
    /// `defaults.set([path: date], forKey:)` replaced the whole dictionary and did exactly that,
    /// discarding the one thing the per-folder shape was introduced for.
    ///
    /// An install upgrading across this change has no record, so its first look re-baselines the
    /// folder: nothing is imported twice, and a file dropped in during the upgrade itself is the one
    /// case that reads as "already there".
    static func watchedFolderKnownFiles(for path: String, in defaults: UserDefaults) -> WatchedFolderInbox.Snapshot? {
        storedWatchedFolderKnownFiles(in: defaults)[path]
    }

    /// Records (or, with nil, forgets) one folder's files, leaving every other folder's alone.
    static func setWatchedFolderKnownFiles(
        _ snapshot: WatchedFolderInbox.Snapshot?,
        for path: String,
        in defaults: UserDefaults
    ) {
        var all = storedWatchedFolderKnownFiles(in: defaults)
        all[path] = snapshot
        guard let data = try? JSONEncoder().encode(all) else { return }
        defaults.set(data, forKey: watchedFolderKnownFilesKey)
    }

    private static func storedWatchedFolderKnownFiles(in defaults: UserDefaults) -> [String: WatchedFolderInbox.Snapshot] {
        guard let data = defaults.data(forKey: watchedFolderKnownFilesKey),
              let stored = try? JSONDecoder().decode([String: WatchedFolderInbox.Snapshot].self, from: data)
        else { return [:] }
        return stored
    }

    private let watchedFolderMonitor = WatchedFolderMonitor()

    /// Finished files waiting for the app to be free. A file that arrives mid-recording is kept and
    /// imported afterwards — the inbox hands each file over once, so dropping it here would lose it.
    private(set) var pendingWatchedFiles: [URL] = []

    /// The batch an import is running on right now, held apart from `pendingWatchedFiles` so a look
    /// during the import neither re-delivers it nor writes it into the saved record (F321).
    private(set) var inFlightWatchedFiles: [URL] = []

    /// The running import of watched files, or nil when none is running. Assigned before the task
    /// can run, so it is also the guard against two overlapping imports of the same queue.
    private(set) var watchedFolderDelivery: Task<Void, Never>?

    /// Why the watched folder is not being read, or nil when it is (F325).
    @Published private(set) var watchedFolderProblem: String?

    /// The record as last written to defaults, so an unchanged folder is not rewritten every look.
    private var lastWrittenWatchedFolderRecord: WatchedFolderInbox.Snapshot?

    /// The import refusal last surfaced to the user, so a cause that is still true on the next
    /// 3-second look is held silently instead of re-posting the "Importing…" notification and
    /// re-opening the alert the user just dismissed (F454). Reset to nil the moment the cause
    /// clears, so a later recurrence — even of the same wording — is treated as new again.
    private var lastWatchedFolderRefusalMessage: String?

    /// How many times each queued file's copy has failed for a reason that is not the file's, by
    /// path (F554). Only a failed copy counts: a refusal before it — a busy app, a full disk the
    /// precompute saw, a folder that cannot be listed — costs the file nothing. Cleared when the file
    /// imports, is refused on its merits, or is given up on.
    private var watchedFolderCopyAttempts: [String: Int] = [:]

    /// Tries a watched file's copy gets before it is given up on, with one alert (F554).
    ///
    /// The bound is on failures the queue cannot see coming, not on waiting. Every cause the queue
    /// can observe is checked before each delivery and holds the batch without spending a try: the
    /// folder must be readable (`watchedFolderProblem`, which a dropped share sets on the next look,
    /// and which clears when the share is back), and the batch must fit in free space
    /// (`watchedFolderImportRefusalMessage`). The checks are per delivery, not per file: a share
    /// that drops part-way through a batch costs each file after it one try, since nothing
    /// re-checks the folder between files. So a delivery happens only when both say the copy should
    /// work; a failure that repeats while they say so is not one the queue will see clear, and each
    /// try re-copies the whole file, which on a NAS can be gigabytes. Three is a choice, not a
    /// measurement: tries at least one look apart, enough to ride out a blip the checks did not see,
    /// and few enough that a file that will not copy costs three copies, not one every look.
    /// Holding costs no try and needs no expiry of its own: a held file is in memory only and left
    /// out of the saved record, so quitting leaves it new for the next launch.
    static let watchedFolderCopyAttemptLimit = 3

    /// The last "Importing from your watched folder" announcement, and how many have been made,
    /// whether or not a notification could be posted — there is no `NSApp` in a test process — so a
    /// test can see what the user would have been told, and how often. The F292/F476 shape of
    /// `lastWindowlessMessage` and `windowlessAlertCount`: a value and a count, not a list that
    /// grows for as long as the app runs.
    private(set) var lastWatchedFolderAnnouncement: String?
    private(set) var watchedFolderAnnouncementCount = 0

    /// Paths already announced and still on the queue, so a retry is not announced again (F554).
    /// Cleared with `watchedFolderCopyAttempts`, when the file leaves the queue: a file the inbox
    /// hands over afresh after that — because it changed — is news again.
    private var announcedWatchedFiles: Set<String> = []

    /// Starts, moves or stops the watcher to match the two settings. Only after startup recovery:
    /// importing while recovery is still deciding what the library holds is the F181 ordering rule.
    func restartWatchedFolder() {
        guard didPerformStartupRecovery, watchedFolderEnabled, let path = watchedFolderPath, !path.isEmpty else {
            watchedFolderMonitor.stop()
            watchedFolderProblem = nil
            return
        }
        let known = Self.watchedFolderKnownFiles(for: path, in: defaults)
        lastWrittenWatchedFolderRecord = known
        watchedFolderMonitor.start(
            folder: URL(fileURLWithPath: path, isDirectory: true), known: known
        ) { [weak self] snapshot, ready, problem in
            self?.watchedFolderLooked(snapshot: snapshot, ready: ready, problem: problem)
        }
    }

    func watchedFolderLooked(
        snapshot: WatchedFolderInbox.Snapshot?,
        ready: [URL],
        problem: WatchedFolderMonitor.Problem? = nil
    ) {
        watchedFolderProblem = problem.map(Self.watchedFolderMessage(for:))
        // A file the inbox hands over again — because a failed import left it changed, and changed
        // means new — must not be queued twice and imported as two meetings.
        let alreadyQueued = Set((pendingWatchedFiles + inFlightWatchedFiles).map(\.path))
        pendingWatchedFiles.append(contentsOf: ready.filter { !alreadyQueued.contains($0.path) })
        if let snapshot, let path = watchedFolderPath {
            // A file waiting for the app to be free, or being imported right now, is left out of
            // the record deliberately: it lives in memory, so quitting now must leave it new for
            // the next launch.
            let held = Set((pendingWatchedFiles + inFlightWatchedFiles).map(\.path))
            let record = snapshot.filter { !held.contains($0.key) }
            // Only when it changed. A quiet folder looks the same every three seconds, and writing
            // it anyway is ~28,800 defaults writes a day for no new information (F344).
            if record != lastWrittenWatchedFolderRecord {
                Self.setWatchedFolderKnownFiles(record, for: path, in: defaults)
                lastWrittenWatchedFolderRecord = record
            }
        }
        deliverWatchedFiles()
    }

    static func watchedFolderMessage(for problem: WatchedFolderMonitor.Problem) -> String {
        switch problem {
        case .missing:
            return "The watched folder cannot be found. It may have been renamed or deleted, or be on a volume that is not mounted."
        case .unreadable:
            return "WhisperMeet cannot read the watched folder. Choose it again to grant access."
        }
    }

    /// Hands the waiting files to the importer and keeps whatever it would not take (F321).
    ///
    /// The first version took the batch out of the queue and only then started the import in a
    /// detached `Task`. The inbox had already recorded those files as handed over, so every way the
    /// import can decline — a degraded or read-only library, a recording that started during the
    /// main-actor hop, the storage-headroom guard — lost the user's recording silently, after the
    /// notification had already told them it was being imported. `performStartupRecovery` restarts
    /// the watcher on *every* exit path including the degraded early return, so "the library cannot
    /// accept changes right now" is the normal case, not a hypothetical.
    private func deliverWatchedFiles() {
        // A folder that cannot be listed — a share that dropped, a drive that was ejected — cannot
        // be copied from either: the queue waits for the next look that can read it (F554).
        guard watchedFolderDelivery == nil, !pendingWatchedFiles.isEmpty, recordingState == .idle,
              !isImporting, !isPreflightTestActive, !isInstallingRecognitionRuntime,
              watchedFolderProblem == nil else { return }
        // A waiting file the user deleted, or moved out of the folder, is forgotten, silently (F709).
        // "No such file" is transient to the copy (F554), because a file on a share that dropped
        // reads that way and is back with the share; a deleted one never is, so it failed every try
        // and ended in "not imported after 3 tries", whose next step had nothing to import. The
        // folder was listed on this very look (the guard above), the file's own `stat` says no such
        // file, and its folder is still there, so the file is gone rather than out of reach. A file
        // whose folder has gone too is kept: a volume unmounted since the listing looks exactly like
        // that. So is one whose `stat` fails for any other reason (F709 review).
        let gone = pendingWatchedFiles.filter(Self.wasRemovedFromItsFolder)
        if !gone.isEmpty {
            let gonePaths = Set(gone.map(\.path))
            pendingWatchedFiles.removeAll { gonePaths.contains($0.path) }
            for path in gonePaths {
                watchedFolderCopyAttempts[path] = nil
                announcedWatchedFiles.remove(path)
            }
            guard !pendingWatchedFiles.isEmpty else {
                // Nothing is held now, so nothing has been said about what is held (F709 review): a
                // file put back later is news, even if its refusal reads the same as the last one.
                lastWatchedFolderRefusalMessage = nil
                return
            }
        }
        // A degraded library or insufficient storage refuses every file in the batch the same way
        // `importOne` would, but checking here — before the notification and the attempt — is what
        // lets a persisting cause be held silently instead of repeating both every three seconds
        // (F454). Only a cause this obvious is worth precomputing; anything else the batch can hit
        // (busy app, a truncated file) is already excluded above or reported per file as before.
        if let refusal = watchedFolderImportRefusalMessage() {
            if refusal != lastWatchedFolderRefusalMessage {
                // Through `report`, because nobody pressed anything: the watched folder imports with
                // no window open, and a window-only alert reached no one then (F711).
                report(refusal)
            }
            lastWatchedFolderRefusalMessage = refusal
            return
        }
        lastWatchedFolderRefusalMessage = nil
        let batch = pendingWatchedFiles
        pendingWatchedFiles.removeAll()
        inFlightWatchedFiles = batch
        // Said before the import starts, window or no window: the user did not press anything.
        // Said once per file, not once per delivery (F554): a file back on the queue for another
        // try was announced when it first went, and saying it again on every try is the repeat
        // F454's once-per-cause rule exists to prevent. `NSApp` is nil in a headless test process,
        // where `UNUserNotificationCenter.current()` aborts — the same guard `postWindowlessAlert` uses.
        let unannounced = batch.filter { !announcedWatchedFiles.contains($0.path) }
        announcedWatchedFiles.formUnion(unannounced.map(\.path))
        if !unannounced.isEmpty {
            let names = unannounced.map(\.lastPathComponent).joined(separator: ", ")
            let announcement = "Importing from your watched folder: \(names)"
            lastWatchedFolderAnnouncement = announcement
            watchedFolderAnnouncementCount += 1
            if NSApp != nil {
                Self.deliverNotification(title: "WhisperMeet", body: announcement)
            }
        }
        watchedFolderDelivery = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.importRecordings(
                from: batch, title: "", requireReadableAudio: true, origin: .watchedFolder
            )
            self.inFlightWatchedFiles = []
            // Back on the queue, at the front: the next look retries them. Only refusals that can
            // succeed later come back — a file the importer rejected on its merits is left to the
            // inbox, which offers it again if and when it changes.
            self.pendingWatchedFiles.insert(contentsOf: self.countingCopyFailures(in: batch, outcome: outcome), at: 0)
            self.watchedFolderDelivery = nil
        }
    }

    /// Whether `url` was deleted or moved away: its `stat` says there is no such file, while the folder
    /// it was in is still there (F709). Only "no such file" counts (F709 review): a `stat` that fails
    /// for any other reason — no permission, an I/O error or a timeout on a share in the moment after
    /// a good listing — says nothing about whether the file is there, and forgetting a file that is
    /// still there would let the next look record it as seen, never to be imported. Two `stat`s per
    /// waiting file per delivery, on the main actor — where the batch's free-space check after it
    /// already reads each waiting file's attributes.
    nonisolated static func wasRemovedFromItsFolder(_ url: URL) -> Bool {
        let manager = FileManager.default
        do {
            _ = try manager.attributesOfItem(atPath: url.path)
            return false
        } catch {
            guard ImportCopyFailure.meansNoSuchFile(error) else { return false }
        }
        var isDirectory: ObjCBool = false
        return manager.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// The files of `batch` to put back on the queue, having counted the failed copies among them
    /// against `watchedFolderCopyAttemptLimit` (F554). A file that reaches the limit is given up on:
    /// it leaves the queue, so the next look writes it into the saved record as seen, and the inbox
    /// offers it again only if it changes or leaves the folder and comes back — which is why the
    /// alert says so, once, and names the way to import it by hand.
    private func countingCopyFailures(in batch: [URL], outcome: ImportOutcome) -> [URL] {
        var requeue: [URL] = []
        var givenUp: [String] = []
        for url in outcome.notImported {
            guard let reason = outcome.copyFailures[url.path] else {
                requeue.append(url)
                continue
            }
            let attempts = (watchedFolderCopyAttempts[url.path] ?? 0) + 1
            if attempts < Self.watchedFolderCopyAttemptLimit {
                watchedFolderCopyAttempts[url.path] = attempts
                requeue.append(url)
            } else {
                givenUp.append("\(url.lastPathComponent) — \(reason)")
            }
        }
        let requeued = Set(requeue.map(\.path))
        for url in batch where !requeued.contains(url.path) {
            watchedFolderCopyAttempts[url.path] = nil
            announcedWatchedFiles.remove(url.path)
        }
        if !givenUp.isEmpty {
            // Through `report`, so a user with no window open learns a recording was given up on
            // (F711).
            report("Not imported from your watched folder after \(Self.watchedFolderCopyAttemptLimit) tries: "
                + givenUp.joined(separator: " ")
                + " WhisperMeet will not try again on its own. Once the problem is fixed, import "
                + (givenUp.count == 1 ? "it" : "them") + " with Import Recordings…")
        }
        return requeue
    }

    /// Why the whole waiting batch would be refused right now, or nil when it would not — the same
    /// three causes `importOne` checks per file (F454, corrected in follow-up review): a whole-library
    /// restore in progress, a read-only library, and insufficient storage headroom for what is
    /// queued. Checked before the notification/attempt so a persisting cause is held rather than
    /// re-surfaced on every look.
    ///
    /// The first two reuse `libraryAcceptsChanges("Import")`'s own message-producing calls
    /// (`Self.libraryRestoringMessage` and `ReadOnlyLibraryNotice.actionRefused`) rather than
    /// re-deriving them, so this precompute and the real ladder inside `importOne` cannot drift —
    /// this function must never itself set `alertMessage` (that would defeat the once-per-cause
    /// de-duplication in `deliverWatchedFiles()`), which is why it cannot simply call
    /// `libraryAcceptsChanges`/`libraryIsNotBeingRestored` directly; those two set `alertMessage` as
    /// a side effect. An earlier version checked only `store.isDegraded`, missing the restore case
    /// entirely: a watched file arriving during a restore passed this precompute, and then hit
    /// `libraryIsNotBeingRestored`'s refusal inside `importOne` on every look — the exact repeat this
    /// ticket was filed for, just for that one cause.
    private func watchedFolderImportRefusalMessage() -> String? {
        // `libraryRefusal` sets nothing, which is why this can use it (F835, folded into F1038).
        if let refusal = libraryRefusal("Import") { return refusal }
        refreshRecordingPreflight()
        guard let available = recordingPreflight.availableStorageBytes else { return nil }
        let needed = Self.importStorageNeeded(forFileSizes: pendingWatchedFiles.map { measureImportSource($0) ?? 0 })
        guard available < needed else { return nil }
        return Self.watchedFolderSpaceRefusal(for: pendingWatchedFiles, needed: needed)
    }

    /// What the watched folder says when its waiting batch does not fit in free space (F706).
    ///
    /// The check is for the whole batch, so this says how many recordings are waiting and which,
    /// with the space they need together. It used to be `importOne`'s per-file sentence, "Importing
    /// this recording needs about …", which with three files waiting said "this recording" and
    /// gave the figure for all three. And it ends with what happens next: the batch stays queued
    /// and is imported once it fits, on a later look, with nothing for the user to try again.
    static func watchedFolderSpaceRefusal(for files: [URL], needed: Int64) -> String {
        let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
        guard files.count > 1 else {
            let name = files.first?.lastPathComponent ?? "a recording"
            return "Importing \(name) from your watched folder needs about \(size) free, but less is available. Free some storage and it will be imported."
        }
        // Three names at most: the count says how many, and an alert listing a whole download
        // folder would bury the sentence that matters.
        let shown = files.prefix(3).map(\.lastPathComponent)
        let more = files.count - shown.count
        let names = shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
        return "Importing \(files.count) recordings from your watched folder (\(names)) needs about \(size) free, but less is available. Free some storage and they will be imported."
    }

    /// Above this, a link download asks for explicit confirmation before starting.
    static let longMediaDurationThreshold: TimeInterval = 2 * 3_600

    /// Whether the yt-dlp downloader is present (it ships inside the Whisper runtime venv).
    var isDownloaderInstalled: Bool { MediaDownloadRuntime.findExecutable() != nil }
    @Published private(set) var isUpdatingDownloader = false
    @Published private(set) var downloaderUpdateMessage: String?

    /// Refreshes just the downloader, backing the "the downloader is out of date" failure guidance —
    /// sites change how they serve media, so this goes stale on a scale of weeks (F183).
    func updateDownloader() {
        guard !isUpdatingDownloader else { return }
        guard let script = Bundle.main.url(forResource: "update-yt-dlp", withExtension: "sh")
            ?? Self.developmentScriptURL("update-yt-dlp.sh") else {
            alertMessage = "The downloader updater is missing from this build."
            return
        }
        isUpdatingDownloader = true
        downloaderUpdateMessage = nil
        Task {
            let outcome = await Self.runDownloaderUpdate(arguments: Self.downloaderUpdateArguments(script: script))
            isUpdatingDownloader = false
            if let outcome, outcome.exitStatus == 0 {
                downloaderUpdateMessage = "The downloader is up to date."
            } else {
                downloaderUpdateMessage = "The downloader could not be updated. \(String((outcome?.output ?? "").suffix(200)))"
            }
        }
    }

    /// Runs the downloader updater with `arguments` — the script, then the runtime to update — or,
    /// in a test, refuses when that runtime is in the real library (F991), as an installer does.
    nonisolated static func runDownloaderUpdate(arguments: [String]) async -> ProcessGroupRunner.Outcome? {
        if namesTheRealLibrary(Array(arguments.dropFirst())), !TestProcess.allowsRealAccess(to: realLibraryInstallRefusal) {
            return nil
        }
        return try? await ProcessGroupRunner().run(
            executableURL: URL(fileURLWithPath: "/bin/zsh"),
            arguments: arguments,
            environment: MediaDownloadClient.makeEnvironment(),
            stallTimeout: 600
        )
    }

    /// The updater is told which runtime to update (F184). Its own default is the real Application
    /// Support runtime, so under `WHISPERMEET_LIBRARY` an argument-less run updated one install
    /// while this copy of the app kept using the other.
    nonisolated static func downloaderUpdateArguments(
        script: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        [script.path, LocalWhisperRuntime.managedDirectory(environment: environment).path]
    }

    /// Locates a bundled script when running from a built `.app`, falling back to the checkout while
    /// developing (the packaged path is the one that matters; see build-app.sh).
    ///
    /// `nonisolated` because it reads nothing but the filesystem, and the speaker-analysis reclaim
    /// resolves its script off the main actor (F219). Main-actor callers are unaffected.
    nonisolated static func developmentScriptURL(_ name: String) -> URL? {
        let candidate = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // WhisperMeet/
            .deletingLastPathComponent()   // Sources/
            .deletingLastPathComponent()   // repo root
            .appendingPathComponent("Scripts/\(name)")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Probes a link for its metadata. Injected so the flow is testable without the real downloader.
    var probeMediaURL: @Sendable (String) async throws -> MediaProbe = { url in
        try await MediaDownloadClient.installed().probe(url: url)
    }

    /// Downloads a link's audio into a directory, returning the written file. Injected for tests.
    var downloadMedia: @Sendable (String, URL, @Sendable @escaping (MediaDownloadProgress) -> Void) async throws -> URL = {
        url, directory, progress in
        try await MediaDownloadClient.installed().download(url: url, into: directory, progress: progress)
    }

    /// Best-effort captions for a link, as reference segments. Never throws — a caption failure must
    /// never fail the import. Injected for tests.
    var downloadCaptions: @Sendable (String, URL, String) async -> [TranscriptSegment] = {
        url, directory, subLangs in
        guard let client = try? MediaDownloadClient.installed() else { return [] }
        return await client.captions(url: url, into: directory, subLangs: subLangs)
    }

    let store: MeetingStore
    let recordingMeter = RecordingMeterViewModel()
    /// Internal rather than private so `CaptureRestartWiringTests` can kill the stream the way a
    /// lost display does, without a display to lose (F275).
    let recorder: AudioCaptureEngine
    private var preflightRecorder: AudioCaptureEngine?
    private var preflightDirectory: URL?
    private var preflightTask: Task<Void, Never>?
    private static let preflightDurationSeconds = 8
    private let defaults: UserDefaults
    private var transcriptionTasks: [UUID: Task<Void, Never>] = [:]
    private var transcriptionSettings = TranscriptionSelectionStore()
    private var summarizationTasks: [UUID: Task<Void, Never>] = [:]
    private var didPerformStartupRecovery = false
    /// True while `performStartupRecovery` runs (F612). It rebuilds and indexes interrupted
    /// recordings, which takes seconds per folder, and a restore confirmed meanwhile — on the relaunch
    /// after a crash, the likeliest day to restore — refused its upserts while it still reported each
    /// meeting recovered. `libraryRestoreBlockedReason` reads it.
    var isRunningStartupRecovery: Bool { startupRecoveryRuns > 0 }
    /// How many `performStartupRecovery` runs are under way: a count, so an overlapping run cannot
    /// clear the flag while another is still writing (the review of F612). None overlap today.
    private var startupRecoveryRuns = 0
    /// The live capture's claim on its own folder (F297): an exclusive `flock` on `capture.lock`,
    /// held from the moment the folder exists until the recording is indexed or discarded. A
    /// second instance's startup sweep asks the kernel whether this is held, and that — not the
    /// library-wide lease — is how it tells a recording in progress from one that crashed.
    /// Advisory: nil when the lock could not be taken, and recording proceeds regardless.
    private var captureLock: RecordingCaptureLock.Handle?
    /// Readable outside this file for `installBlockedReason(for:)` (F567); set only through
    /// `configureDictationGuard`.
    private(set) var isDictationActive: () -> Bool = { false }
    /// Whether Quick Dictation's model is downloading (F823), for `installBlockedReason(for:)`: the
    /// Local Whisper installer replaces that model's folder, which costs the download its progress
    /// (F522's Gaps, F826). Set only through `configureDictationModelDownload`.
    private(set) var isDictationModelDownloading: () -> Bool = { false }
    /// AppEntry wires this to `DictationController.releaseIdleModelsForMeetingTranscription`.
    /// Kept as a headless seam so tests can prove the release completes before an engine starts.
    var releaseIdleDictationModels: @Sendable () async -> Void = {}
    /// Once all meeting ASR work has ended, AppEntry uses this to rewarm only the dictation
    /// recognizer. The optional refiner stays evicted so the next hotkey stays responsive.
    var warmIdleDictationRecognition: () -> Void = {}

    private static let modelKey = "localWhisperModel"
    private static let languageKey = "localWhisperLanguage"
    private static let summarizationEngineKey = "summarizationEngine"

    /// The app's own model. Its settings come from the same place as its library (F550): the
    /// standard domain normally, a root-derived suite under `WHISPERMEET_LIBRARY`, so a rehearsal
    /// instance cannot consume the real library's watched-folder files or overwrite its settings.
    convenience init() {
        self.init(
            store: MeetingStore(),
            recorder: AudioCaptureEngine(),
            defaults: WhisperMeetLibrary.defaults()
        )
    }

    /// `whisperExecutable` and `qwenInstalled` are injected so the engine/runtime reconciliation
    /// below is testable (F262). They cannot come from the `findWhisperExecutable` stored property:
    /// reading it touches `self`, which is illegal until `selectedEngine` has a value — and the
    /// value of `selectedEngine` is exactly what depends on them.
    init(
        store: MeetingStore,
        recorder: AudioCaptureEngine,
        defaults: UserDefaults,
        whisperExecutable: @escaping @Sendable () -> URL? = { LocalWhisperRuntime.findExecutable() },
        qwenInstalled: @escaping @Sendable () -> Bool = { QwenASRRuntime.isInstalled() },
        // F509: also an init parameter, for the same reason as the two above — `init` fires the
        // FIRST `updateVocabularyPromptSupport(for:)` probe itself (below), before a test would get
        // a chance to overwrite the `checkCarryInitialPromptSupport` stored property. A test that
        // set the seam only after construction raced the default real probe (which `init` had
        // already spawned against whatever fake executable path the test injected) and sometimes
        // lost — this is exactly the bug that shape of injection caused.
        carryInitialPromptSupport: @escaping @Sendable (URL) -> Bool = {
            LocalWhisperRuntime.supportsCarryInitialPrompt(at: $0)
        },
        // F566: injected so a test can cover a Mac without local summaries; the real value is a
        // compile-time `#if arch(arm64)`.
        localSummariesSupported: Bool = SummarizerRuntime.isSupportedOnCurrentMac,
        // F442: where the Claude API key lives. The real Keychain by default, which `KeychainStore`
        // refuses to touch in a test process; a test that needs a key present passes `.inMemory`.
        claudeKeyStore: ClaudeKeyStore = .keychain
    ) {
        self.store = store
        self.claudeKeyStore = claudeKeyStore
        self.recorder = recorder
        self.defaults = defaults
        // Adopt the injected probes as the seams, so `refreshRuntime()` keeps using them instead of
        // re-reading the real filesystem and discarding whatever was pinned here (F262).
        self.findWhisperExecutable = whisperExecutable
        self.checkQwenInstalled = qwenInstalled
        self.checkCarryInitialPromptSupport = carryInitialPromptSupport
        let storedEngine = MeetingTranscriptionEngine(
            rawValue: defaults.string(forKey: Self.modelKey) ?? ""
        )
        // F262: a missing preference is not a choice, so default to an engine that is actually
        // installed rather than to Whisper Large unconditionally — which left a Qwen-only Mac with a
        // selection it could never satisfy, and no way to notice but the Settings picker. A stored
        // choice is preserved even when uninstalled; `transcriptionUnavailableMessage` handles that,
        // because this initial assignment does not fire `selectedEngine`'s persisting `didSet`,
        // while a silent switch later would overwrite the user's choice on disk.
        let whisperURL = whisperExecutable()
        let qwenIsInstalled = qwenInstalled()
        selectedEngine = TranscriptionEngineAvailability.initialSelection(
            stored: storedEngine,
            isWhisperInstalled: whisperURL != nil,
            isQwenInstalled: qwenIsInstalled,
            isQwenSupported: MeetingTranscriptionEngine.qwenBalanced.isSupportedOnCurrentMac
        )
        selectedLanguage = WhisperLanguage(
            rawValue: defaults.string(forKey: Self.languageKey) ?? ""
        ) ?? .automatic
        // F566: the same rule as `selectedEngine` above — a missing preference defaults to an
        // engine this Mac can run, and is not persisted, so the user's first pick is still theirs.
        self.localSummariesSupported = localSummariesSupported
        summarizationEngine = SummarizationEngine.initialSelection(
            stored: SummarizationEngine(rawValue: defaults.string(forKey: Self.summarizationEngineKey) ?? ""),
            isLocalSupported: localSummariesSupported
        )
        // `integer(forKey:)` returns 0 for a missing key, which is not in the offered set either,
        // so "absent" and "invalid" both fall back to 5 the same way (F461).
        let storedBackupRetention = defaults.integer(forKey: Self.backupRetentionKey)
        backupRetention = Self.offeredBackupRetentions.contains(storedBackupRetention)
            ? storedBackupRetention : 5
        // Off unless the user has explicitly turned it on (F183).
        linkImportEnabled = defaults.bool(forKey: Self.linkImportEnabledKey)
        watchedFolderEnabled = defaults.bool(forKey: Self.watchedFolderEnabledKey)
        watchedFolderPath = defaults.string(forKey: Self.watchedFolderPathKey)
        // Both settings are now loaded, so a later change to either is the user's (F323).
        didLoadWatchedFolderSettings = true
        // Reuse the probes already run above rather than hitting the filesystem twice.
        runtimeExecutableURL = whisperURL
        updateVocabularyPromptSupport(for: whisperURL)
        isQwenInstalled = qwenIsInstalled
        isSummarizerInstalled = isSummarizerModelInstalled()
        isAskEmbeddingInstalled = isAskEmbeddingModelInstalled()
        isDiarizationInstalled = isDiarizationModelInstalled()
        hasClaudeAPIKey = claudeKeyStore.read() != nil
        refreshRecordingPreflight()
        // F713: a lost race's re-read can drop a meeting whose job is running.
        store.afterConflictReread = { [weak self] in self?.stopJobsOfMeetingsNoLongerListed() }
    }

    var isRuntimeInstalled: Bool {
        runtimeExecutableURL != nil
    }

    /// Recomputes `runtimeSupportsVocabularyPrompt` for `executableURL`, never blocking (F509).
    ///
    /// Three cases:
    ///   - no executable at all → `true` (nothing to warn about, nothing to probe);
    ///   - a cache hit (same path + modification date already probed) → the cached answer,
    ///     synchronously, no subprocess spawned;
    ///   - a cache miss → `nil` ("not yet known": every reader treats this like `false`, so
    ///     vocabulary is omitted and no caveat shown) and, unless a probe for this exact key is
    ///     already in flight, one `Task.detached` that runs the real (slow) probe off the main
    ///     actor and reports back through `recordCarryInitialPromptProbeResult`.
    ///
    /// Called from `init` and every `refreshRuntime()` — including the one inside
    /// `beginTranscription(id:)`, so `beginTranscriptionForAllReady()` over N queued meetings calls
    /// this N times but starts at most one subprocess, because the second call onward sees either a
    /// cache entry or an in-flight probe and returns immediately.
    private func updateVocabularyPromptSupport(for executableURL: URL?) {
        guard let executableURL else {
            runtimeSupportsVocabularyPrompt = true
            return
        }
        let key = Self.carryInitialPromptCacheKey(for: executableURL)
        if let cached = carryInitialPromptCache[key] {
            runtimeSupportsVocabularyPrompt = cached
            return
        }
        runtimeSupportsVocabularyPrompt = nil
        guard !carryInitialPromptProbesInFlight.contains(key) else { return }
        carryInitialPromptProbesInFlight.insert(key)
        let probe = checkCarryInitialPromptSupport
        Task.detached(priority: .utility) { [weak self] in
            let result = probe(executableURL)
            await self?.recordCarryInitialPromptProbeResult(key: key, executableURL: executableURL, result: result)
        }
    }

    /// The main-actor half of `updateVocabularyPromptSupport`: stores the landed probe result and,
    /// only if `executableURL` is still the current runtime (a repair/reinstall mid-probe must not
    /// apply a stale answer to the new binary), publishes it.
    private func recordCarryInitialPromptProbeResult(
        key: CarryInitialPromptCacheKey, executableURL: URL, result: Bool
    ) {
        carryInitialPromptCache[key] = result
        carryInitialPromptProbesInFlight.remove(key)
        if runtimeExecutableURL == executableURL {
            runtimeSupportsVocabularyPrompt = result
        }
    }

    private static func carryInitialPromptCacheKey(for executableURL: URL) -> CarryInitialPromptCacheKey {
        let attributes = try? FileManager.default.attributesOfItem(atPath: executableURL.path)
        let modificationDate = attributes?[.modificationDate] as? Date
        return CarryInitialPromptCacheKey(path: executableURL.path, modificationDate: modificationDate)
    }

    /// A clear, one-line explanation for Settings whenever the installed `whisper` predates
    /// `--carry_initial_prompt` (F509) — shown only when it would otherwise matter: vocabulary is
    /// silently NOT sent to a meeting transcription rather than crashing every one of them, and a
    /// user with no vocabulary terms has nothing to be told. Also says nothing while the probe is
    /// still in flight (`runtimeSupportsVocabularyPrompt == nil`) — a transient "not yet known" is
    /// not a caveat worth showing.
    var vocabularyPromptUnsupportedNotice: String? {
        guard isRuntimeInstalled, runtimeSupportsVocabularyPrompt == false, !store.vocabulary.isEmpty else {
            return nil
        }
        return "This installed Whisper predates vocabulary support (needs openai-whisper 20250625"
            + " or newer), so Business Vocabulary is not sent to meeting transcriptions. Install"
            + " Local Whisper above to get a supported version."
    }

    var isSelectedEngineInstalled: Bool {
        selectedEngine == .qwenBalanced ? isQwenInstalled : isRuntimeInstalled
    }

    /// Why transcription cannot start, or nil when it can (F262).
    ///
    /// Replaces "Install the selected transcription model in Settings", which reads as false to a
    /// user who has just installed a model — it simply was not the selected one. This names both
    /// sides of the mismatch and points at the picker that fixes it.
    var transcriptionUnavailableMessage: String? {
        TranscriptionEngineAvailability.unavailableMessage(
            selected: selectedEngine,
            isWhisperInstalled: isRuntimeInstalled,
            isQwenInstalled: isQwenInstalled
        )
    }

    var isInstallingRecognitionRuntime: Bool {
        isInstallingRuntime || isInstallingQwenRuntime
    }

    /// Whether ANY model install is in flight. Every installer's own admission guard asks this one
    /// question (F228).
    ///
    /// The narrower `isInstallingRecognitionRuntime` above still exists because the transcription
    /// and recording paths genuinely only care about Whisper and Qwen — a summarizer download must
    /// not block a recording. Installers are different: two of them at once compete for network and
    /// disk, and both call `refreshRuntime()` when they finish, so the slower one reports its result
    /// against state the faster one has already replaced.
    ///
    /// One property rather than a clause added to each guard, because the asymmetry this replaced
    /// was built exactly that way: `installSpeakerDiarization` listed all four flags while
    /// `installLocalWhisper` and `installQwenASR` listed only the recognition pair, so neither of
    /// them refused during a speaker-analysis install — or, unnoticed when this was filed, during a
    /// summarizer install either. A flag added here in future is wrong in one place, not four.
    var isInstallingAnyRuntime: Bool {
        isInstallingRecognitionRuntime || isInstallingSummarizer || isInstallingDiarizationRuntime
            // F440: isInstallingAskEmbeddings installs into $target_directory/embedding-model
            // INSIDE the summarizer's own runtime directory (setup-ask-embeddings.sh), which
            // installSummarizer's swap replaces wholesale. Omitted here, the two installers were
            // not mutually exclusive: a Repair or Update started mid-download could swap the
            // whole Summarizer/ directory out from under a concurrent Ask embedding install, or
            // the embedding installer could write into a staging directory the summarizer install
            // was about to move aside.
            || isInstallingAskEmbeddings
    }

    /// Why "Install / Repair Local Whisper" or "Install / Repair Qwen3-ASR" cannot run right now, or
    /// nil when it can (F514). `installLocalWhisper`/`installQwenASR` refuse on exactly these six
    /// conditions; this is the same list, asked once. Before this, Settings' two buttons listed all
    /// six by hand and the Dictation tab's copy had quietly drifted to checking only its own
    /// `isInstalling…Runtime` flag — so a press there while, say, a transcription was running did
    /// nothing, with no progress and no message, the exact shape `isInstallingAnyRuntime` above
    /// already fixed once for the guards themselves. One property rather than a second hand-written
    /// list: a condition added to the guard in future is wrong in one place, not three.
    ///
    /// Read from whatever is actually holding the engine, exactly as `queuedTranscriptionWaitMessage`
    /// is, so a footnote built from this never claims the wrong thing is running.
    ///
    /// F567: the list itself moved into `installBlockedReason(for:)`, which every installer and its
    /// button now share; Whisper and Qwen have identical conditions, so this is that check for both.
    var recognitionRuntimeInstallBlockedReason: String? {
        installBlockedReason(for: .whisper)
    }

    /// Wires the reverse of dictation's own meeting-active guard: lets `startRecording()` refuse to
    /// start while dictation currently owns the microphone. See `AppEntry`'s `.task` for the call site.
    func configureDictationGuard(_ isActive: @escaping () -> Bool) {
        isDictationActive = isActive
    }

    /// Wires `isDictationModelDownloading` (F823); see `AppEntry`'s `.task` for the call site.
    func configureDictationModelDownload(_ isDownloading: @escaping () -> Bool) {
        isDictationModelDownloading = isDownloading
    }

    /// Lets a meeting ASR pass release inactive Quick Dictation helpers before it claims unified
    /// memory. This is intentionally separate from `configureDictationGuard`: the latter answers
    /// whether dictation owns the microphone; this one handles idle resident models.
    func configureIdleDictationModelRelease(_ release: @escaping @Sendable () async -> Void) {
        releaseIdleDictationModels = release
    }

    func configureIdleDictationRecognitionWarmUp(_ warm: @escaping () -> Void) {
        warmIdleDictationRecognition = warm
    }

    var isRecordingActive: Bool {
        switch recordingState {
        case .idle: return false
        default: return true
        }
    }

    /// Whether Start Recording is offered — by the record screen, the menu bar and ⌘R alike (F543).
    var canStartRecording: Bool {
        RecordingStartRule.isEnabled(
            isIdle: recordingState == .idle,
            isImporting: isImporting,
            isMicrophoneBusy: isMicrophoneBusy,
            isInstallingRecognitionRuntime: isInstallingRecognitionRuntime
        )
    }

    var isPreflightTestActive: Bool {
        switch preflightTest {
        case .idle: return false
        default: return true
        }
    }

    /// True while any capture path owns the microphone — a meeting recording, an active preflight
    /// phase, OR a preflight engine still tearing down after Cancel. That last case matters because
    /// `teardownPreflight()` publishes `.idle` immediately, but the `SCStream` isn't released until
    /// the cancelled task's `engine.cancel()` finishes; guarding only on the published phase would
    /// let a new capture (meeting, another test, or dictation) start on top of a still-closing
    /// stream. All capture-start guards and the dictation hotkey consult this.
    var isMicrophoneBusy: Bool {
        isRecordingActive || isPreflightTestActive || preflightRecorder != nil
    }

    var isSummarizing: Bool {
        activeSummarizationID != nil
    }

    func setClaudeAPIKey(_ key: String?) {
        claudeKeyStore.write(key)
        hasClaudeAPIKey = claudeKeyStore.read() != nil
    }


    var hasActiveTranscription: Bool {
        transcription.activeID != nil
    }

    /// Whether any meeting is waiting in the queue. Distinct from `hasActiveTranscription`, which is
    /// the running job only: a job queued behind Quick Dictation has no running job at all (F583).
    var hasQueuedTranscriptions: Bool {
        transcription.pendingCount > 0
    }

    func isQueuedForTranscription(_ id: UUID) -> Bool {
        transcription.isPending(id)
    }

    func refreshRuntime() {
        runtimeExecutableURL = findWhisperExecutable()
        updateVocabularyPromptSupport(for: runtimeExecutableURL)
        isQwenInstalled = checkQwenInstalled()
        isSummarizerInstalled = isSummarizerModelInstalled()
        isAskEmbeddingInstalled = isAskEmbeddingModelInstalled()
        isDiarizationInstalled = isDiarizationModelInstalled()
    }

    func refreshRecordingPreflight() {
        recordingPreflight = .inspect(storageDirectory: store.rootDirectory)
    }

    /// Asks macOS for screen and system audio recording access (F565). Seams, so a test presses
    /// "Allow…" without a TCC prompt or System Settings opening on the machine running it.
    var requestScreenCaptureAccess: @MainActor () -> Bool = { CGRequestScreenCaptureAccess() }
    var openScreenCaptureSettings: @MainActor () -> Void = {
        NSWorkspace.shared.open(AppModel.screenCaptureSettingsURL)
    }
    /// System Settings ▸ Privacy & Security ▸ Screen & System Audio Recording.
    nonisolated static let screenCaptureSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!

    /// The preflight row's "Allow…" (F565).
    ///
    /// On a fresh Mac `CGPreflightScreenCaptureAccess()` is false because nothing has asked yet, and
    /// WhisperMeet is listed in System Settings only once something has — which used to be Start or
    /// Test Recording alone. So the row's "Enable, then quit with ⌘Q" sent a new user to a list with
    /// nothing in it to enable. Asking here puts it there; when that does not grant access outright,
    /// the pane is opened at the switch the user now needs. (macOS may show a prompt of its own on
    /// the first ask; this code does not depend on what it offers, and opening the pane as well
    /// means the click is never one that does nothing.)
    func requestSystemAudioAccess() {
        if !requestScreenCaptureAccess() {
            openScreenCaptureSettings()
        }
        refreshRecordingPreflight()
    }

    /// Whether a library-changing action may proceed, explaining the refusal through `alertMessage`
    /// — the channel these entry points already use. Mirrors `MeetingStore.mutationIsAllowed()`, which
    /// covers the write itself; this covers the work that leads up to one (F187).
    ///
    /// Callers MUST invoke this BEFORE doing that work. Import copies the media file into the library
    /// and transcription runs a speech model for minutes, and each only then reaches a `store.upsert`
    /// or `store.update` that a degraded store silently refuses — so without this the user waits out
    /// the whole job, is told nothing, and in the import case is left with audio sitting in the
    /// library that nothing will ever index.
    ///
    /// Also refused while a restore is copying files (F506), for the same reason in a different
    /// state: the store would refuse the write the work leads up to, and a transcription started
    /// now would write its result into the restored meeting when it finished.
    private func libraryAcceptsChanges(_ action: String) -> Bool {
        guard let refusal = libraryRefusal(action) else { return true }
        alertMessage = refusal
        return false
    }

    /// The reason `libraryAcceptsChanges(action)` would refuse, or nil when it would not — without
    /// setting anything. For a caller whose answer is shown somewhere other than the window's alert,
    /// which sits behind an open sheet (F539). One function, so the refusal and its order (a restore
    /// in progress before a read-only library) cannot drift between the two kinds of caller.
    private func libraryRefusal(_ action: String) -> String? {
        if store.isRestoringLibrary { return Self.libraryRestoringMessage(action) }
        if store.isDegraded { return ReadOnlyLibraryNotice.actionRefused(action) }
        return nil
    }

    /// The message `libraryIsNotBeingRestored` reports, factored out so `libraryRefusal(_:)` — which the
    /// watched folder's precompute and Second Opinion's Replace call (F835) — gives the identical refusal
    /// without the side effect of setting `alertMessage` (F454 follow-up review): one string, so the
    /// callers cannot drift apart in wording.
    static func libraryRestoringMessage(_ action: String) -> String {
        "\(action) cannot start while your library is being restored. Try again when the restore finishes."
    }

    /// Refuses `action`, with a reason, while a whole-library restore is running (F506).
    private func libraryIsNotBeingRestored(_ action: String) -> Bool {
        guard store.isRestoringLibrary else { return true }
        alertMessage = Self.libraryRestoringMessage(action)
        return false
    }

    /// Rebuilds one interrupted recording folder from its raw tracks. Injectable so both callers
    /// are testable — startup recovery's per-orphan resilience (F47) and the failed-stop path that
    /// rebuilds this instance's own folder (F256) — and defaults to the real rebuild.
    var recoverInterruptedRecording: @Sendable (URL) throws -> RecoveredRecording? = {
        try InterruptedRecordingRecovery.recover(in: $0)
    }

    /// One sample of what is being written in an orphaned folder, taken twice by startup recovery to
    /// refuse a folder that is growing (F279). Injectable so a writer can be simulated without one
    /// racing a clock (F453); defaults to the real sample.
    var sampleRecordingFolderLiveness: @Sendable (URL) -> RecordingFolderLiveness.Sample = {
        RecordingFolderLiveness.sample(in: $0)
    }

    /// Whether some process has a file open (F946): startup recovery's positive sign that a link
    /// import's writer is alive, beside the growth samples, and the condition under which recovery
    /// removes a link import's unfinished WAV (F894). Injectable in the same F47 shape; defaults to
    /// the kernel's answer (`RecordingFolderLiveness.openState(of:)`).
    var importFileOpenState: @Sendable (URL) -> RecordingFolderLiveness.OpenState = {
        RecordingFolderLiveness.openState(of: $0.path)
    }

    /// The names of the processes holding a file open (F973), so the launch notice for a link
    /// import left alone can say what to quit. Same F47 shape; defaults to the kernel's answer
    /// (`RecordingFolderLiveness.holderNames(of:)`).
    var importFileHolderNames: @Sendable (URL) -> [String] = {
        RecordingFolderLiveness.holderNames(of: $0.path)
    }

    /// F704 round 2: the original each meeting's linked recording points at, as last checked off the
    /// main actor (`refreshLinkedRecordingOffer(id:)`). The meeting page reads this, never the
    /// filesystem: the original can sit on a share that has stopped answering, and a `stat` there can
    /// block for the share's timeout.
    @Published var linkedRecordingOffers: [UUID: URL] = [:]
    /// Meetings whose linked recording is being copied in, so a second click is turned away and the
    /// button is disabled meanwhile.
    @Published var copyingLinkedRecordingIDs: Set<UUID> = []
    /// Asks what a recording links to (`AppModel.linkedOriginal(of:)`). Injectable in the F47 shape, so
    /// a test can see where it runs.
    var linkedRecordingProbe: @Sendable (URL) -> URL? = { AppModel.linkedOriginal(of: $0) }

    /// Writes one indexed capture's missing `source-tracks.json` from the alignment its session kept
    /// (F753), returning whether it wrote one. Injectable in the F47 shape; defaults to the real core
    /// (`SourceTrackManifest.writeFromCapturedAlignment`), which writes nothing it cannot measure.
    var retrySourceTrackManifest: @Sendable (URL) -> Bool = { directory in
        (try? SourceTrackManifest.writeFromCapturedAlignment(in: directory)) ?? false
    }

    /// Converts an interrupted link import's download into the `recording.wav` the import was
    /// making, and returns it (F453; `InterruptedLinkImportExtraction`). Injectable so startup
    /// recovery's handling is tested without ffmpeg. The default runs the user's ffmpeg, killed only
    /// when its output stops growing for `linkImportConversionStallLimit` (F912; the launch's own
    /// wait is `linkImportConversionWait`), and in a test process refuses as if none were installed
    /// (F442), so an unstubbed test never runs a real subprocess or depends on what the host has
    /// installed.
    ///
    /// A conversion whose output keeps growing is bounded too (F989): `timeLimit` is derived from the
    /// download's own length (`InterruptedLinkImportExtraction.conversionTimeLimit`), read the way
    /// recovery reads it elsewhere (AVAudioFile), or from its size when that cannot open it.
    var finishInterruptedLinkImportExtraction: @Sendable (URL) async throws -> URL = { download in
        guard TestProcess.allowsRealAccess(to: "ffmpeg") else { throw MediaDownloadError.ffmpegMissing }
        let downloadBytes = (try? FileManager.default.attributesOfItem(atPath: download.path)[.size] as? NSNumber)?.int64Value
        return try await InterruptedLinkImportExtraction.finish(
            download: download,
            ffmpeg: MediaDownloadRuntime.findFFmpeg(),
            timeLimit: InterruptedLinkImportExtraction.conversionTimeLimit(
                downloadSeconds: DecodedAudio.declaredDuration(of: download), downloadBytes: downloadBytes
            ),
            outputStallTimeout: AppModel.linkImportConversionStallLimit
        )
    }

    /// How long startup recovery waits for one interrupted link import's conversion before leaving
    /// it to finish in the background (F912). `linkImportConversionTimeLimit` in the app; a test
    /// shortens it.
    var linkImportConversionWait: TimeInterval = AppModel.linkImportConversionTimeLimit

    /// Runs one reviewed source-tracks rebuild (F267/F459). Injectable in the same F47 shape as
    /// `recoverInterruptedRecording` above, so a test can hold the (real, detached) work open long
    /// enough to observe `sourceRebuildRunningID` while it runs. Defaults to the real rebuild.
    var performSourceTracksRebuild: @Sendable (SourceRebuild.Offer) throws -> RecoveredRecording? = {
        try SourceRebuild.rebuild($0)
    }

    /// Runs the read-only integrity check for one meeting's on-disk audio. Injectable so the library
    /// sweep is testable with a fake finding, mirroring F47's recover seam; defaults to the real
    /// checker. Never opens, deletes, or rewrites audio (F83 wires the F66 core).
    var checkMeetingIntegrity: @Sendable (MeetingIntegrityDescriptor) -> [IntegrityFinding] = {
        MeetingIntegrityChecker.check($0)
    }

    /// Runs the Qwen installer's recovery-only reclaim over a runtime directory (restores an orphaned
    /// complete backup, removes abandoned artifacts). Injectable so the startup wiring is testable
    /// without spawning a real process; defaults to invoking the bundled `setup-qwen-asr.sh` with
    /// `QWEN_INSTALL_RECOVERY_ONLY=1` — the tested F33 core. Returns the reclaim's exit status.
    var runQwenInstallRecovery: @Sendable (URL) async -> Int32 = { runtimeDirectory in
        await AppModel.spawnQwenInstallRecovery(runtimeDirectory: runtimeDirectory)
    }

    /// The same for the local-summarizer runtime (F167). `setup-local-summarizer.sh` already
    /// reclaims orphaned `.Summarizer-backup-*` / `.Summarizer-install-*` artifacts, but only when
    /// the user next opens the installer — so after a crash mid-install the previous model could sit
    /// in a hidden backup with `Summarizer/` gone, reporting "not installed", indefinitely. Qwen
    /// (F33) and speaker analysis (F219) both got a launch reclaim; this completes the set.
    var runSummarizerInstallRecovery: @Sendable (URL) async -> Int32 = { runtimeDirectory in
        await AppModel.spawnSummarizerInstallRecovery(runtimeDirectory: runtimeDirectory)
    }

    /// Builds the summarizer for the selected engine. Injectable so the engine-selection + style
    /// wiring is testable without a network call or a local model; defaults to the real engines —
    /// the keyless on-device `LocalSummarizer` for `.local`, `ClaudeSummarizer` for `.claude`
    /// (F164 extends the F81 seam).
    var makeSummarizer: @Sendable (SummarizationEngine, String) -> MeetingSummarizer = { engine, apiKey in
        switch engine {
        case .local: return LocalSummarizer()
        case .claude: return ClaudeSummarizer(apiKey: apiKey)
        }
    }

    /// Whether the on-device summarization model is installed. Injectable so the install-required
    /// guard and the Settings state are testable without a real runtime; defaults to the real check
    /// (F164). Mirrors the `isQwenInstalled` predicate but behind a seam for headless wiring tests.
    var isSummarizerModelInstalled: @Sendable () -> Bool = { SummarizerRuntime.isInstalled() }

    /// Proposes transcript corrections with the on-device model (F165). Injectable so the correction
    /// wiring is testable without a real model; defaults to the real `LocalTranscriptCorrector`.
    var proposeTranscriptCorrections: @Sendable (
        _ transcript: String, _ vocabulary: [String], _ reference: String?
    ) async throws -> [TranscriptCorrection] = { transcript, vocabulary, reference in
        try await LocalTranscriptCorrector().correct(
            transcript: transcript, vocabulary: vocabulary, reference: reference
        )
    }

    /// Whether the on-device correction helper (`correct_local.py`) is installed alongside the model
    /// (F165). Injectable for headless tests; defaults to the real check.
    var isCorrectionModelInstalled: @Sendable () -> Bool = { SummarizerRuntime.isCorrectionHelperInstalled() }

    /// Whether the pinned speaker-analysis runtime is installed (F219). Injectable so the admission
    /// guard is testable without the real runtime, mirroring `isSummarizerModelInstalled`.
    ///
    /// It probes the FluidAudio Core ML bundles the runtime now loads, not the sherpa-onnx tree
    /// (F216): a machine carrying the old ONNX payload cannot run this analyzer, so reporting it as
    /// installed would enable a menu entry whose first run fails on missing models.
    var isDiarizationModelInstalled: @Sendable () -> Bool = { FluidAudioDiarizationRuntime.isInstalled() }

    /// Where the pinned speaker-analysis runtime lives. Held as a property rather than called at each
    /// use site so a test can point the install and the launch reclaim at a temp directory (F219).
    /// Unset, it is this model's library's `Runtime/Diarization` (F655) — the managed runtime in the
    /// app, and never the user's real one in a test.
    var diarizationRuntimeDirectory: URL {
        get { diarizationRuntimeDirectoryOverride ?? runtimeDirectory(for: .diarization) }
        set { diarizationRuntimeDirectoryOverride = newValue }
    }
    private var diarizationRuntimeDirectoryOverride: URL?

    /// Runs the bundled `setup-speaker-diarization.sh` over a runtime directory. Injectable so the
    /// install wiring is testable without a 60 MB download or a spawned process; defaults to the real
    /// runner, which mirrors `runQwenInstaller` (F219).
    var runDiarizationInstaller: @Sendable (
        _ scriptURL: URL, _ runtimeDirectory: URL
    ) async throws -> Void = { scriptURL, runtimeDirectory in
        try await AppModel.spawnDiarizationInstaller(
            scriptURL: scriptURL, runtimeDirectory: runtimeDirectory
        )
    }

    /// Finds a bundled installer script by resource name (F567). A seam so a headless test can hand
    /// an install a stub script. The default deliberately has no checkout fallback: in a test binary
    /// that fallback would find the REAL installers and run them against the real Application
    /// Support runtime. (The launch reclaims do use that fallback, via `spawnInstallRecovery`; what
    /// keeps a test's reclaim out of the real runtime is that they look only in the runtime of the
    /// model's own library, `libraryRuntimeDirectory` — F655.)
    var installerScriptURL: @Sendable (String) -> URL? = {
        Bundle.main.url(forResource: $0, withExtension: "sh")
    }

    /// Runs one installer job for Local Whisper, Qwen3-ASR or the local summarizer (F567). Defaults
    /// to the real runner; a test rewrites the job onto a temp runtime and runs that for real.
    /// Speaker analysis keeps its own `runDiarizationInstaller` seam (F219), whose default calls the
    /// same runner.
    var runInstallerJob: @Sendable (InstallerJob) async throws -> Void = { job in
        try await AppModel.runInstallerScript(job)
    }

    /// Runs the speaker-analysis installer's recovery-only reclaim over a runtime directory (restores
    /// an orphaned complete backup, removes abandoned artifacts). Injectable so the startup wiring is
    /// testable without spawning a real process; defaults to invoking the bundled script with
    /// `DIARIZATION_INSTALL_RECOVERY_ONLY=1` — the same arrangement F33 established for Qwen. Returns
    /// the reclaim's exit status.
    var runDiarizationInstallRecovery: @Sendable (URL) async -> Int32 = { runtimeDirectory in
        await AppModel.spawnDiarizationInstallRecovery(runtimeDirectory: runtimeDirectory)
    }

    /// Runs Local Whisper's recovery-only reclaim for the venv at the given URL (F520). The same
    /// injectable arrangement as the three reclaims above; the default runs the bundled
    /// `setup-local-whisper.sh` with `WHISPER_INSTALL_RECOVERY_ONLY=1` over the venv's parent.
    var runWhisperInstallRecovery: @Sendable (URL) async -> Int32 = { venvDirectory in
        await AppModel.spawnInstallRecovery(runtimeDirectory: venvDirectory, for: .whisper)
    }

    /// Where the launch reclaim looks for Local Whisper's venv (F520) — a property, like
    /// `diarizationRuntimeDirectory`, so a test can point `performStartupRecovery` at a temp one.
    /// Unset, it is this model's library's `Runtime/venv` (F655).
    var whisperVenvDirectory: URL {
        get { whisperVenvDirectoryOverride ?? runtimeDirectory(for: .whisper) }
        set { whisperVenvDirectoryOverride = newValue }
    }
    private var whisperVenvDirectoryOverride: URL?

    /// The running install of each runtime, so its Cancel button and Quit can stop it (F520).
    /// Written only by `launchInstall`/`cancelInstall` in ModelInstalls.swift.
    var installTasks: [ModelInstallComponent: Task<Void, Never>] = [:]
    /// Installs whose Cancel has been pressed and whose script is still restoring (F520).
    @Published var cancellingInstalls: Set<ModelInstallComponent> = []

    /// Locates the installed local-Whisper executable. Injectable so a headless test can put the app
    /// into the "a transcription is running" state: `beginTranscription` refuses without an installed
    /// engine and re-probes the filesystem itself, which left every "refuse while transcribing" guard
    /// unreachable from a test (F219). Defaults to the real probe, so behaviour is unchanged.
    var findWhisperExecutable: @Sendable () -> URL? = { LocalWhisperRuntime.findExecutable() }
    /// The `--carry_initial_prompt` capability probe, as a seam for the same reason
    /// `findWhisperExecutable` is one: a headless test drives an incapable-fallback stub through
    /// this rather than shelling out to a real `whisper --help` (F509).
    var checkCarryInitialPromptSupport: @Sendable (URL) -> Bool = {
        LocalWhisperRuntime.supportsCarryInitialPrompt(at: $0)
    }
    /// The Qwen install probe, as a seam for the same reason `findWhisperExecutable` is one (F262).
    ///
    /// `refreshRuntime()` must go through both seams, not just this one's Whisper sibling. Until it
    /// did, an install state injected at construction was silently discarded by the first
    /// `refreshRuntime()` — which `stopRecording` and `adoptImportedRecording` each call immediately
    /// before their install gate. That made a pinned test state useless and was invisible on a
    /// machine with the runtimes present; CI caught it.
    var checkQwenInstalled: @Sendable () -> Bool = { QwenASRRuntime.isInstalled() }

    /// Runs a transcription engine on a WAV and returns the result WITHOUT persisting. Injectable so the
    /// second-opinion (F88) and per-segment re-run (F92) flows are testable with a stub engine; when nil,
    /// `executeEngine` performs the real Qwen/Whisper dispatch.
    var runTranscriptionEngineOverride: ((MeetingTranscriptionSelection, URL) async throws -> TranscriptionResult)?

    /// The folder an engine run mixes into and sweeps of dead processes' mix folders (F965). The real
    /// temporary folder in the app; a test names a folder of its own, and in a test process the sweep
    /// of the real one is refused (F937's rule: a test never deletes from a folder it does not own).
    var engineScratchDirectory: URL = FileManager.default.temporaryDirectory

    /// `runTranscriptionEngineOverride` for a stub that reports progress (F935): it is handed the
    /// run's progress callback, so a test can drive `apply(progress:)` through the real path a
    /// Whisper run takes. Consulted before the plain override; nil in the app.
    var runTranscriptionEngineWithProgressOverride: ((
        MeetingTranscriptionSelection, URL, @escaping @Sendable (LocalTranscriptionProgress) async -> Void
    ) async throws -> TranscriptionResult)?

    /// Builds the Whisper client `executeEngine` runs (F533). Production is the standard client: the
    /// app's model folder, the standard piece policy (a recording over 45 minutes is transcribed in
    /// pieces), and the `ffmpeg` Whisper itself would find. A seam, unlike
    /// `runTranscriptionEngineOverride`, so a headless test keeps the REAL client — the splitting is
    /// the behaviour under test — while giving it a stub `ffmpeg`, a scratch folder and a short piece.
    var makeWhisperClient: @Sendable (URL) -> LocalWhisperClient = { executableURL in
        LocalWhisperClient(
            executableURL: executableURL, modelDirectory: LocalWhisperRuntime.modelDirectory(),
            downloadStallTimeout: AppModel.meetingModelDownloadStallTimeout
        )
    }

    /// How long a meeting run's first-use Whisper model download may stand still before it is stopped
    /// and the meeting fails with the reason, retryable (F901) — the dictation download's window
    /// (`BatchWhisperDictationEngine.downloadStallTimeout`, F860, and the warm helper's F522). The bar
    /// moves several times a second on a working connection, so three still minutes is a dead one.
    nonisolated static let meetingModelDownloadStallTimeout: TimeInterval = 180

    /// Lines a link import's captions up against its transcript (F740). Injectable so a test can see
    /// what it is given and where it runs; defaults to the real comparison.
    var compareCaptions: @Sendable ([TranscriptSegment], [TranscriptSegment]) -> [CaptionComparison.Row] = {
        CaptionComparison.compare(transcript: $0, captions: $1)
    }

    /// Lines up the stored transcript with the other engine's (F542). Injectable so a test can see
    /// where it runs; defaults to the real comparison.
    var compareTranscripts: @Sendable ([TranscriptSegment], [TranscriptSegment]) -> [TranscriptComparisonSpan] = {
        TranscriptComparison.compare($0, $1)
    }

    /// Spans of the most recent cross-engine "second opinion", for the review sheet (F88).
    @Published var secondOpinionSpans: [TranscriptComparisonSpan]?
    /// True when the most recent second-opinion run failed to produce a comparison — so the sheet can
    /// show an error instead of rendering nil spans as "no differences" (F142).
    @Published var secondOpinionFailed = false
    /// The meeting whose second opinion is currently running, so ONLY that meeting's button shows a
    /// spinner (not every meeting's, which the global flag caused). nil when idle (F88 UX).
    @Published private(set) var secondOpinionRunningID: UUID?
    /// Live progress of the in-flight second-opinion engine run, so the sheet can show a determinate bar
    /// instead of a featureless spinner (F88 UX).
    @Published private(set) var secondOpinionProgress: LocalTranscriptionProgress?
    /// The engine being run for the second opinion, for the progress label (F88 UX).
    @Published private(set) var secondOpinionEngine: MeetingTranscriptionEngine?
    /// True while a second-opinion or segment re-run engine pass is in flight (F88/F92).
    @Published private(set) var isRunningAuxiliaryEngine = false
    /// Why the most recent second opinion has no comparison, when the reason is not an engine failure
    /// — the sheet says it instead of its generic "couldn't run" line (F512). nil otherwise.
    @Published private(set) var secondOpinionFailureReason: String?
    /// The meeting whose segment re-run is in flight, for its progress row and Cancel (F512).
    @Published private(set) var segmentReTranscriptionRunningID: UUID?
    /// The in-flight second opinion or segment re-run, held so it can be cancelled (F512). The two
    /// never overlap — both claim `isRunningAuxiliaryEngine` — so one handle serves both; speaker
    /// analysis keeps its own `diarizationTask`.
    private var auxiliaryEngineTask: Task<Void, Never>?

    /// The meeting whose speaker analysis is running, or nil. Scoped to an id — never a global Bool —
    /// so another meeting's view never shows this run as its own (F156/F173's lesson, F219).
    @Published private(set) var diarizationRunningID: UUID?
    /// Fraction complete (0...1) of the in-flight analysis, so the sheet shows a determinate bar
    /// instead of a featureless spinner. nil when idle.
    @Published private(set) var diarizationProgress: Double?
    /// True while the speaker-analysis installer owns the machine. Set by the installer wiring; read
    /// here so analysis never starts on top of a half-installed runtime (F219).
    @Published private(set) var isInstallingDiarizationRuntime = false
    /// Whether the pinned speaker-analysis runtime is on disk, refreshed alongside the other runtimes
    /// so Settings can offer Install / Repair (F219).
    @Published private(set) var isDiarizationInstalled = false
    /// The install row's plain-language status line — what is happening, or what happened. Mirrors
    /// `qwenInstallationMessage`; nil until an install is attempted (F219).
    @Published private(set) var diarizationInstallationMessage: String?
    /// Bumped whenever a meeting's stored speaker analysis changes. `PlayableTranscriptView` watches
    /// it to rebuild its precomputed label map; nothing else reads it (F220).
    @Published private(set) var speakerOverlayRevision = 0
    /// The in-flight analysis, held so `cancelSpeakerDiarization()` can stop it.
    private var diarizationTask: Task<Void, Never>?
    /// One meeting's computed overlay, keyed by the timings it was computed from. Single-entry on
    /// purpose: exactly one transcript is on screen at a time, so this bounds memory while still
    /// keeping the 4 Hz playback tick off the sidecar read and the turn/segment walk (the F160 rule).
    private var speakerOverlayCache: (meetingID: UUID, fingerprint: String, presentation: SpeakerOverlayPresentation?)?

    /// Starts the process-wide idle-sleep assertion held for the life of one heavy engine pass — a
    /// transcription, Second Opinion, a segment re-run, or speaker analysis (F560). Before this, the
    /// only `beginActivity` in the app was the capture's own
    /// (`AudioCaptureEngine.beginRecordingActivity`), so a multi-hour Whisper Large pass run after
    /// Stop, on a laptop whose lid stayed open past the display's idle-sleep timer, was suspended
    /// partway through.
    ///
    /// Injectable, in the same `@Sendable` style as `recoverInterruptedRecording` and
    /// `runSpeakerDiarization`, so a test can watch begin/end without touching real OS power state.
    var beginEngineActivity: @Sendable (String) -> NSObjectProtocol? = { reason in
        ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
    }
    /// Ends an assertion `beginEngineActivity` started. A no-op on `nil` — the real `beginActivity`
    /// can decline and return one, exactly as `AudioCaptureEngine`'s own comment on `recordingActivity`
    /// notes — so this never force-unwraps it.
    var endEngineActivity: @Sendable (NSObjectProtocol?) -> Void = { activity in
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
    }

    /// Runs `body` with the idle-sleep assertion held for its whole lifetime, released via `defer`
    /// when `body` returns (F560).
    ///
    /// `body` is `() async -> T`, not `throws` — every call site's own `do`/`catch` already swallows
    /// cancellation and errors before returning, so the only exit this ever sees is an ordinary
    /// return, including one that followed a caught cancellation or a caught error inside `body`.
    /// `defer` covers that uniformly; there is no thrown-error exit for it to additionally guard.
    func withEngineActivityHeld<T>(reason: String, _ body: () async -> T) async -> T {
        let activity = beginEngineActivity(reason)
        defer { endEngineActivity(activity) }
        return await body()
    }

    /// Runs the given engine selection on a recording (or clip) and returns the result without touching
    /// the store. Extracted from `performTranscription` so second-opinion/segment-rerun share one code
    /// path; the override seam lets tests substitute a stub.
    func executeEngine(
        _ selection: MeetingTranscriptionSelection,
        on url: URL,
        failureLogURL: URL? = nil,
        onProgress: @escaping @Sendable (LocalTranscriptionProgress) async -> Void = { _ in }
    ) async throws -> TranscriptionResult {
        // The systematic backstop (F187). Every heavy engine pass — full transcription, per-segment
        // re-run, second opinion — is admitted here, and nowhere else. The per-entry-point
        // `libraryAcceptsChanges` guards are what the user should normally hit, because they name the
        // action they attempted; this one exists for the entry point NOBODY REMEMBERED TO GUARD.
        // Three consecutive passes over this branch enumerated "every mutating entry point" by
        // grepping `store.upsert`/`store.update` call sites, and each missed one, because the
        // expensive work and the refused write live in different functions. So the guarantee is
        // placed where it cannot be missed by inspection: minutes of model time are never spent on a
        // library that will refuse to save the result. It sits ABOVE the override branch on purpose —
        // not even a stubbed engine runs while degraded.
        guard !store.isDegraded else { throw MeetingStoreError.engineRunIsReadOnly }
        // Entry points normally reject this sooner with a specific alert, but this central boundary
        // closes the queue/race hole for every heavy engine pass, including a direct auxiliary call.
        guard !isDictationActive() else { throw EngineAdmissionError.dictationActive }
        // A Qwen dictation helper and optional 4B/8B refiner can otherwise remain resident for five
        // minutes, materially slowing this ASR + alignment process through unified-memory pressure.
        // The configured closure waits for their children to exit before the selected engine begins.
        await releaseIdleDictationModels()
        // F942: a recording with several audio tracks, or with more than two channels, is mixed into
        // one 16 kHz mono WAV before any engine hears it. Each engine's own decode keeps one track of a
        // container (Whisper's ffmpeg, Qwen's afconvert transcode), and of more than two channels with
        // no layout afconvert keeps channel 1 and ffmpeg drops the one it guesses is LFE (of 3, 6 or 8
        // channels; it mixes 4 unevenly). Above the
        // override, so a stubbed engine is handed exactly what a real one would be. The mix is a temp
        // file of this run's, removed when the run ends; the recording is only read. The folder is
        // named for this process and the folders of processes that have exited are removed first
        // (F965): the `defer` cannot run when the process dies, and the mix is about 115 MB an hour.
        // A test process never sweeps the real temporary folder (F937); a test names its own.
        let scratch = engineScratchDirectory
        let sweeps = scratch.standardizedFileURL.path != FileManager.default.temporaryDirectory.standardizedFileURL.path
            || TestProcess.allowsRealAccess(to: Self.mixFolderSweepRefusal)
        let mixDirectory = scratch.appendingPathComponent(
            OwnedTemporaryFolders.name(prefix: Self.mixFolderPrefix), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: mixDirectory) }
        let url = try await Task.detached(priority: .userInitiated) {
            if sweeps { OwnedTemporaryFolders.removeAbandoned(in: scratch, prefix: Self.mixFolderPrefix) }
            return try await RecordingMixer.mixIfNeeded(url, into: mixDirectory)
        }.value ?? url
        if let override = runTranscriptionEngineWithProgressOverride {
            return try await override(selection, url, onProgress)
        }
        if let override = runTranscriptionEngineOverride {
            return try await override(selection, url)
        }
        if selection.engine == .qwenBalanced {
            guard isQwenInstalled else { throw QwenASRError.runtimeNotInstalled }
            var client = QwenASRClient(
                pythonExecutableURL: QwenASRRuntime.pythonExecutable(),
                helperScriptURL: QwenASRRuntime.helperScript(),
                modelDirectory: QwenASRRuntime.modelDirectory(),
                alignerDirectory: QwenASRRuntime.alignerDirectory()
            )
            client.failureLogURL = failureLogURL
            return try await client.transcribe(recordingAt: url, language: selection.language, onProgress: onProgress)
        } else {
            guard let executableURL = runtimeExecutableURL,
                  let whisperModel = selection.engine.whisperModel else {
                throw LocalWhisperError.runtimeNotInstalled
            }
            var client = makeWhisperClient(executableURL)
            client.failureLogURL = failureLogURL
            // F509: an older Homebrew/pipx `whisper` predates `--carry_initial_prompt`, which
            // `commandArguments` adds unconditionally the moment `keyterms` is non-empty — that
            // flag exits argparse with status 2 on every such meeting. Omitting the vocabulary
            // there keeps the meeting transcribing instead of failing it every time; the gap is
            // named in Settings via `vocabularyPromptUnsupportedNotice`. `nil` (probe still in
            // flight) omits it too — `== true` is the only case that sends it.
            let keyterms = runtimeSupportsVocabularyPrompt == true ? store.promptVocabulary : []
            return try await client.transcribe(
                recordingAt: url,
                // The engine's `initial_prompt` is budgeted, so it takes the capped view — the stored
                // list is no longer trimmed to fit it (F187).
                options: .accuracyFirst(model: whisperModel, language: selection.language, keyterms: keyterms),
                onProgress: onProgress
            )
        }
    }

    /// Why Second Opinion, Correct Toward Vocabulary or Apply Replacement Rules refused a hand-edited
    /// transcript (F874): each proposes against the stored lines, which no longer describe the text.
    /// The Improve menu greys all three for the same reason, and its footnote starts the same way.
    static let improveToolRefusedForEdits = "Unavailable after manual edits — this tool works on the original transcription, and this transcript was edited by hand."

    /// Kick off a second opinion (F88); guarded so it never runs alongside a transcription or another
    /// auxiliary pass. The heavy work is in `computeSecondOpinion`, which tests await directly.
    ///
    /// Returns whether the run started, so the view opens the review sheet only for a run it can
    /// show — a refusal is the alert alone, never a sheet with nothing in it (F512).
    @discardableResult
    func requestSecondOpinion(id: UUID) -> Bool {
        guard !hasActiveTranscription, !isRunningAuxiliaryEngine else {
            alertMessage = "Finish the current transcription before requesting a second opinion."
            return false
        }
        guard !isDictationActive() else {
            alertMessage = "Finish the current Quick Dictation before requesting a second opinion."
            return false
        }
        // Guarded here as well as in the worker, so the refusal is one immediate message rather than
        // one raised from inside a detached task after the engine flag was already claimed (F187).
        guard libraryAcceptsChanges("Requesting a second opinion") else { return false }
        if let refusal = refusalWhileShrinking(id, "A second opinion") {
            alertMessage = refusal
            return false
        }
        // F874: the menu greys this for an edited transcript; refused here too, so no other caller
        // can compare the original lines and offer them for Replace (which refuses an edited one).
        if let meeting = store.meeting(id: id), store.isTranscriptEdited(meeting) {
            alertMessage = Self.improveToolRefusedForEdits
            return false
        }
        secondOpinionFailed = false
        secondOpinionFailureReason = nil
        secondOpinionSpans = nil
        secondOpinionProgress = nil
        secondOpinionRunningID = id
        isRunningAuxiliaryEngine = true
        auxiliaryEngineTask = Task {
            await computeSecondOpinion(id: id)
            secondOpinionRunningID = nil
            secondOpinionProgress = nil
            secondOpinionEngine = nil
            auxiliaryEngineTask = nil
            endAuxiliaryEngineRun()
        }
        return true
    }

    /// Stops the in-flight second opinion (F512). Its own epilogue releases the engine and starts
    /// whatever queued behind it; nothing is written, because only Replace writes.
    func cancelSecondOpinion() {
        guard secondOpinionRunningID != nil else { return }
        auxiliaryEngineTask?.cancel()
    }

    /// Why Second Opinion cannot compare this transcript: the comparison is line by line against the
    /// stored timestamped segments, and there are none. One sentence for both the menu's footnote
    /// and the sheet, so the two cannot drift apart (F512).
    static let secondOpinionNeedsTimestampsMessage =
        "Second Opinion compares the two engines line by line, and this transcript has no timestamped lines to compare."

    /// Runs the non-selected engine on the meeting's recording and stores the comparison spans. Never
    /// overwrites the stored transcript — only `applySecondOpinionSpan` does, on explicit user action.
    func computeSecondOpinion(id: UUID) async {
        // A second opinion is the single most expensive thing the app does — a whole second ASR pass
        // over the entire recording — and its ONLY product, `secondOpinionSpans`, can be consumed
        // solely through `applySecondOpinionSpan`, whose `store.update` a degraded store refuses. So
        // without this the user waits out a full re-transcription, reviews the divergences, and every
        // Replace click silently does nothing (F187).
        guard libraryAcceptsChanges("Requesting a second opinion") else { return }
        // F512: these returned without a word, which left the sheet on "Preparing…" for good — it
        // shows that whenever nothing is running, nothing failed and there are no spans.
        guard let meeting = store.meeting(id: id), meeting.status == .completed else {
            failSecondOpinion("This meeting has no finished transcript to compare against.")
            return
        }
        guard !meeting.segments.isEmpty else {
            failSecondOpinion(Self.secondOpinionNeedsTimestampsMessage)
            return
        }
        // F874: before the engine, as `requestSecondOpinion` refuses — a whole second pass compared
        // against lines that no longer describe the text, every Replace of which would be refused.
        guard !store.isTranscriptEdited(meeting) else {
            failSecondOpinion(Self.improveToolRefusedForEdits)
            return
        }
        secondOpinionFailed = false
        secondOpinionFailureReason = nil
        // Run the genuine OTHER engine relative to the engine that produced this transcript (recorded on
        // the meeting), not current Settings — otherwise a Settings change could re-run the same engine (F142).
        let producedBy = meeting.transcriptionEngine ?? selectedEngine
        let other: MeetingTranscriptionEngine = producedBy == .qwenBalanced ? .whisperLarge : .qwenBalanced
        secondOpinionEngine = other
        // The language the meeting's own run asked for, not Settings' (F574) — the rule a segment
        // re-run follows (F471): a pin only when that run was pinned, else Automatic. Settings are
        // for the next meeting, and a pinned engine can return a translation, which the sheet would
        // then offer to Replace the line with.
        let selection = MeetingTranscriptionSelection(
            engine: other, language: WhisperLanguage(storedRequestedLanguage: meeting.requestedLanguage)
        )
        // F560: a whole second ASR pass over the entire recording, so the Mac must not idle-sleep
        // partway through it.
        await withEngineActivityHeld(reason: "Comparing transcription engines (Second Opinion)") {
            do {
                // Surface the other engine's live progress so the sheet shows real feedback, not a bare
                // spinner, while it re-transcribes (F88 UX).
                let result = try await executeEngine(selection, on: store.recordingURL(for: meeting)) { progress in
                    await self.apply(secondOpinionProgress: progress)
                }
                // Off the main actor (F542): a six-hour meeting is thousands of lines a side, and
                // the window froze while they were lined up. The run's own task is what Cancel and
                // Delete cancel, and a detached task does not inherit that, so it is checked again
                // after the wait — the suspension is new, and "Cancel means no comparison" (F512)
                // has to hold across it.
                let compare = compareTranscripts
                let (lines, otherLines) = (meeting.segments, result.segments)
                let spans = await Task.detached(priority: .userInitiated) { compare(lines, otherLines) }.value
                guard !Task.isCancelled else { return }
                secondOpinionSpans = spans
            } catch is CancellationError {
                // The user cancelled, or deleted the meeting (F512): no comparison, and nothing to say.
            } catch {
                secondOpinionFailed = true
                alertMessage = ErrorPresentation.readable(error)
            }
        }
    }

    /// A second opinion that could not compare for a reason that is not the engine's (F512).
    private func failSecondOpinion(_ reason: String) {
        secondOpinionFailed = true
        secondOpinionFailureReason = reason
    }

    /// Publishes the second-opinion engine's live progress for the sheet (F88 UX).
    func apply(secondOpinionProgress progress: LocalTranscriptionProgress) {
        secondOpinionProgress = progress
    }

    /// What Second Opinion's Replace did (F605). The sheet marks a row "Replaced" only for
    /// `.replaced`, and says a refusal's reason itself.
    enum SecondOpinionReplacement: Equatable {
        case replaced
        case refused(String)
    }

    /// Replace one diverging segment's text with the other engine's reading (F88), on explicit apply.
    ///
    /// Refused on a hand-edited transcript (F436): the text is rebuilt from the lines, which would
    /// replace every edit. Checked on the record being written. The menu item that starts Second
    /// Opinion is greyed for an edited transcript, but that held when the comparison began, not
    /// when Replace is pressed.
    ///
    /// **Returns what happened, and raises no alert (F605).** It used to return nothing, so the
    /// sheet marked every row "Replaced" whether or not a line was written, and the refusals went to
    /// the window's alert — which is behind the sheet this is called from, so none was seen. The
    /// read-only and restoring refusals are therefore checked here, before the store is asked: the
    /// store's own refusal is a `storageErrorMessage`, said by that same root alert.
    @discardableResult
    func applySecondOpinionSpan(_ span: TranscriptComparisonSpan, to id: UUID) -> SecondOpinionReplacement {
        guard let secondary = span.secondaryText else { return .refused(Self.secondOpinionReplaceLineGone) }
        // F658: the sheet offers no Replace on such a row; refused here as well, so no other caller
        // can write a reading that carries a neighbour's words or leaves this line's out.
        guard span.offersReplacement else { return .refused(Self.secondOpinionReadingOnly) }
        if let refusal = libraryRefusal(Self.secondOpinionReplaceAction) { return .refused(refusal) }
        guard store.meeting(id: id) != nil else { return .refused(Self.secondOpinionReplaceMeetingGone) }
        // What `store.update` leaves it as if it declines to run the change at all — while a lost
        // save's conflict offer is unresolved, which that banner explains (F619).
        var outcome = SecondOpinionReplacement.refused(Self.secondOpinionReplaceNotSaved)
        var before: (segments: [TranscriptSegment], transcriptText: String)?
        let commitsBefore = store.persistCommitCount
        store.update(id: id) { meeting in
            guard !self.store.isTranscriptEdited(meeting) else {
                outcome = .refused(Self.secondOpinionReplaceRefusedForEdits)
                return
            }
            guard let index = meeting.segments.firstIndex(where: { $0.start == span.start && $0.text == span.primaryText }) else {
                outcome = .refused(Self.secondOpinionReplaceLineGone)
                return
            }
            before = (meeting.segments, meeting.transcriptText)
            meeting.segments[index].text = secondary
            meeting.transcriptText = TranscriptFormatter.timestamped(meeting.segments)
            outcome = .replaced
        }
        // F661: `.replaced` above means the line changed in memory; the store saves after the closure
        // returns, and a save that fails leaves the old line on disk. A Replace counts only once it
        // is committed. Otherwise the line is put back — so the window shows what the disk holds and
        // the row can simply be pressed again — and the sheet says why. The store's own message and
        // unsaved-changes state are left as they are: they are its report on the library, not this
        // action's, and the main window says them once the sheet closes.
        if outcome == .replaced, store.persistCommitCount == commitsBefore, let before {
            let reason = store.storageErrorMessage
            store.update(id: id) { meeting in
                meeting.segments = before.segments
                meeting.transcriptText = before.transcriptText
            }
            return .refused(Self.secondOpinionReplaceSaveFailed(reason))
        }
        return outcome
    }

    /// The action a read-only or restoring library refuses, named in its message (F605).
    static let secondOpinionReplaceAction = "Replacing a line"
    /// Why Replace wrote nothing: the line is no longer in the transcript as compared (F605).
    static let secondOpinionReplaceLineGone = "That line is no longer in the transcript as it was compared — "
        + "it was removed or changed since — so nothing was replaced. Run Second Opinion again to compare "
        + "the transcript as it is now."
    /// Why Replace wrote nothing: the meeting was deleted while the sheet was open (F605).
    static let secondOpinionReplaceMeetingGone = "This meeting no longer exists, so nothing was replaced."
    /// Said under a row whose reading is shown without Replace (F658), and why a Replace of one is
    /// refused: writing it would duplicate a neighbouring line's words or delete some of this one's.
    static let secondOpinionReadingOnly = "Shown for comparison only: the other engine's reading here runs into "
        + "a neighbouring line or leaves part of this one out, so replacing the line could repeat or lose words. "
        + "Edit the line by hand if you prefer this reading."
    /// How the sheet's message starts when a Replace's save failed (F661).
    static let secondOpinionReplaceSaveFailedLead = "The replacement could not be saved, so the line was put back as it was."
    /// Why Replace wrote nothing: the save failed (F661). The store's own reason follows the lead.
    static func secondOpinionReplaceSaveFailed(_ storeMessage: String?) -> String {
        [secondOpinionReplaceSaveFailedLead, storeMessage].compactMap { $0 }.joined(separator: " ")
    }
    /// Why Replace wrote nothing when the library declined the change without a reason of its own (F605).
    static let secondOpinionReplaceNotSaved = "The library isn't accepting changes right now, so nothing "
        + "was replaced. Resolve the notice in the main window, then try again."

    // MARK: - Speaker analysis (F219)

    /// Runs anonymous speaker analysis over one prepared copy of a recording, reporting progress as a
    /// fraction. Injectable so the whole wiring — guards, cancellation, the sidecar, the overlay — is
    /// testable without the pinned runtime or real audio, in the F47 seam style.
    ///
    /// The default prepares 16 kHz mono audio into a per-run temp DIRECTORY that is removed on the way
    /// out, then runs `FluidAudioDiarizationClient`. `request.audioURL` is only ever READ: the
    /// canonical recording is never transcoded in place, moved, or rewritten.
    var runSpeakerDiarization: @Sendable (
        SpeakerDiarizationRequest, @Sendable @escaping (Double) async -> Void
    ) async throws -> SpeakerDiarizationResult = { request, progress in
        // A directory rather than a bare temp file, matching QwenASRClient's decode-first working
        // directory (F118): cleanup is then one `removeItem` that cannot strand a sibling afconvert
        // may have left behind, and it runs on every exit path including a throw.
        // Named for this process, and the workspaces of processes that have exited removed first,
        // as the engine run's mix folder is (F965): a crash mid-analysis left a mix or a transcode the
        // size of the recording's decode behind. A test process never sweeps the real temporary
        // folder (F937), so there the sweep is refused and recorded (`TestProcess`, F442).
        let scratch = FileManager.default.temporaryDirectory
        if TestProcess.allowsRealAccess(to: AppModel.diarizationFolderSweepRefusal) {
            OwnedTemporaryFolders.removeAbandoned(in: scratch, prefix: AppModel.diarizationFolderPrefix)
        }
        let workspace = scratch.appendingPathComponent(
            OwnedTemporaryFolders.name(prefix: AppModel.diarizationFolderPrefix), isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        // A meeting is captured at 48 kHz mono, so this normally converts; a recording already at
        // 16 kHz mono is analyzed where it lies, read-only. One with several audio tracks or more than
        // two channels is mixed into one first, as for the engines (F942) — analysis takes only a
        // recording made in WhisperMeet today, which is mono, so this is the same path kept honest for
        // whatever it is given rather than a second decode that keeps track 1.
        var analysisURL = request.audioURL
        if let mixed = try await RecordingMixer.mixIfNeeded(request.audioURL, into: workspace) {
            analysisURL = mixed
        } else if AudioTranscoder.needsTranscoding(request.audioURL) {
            let prepared = workspace.appendingPathComponent("analysis.wav")
            try AudioTranscoder.transcodeToWAV(input: request.audioURL, output: prepared)
            analysisURL = prepared
        }
        try Task.checkCancellation()

        // FluidAudio's in-process Core ML runtime, which replaced the sherpa-onnx subprocess
        // (F216). The subprocess client and its stdout-grammar parser were deleted with the runtime
        // they spoke to; only `SpeakerTurns.densify` survived, because the first-appearance remap is
        // not a property of any one runtime (F216/F219).
        let client = FluidAudioDiarizationClient()
        return try await client.diarize(
            audioURL: analysisURL,
            durationSeconds: AppModel.analysisSeconds(of: analysisURL, fallback: request.durationSeconds),
            progress: progress
        )
    }

    /// The pinned stack this build analyzes with, recorded on every artifact so a result produced by a
    /// different runtime or model is recognizable later — which is exactly what the move from
    /// sherpa-onnx to FluidAudio makes necessary (F216). Re-hashing the models on every run to
    /// re-derive a value the install gates on would buy nothing.
    ///
    /// The two hashes are the `weights/weight.bin` of `Segmentation.mlmodelc` and
    /// `Embedding.mlmodelc` — the model parameters themselves, the only part of a compiled Core ML
    /// bundle whose bytes are the model rather than its packaging — as published by
    /// `FluidInference/speaker-diarization-coreml` and staged during the F216 evaluation. The
    /// installer gates on the same two files when the Core ML payload replaces the ONNX tree (F219).
    private static let diarizationProducer = DiarizationProducer(
        runtimeID: FluidAudioDiarizationRuntime.runtimeID,
        runtimeVersion: FluidAudioDiarizationRuntime.runtimeVersion,
        segmentationModelSHA256: "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2",
        embeddingModelSHA256: "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b",
        clusterThreshold: FluidAudioDiarizationRuntime.clusterThreshold
    )

    /// The recording file names only WhisperMeet's own audio ever has: what capture and
    /// interrupted-recording recovery write, and those two after Shrink compressed them, which keeps
    /// the stem (F795). An imported or downloaded file keeps its own name, and a shrunk import stays
    /// `recording.*`, which is what makes this a reliable test for "recorded natively in WhisperMeet".
    /// Analysis decodes through `AudioTranscoder`, which reads `.m4a`.
    private static let nativeRecordingFileNames: Set<String> = [
        "meeting.wav", "meeting-recovered.wav", "meeting.m4a", "meeting-recovered.m4a",
    ]

    /// Why the "Analyze Speaker Turns…" entry cannot run for this meeting right now, or nil when it
    /// can. The menu disables itself on this and prints `SpeakerAnalysisCopy.footnote(for:)` beneath
    /// the divider, so a greyed-out row always says why (F220).
    ///
    /// The order is what a person can act on, NOT the order `requestSpeakerDiarization` checks in.
    /// Facts about this meeting never change, so they are said first; an install is a one-time
    /// action; the busy states clear on their own and are said last. Those guards remain the
    /// authority — this decides only what the menu shows, and every refusal is re-made there with an
    /// alert naming the action attempted.
    func speakerAnalysisUnavailability(for meeting: MeetingRecord) -> SpeakerAnalysisUnavailability? {
        if meeting.status != .completed || !isNativeRecording(meeting) { return .unsupportedRecording }
        if !hasUsableTimings(meeting) { return .noTimestamps }
        // Said before the model check: installing 21.6 MB to reach a library that cannot save the
        // result is a download spent for nothing (the F187 rule, applied to the entry point).
        if store.isDegraded { return .libraryReadOnly }
        if isInstallingDiarizationRuntime { return .installing }
        // The PUBLISHED flag, not the `isDiarizationModelInstalled` probe: this is read on every
        // render of the transcript detail view, and that probe stats 21 model files. `refreshRuntime`
        // maintains the flag at launch and after an install; `requestSpeakerDiarization` re-probes the
        // disk for real, so a model deleted behind the app's back still fails honestly there rather
        // than being missed here (the F160 rule — no filesystem work inside a view body).
        if !isDiarizationInstalled { return .modelNotInstalled }
        if diarizationRunningID != nil { return .analyzing }
        if hasActiveTranscription || isRunningAuxiliaryEngine || isDictationActive()
            || isInstallingRecognitionRuntime || isMicrophoneBusy || isImporting {
            return .busy
        }
        return nil
    }

    /// The payload for the Export menu's labeled action, or nil when there is nothing to label —
    /// no analysis, a stale one, or a single distinguished voice. The menu shows the action only
    /// when this is non-nil, so "export with speaker labels" is never offered over a file that would
    /// come out identical to the ordinary transcript (F220).
    ///
    /// Built here rather than in the view because this is the ONE place labels are allowed to meet an
    /// export request: `speakerLabels`/`speakerRows` are read by the two labeled formats and by
    /// nothing else, and the nine standard formats render the very same request label-free
    /// (`labeledExportIsOfferedOnlyOnceAnOverlayExists` pins both halves).
    func speakerLabeledExportRequest(for id: UUID) -> TranscriptExportRequest? {
        guard let meeting = store.meeting(id: id) else { return nil }
        // `speakerOverlay` already withholds a stale result; `clusterIDs` is empty for the
        // single-cluster case, whose rows are all `.unlabeled`.
        guard let presentation = speakerOverlay(for: id), !presentation.clusterIDs.isEmpty else {
            return nil
        }
        return TranscriptExportRequest(
            title: meeting.title,
            languageCode: meeting.languageCode,
            durationSeconds: meeting.duration,
            transcriptText: meeting.transcriptText,
            segments: meeting.segments,
            markers: meeting.orderedMarkers,
            speakerLabels: presentation.aliases,
            speakerRows: presentation.rows
        )
    }

    private func isNativeRecording(_ meeting: MeetingRecord) -> Bool {
        meeting.source == nil
            && Self.nativeRecordingFileNames.contains(
                URL(fileURLWithPath: meeting.recordingPath).lastPathComponent
            )
    }

    private func hasUsableTimings(_ meeting: MeetingRecord) -> Bool {
        meeting.segments.contains { $0.start?.isFinite == true }
    }

    /// The recording length handed to the seam. `duration` is what the index recorded; a transcript
    /// that runs past it (a duration never written, or written short) would otherwise make every turn
    /// beyond it fail interval validation and throw away a whole valid result, so the last timed
    /// segment raises the floor.
    private static func analysisDurationSeconds(for meeting: MeetingRecord) -> TimeInterval {
        let transcriptEnd = meeting.segments
            .compactMap { $0.end ?? $0.start }
            .filter(\.isFinite)
            .max() ?? 0
        return max(meeting.duration, transcriptEnd)
    }

    /// The duration of the audio actually handed to the runtime, read from the prepared WAV's header.
    /// This is the bound every turn is validated against, so it has to describe the file the runtime
    /// saw rather than the index's recollection of the original.
    nonisolated static func analysisSeconds(of url: URL, fallback: TimeInterval) -> TimeInterval {
        guard let header = WAVInspection.header(at: url),
              header.sampleRate > 0, header.channels > 0, header.bitsPerSample >= 8 else {
            return fallback
        }
        let bytesPerFrame = Double(header.channels) * Double(header.bitsPerSample / 8)
        guard bytesPerFrame > 0 else { return fallback }
        let seconds = Double(header.declaredDataBytes) / (bytesPerFrame * Double(header.sampleRate))
        return seconds.isFinite && seconds > 0 ? seconds : fallback
    }

    /// Starts anonymous speaker analysis for one meeting (F219).
    ///
    /// Every refusal is stated through `alertMessage` — the channel these entry points already use —
    /// and every one of them happens BEFORE the seam is touched. Analysis is minutes of subprocess
    /// time whose only product is a sidecar a read-only library would refuse, so a refusal discovered
    /// afterwards is a refusal the user paid for (the F187 rule, applied to a new heavy path).
    func requestSpeakerDiarization(for id: UUID) {
        guard diarizationRunningID == nil else {
            alertMessage = "Speaker analysis is already running. Wait for it to finish, or cancel it."
            return
        }
        guard !hasActiveTranscription else {
            alertMessage = "Finish the current transcription before analyzing speaker turns."
            return
        }
        guard !isRunningAuxiliaryEngine else {
            alertMessage = "Finish the second opinion or segment re-run before analyzing speaker turns."
            return
        }
        guard !isDictationActive() else {
            alertMessage = "Finish the current Quick Dictation before analyzing speaker turns."
            return
        }
        guard !isInstallingRecognitionRuntime, !isInstallingDiarizationRuntime else {
            alertMessage = "Wait for the model installation to finish before analyzing speaker turns."
            return
        }
        // Before the runtime check, so a read-only library is reported as the real blocker rather than
        // as a missing model the user would then install for nothing.
        guard libraryAcceptsChanges("Speaker analysis") else { return }
        if let refusal = refusalWhileShrinking(id, "Speaker analysis") {
            alertMessage = refusal
            return
        }
        guard isDiarizationModelInstalled() else {
            alertMessage = ErrorPresentation.readable(LocalDiarizationError.runtimeNotInstalled)
            return
        }
        guard let meeting = store.meeting(id: id) else { return }
        guard meeting.status == .completed, isNativeRecording(meeting) else {
            alertMessage = "Speaker analysis needs a completed recording made in WhisperMeet. Imported and downloaded audio is not supported yet."
            return
        }
        guard hasUsableTimings(meeting) else {
            alertMessage = "This transcript has no timestamps to analyze against, so speaker turns cannot be labelled. The transcript itself is unchanged."
            return
        }

        let request = SpeakerDiarizationRequest(
            meetingID: id,
            audioURL: store.recordingURL(for: meeting),
            durationSeconds: Self.analysisDurationSeconds(for: meeting)
        )
        diarizationRunningID = id
        diarizationProgress = nil
        // Claimed alongside the scoped id so a transcription or a second opinion refuses to start on
        // top of this run, exactly as `requestSecondOpinion` does (F140). Cleared in the epilogue.
        isRunningAuxiliaryEngine = true
        diarizationTask = Task {
            await performSpeakerDiarization(request)
            diarizationRunningID = nil
            diarizationProgress = nil
            diarizationTask = nil
            // Analysis never evicts the dictation helpers itself, but it does hold the auxiliary flag
            // a finishing transcription checks before rewarming, so without the epilogue's rewarm one
            // could fall between the two and leave the next hotkey cold.
            endAuxiliaryEngineRun()
        }
    }

    /// The analysis itself, separated from the guards so a test can drive a whole run and so the
    /// persistence decision lives in one place: ONLY a complete, validated result becomes a sidecar.
    func performSpeakerDiarization(_ request: SpeakerDiarizationRequest) async {
        // Re-checked here as well as at the entry point, so the refusal cannot be skipped by a caller
        // that reaches the worker directly. `DiarizationArtifactStore` deliberately holds no
        // `MeetingStore` reference, so nothing below this line would refuse to write a sidecar into a
        // read-only library — the F187 backstop, placed where inspection cannot miss it.
        guard libraryAcceptsChanges("Speaker analysis") else { return }
        if let refusal = refusalWhileShrinking(request.meetingID, "Speaker analysis") {
            alertMessage = refusal
            return
        }
        // F560: FluidAudio's in-process analysis can run for minutes on a long recording, so the Mac
        // must not idle-sleep partway through it.
        await withEngineActivityHeld(reason: "Analyzing speaker turns") {
            do {
                let result = try await runSpeakerDiarization(request) { fraction in
                    await self.apply(diarizationProgress: fraction)
                }
                try Task.checkCancellation()
                // Re-read rather than reuse: the meeting may have been edited or deleted while the
                // runtime worked, and the fingerprint has to describe the transcript this result will
                // be shown against, not the one it started from.
                guard let meeting = store.meeting(id: request.meetingID) else { return }
                let recordingURL = store.recordingURL(for: meeting)
                // A meeting recording is routinely hundreds of megabytes and can be gigabytes; hashing
                // it on the main actor would freeze the window for as long as the read takes.
                let sha256 = try await Task.detached(priority: .utility) {
                    try RecordingFingerprint.sha256(of: recordingURL)
                }.value
                try Task.checkCancellation()
                let artifact = DiarizationArtifactV1(
                    meetingID: request.meetingID,
                    recording: DiarizationRecordingReference(
                        relativePath: meeting.recordingPath,
                        sha256: sha256,
                        durationSeconds: max(result.audioSeconds, request.durationSeconds)
                    ),
                    transcriptTimingFingerprint: TranscriptTimingFingerprint.compute(meeting.segments),
                    producer: Self.diarizationProducer,
                    createdAt: Date(),
                    turns: result.turns,
                    // A rerun deliberately starts with no aliases: cluster ids permute between runs, so
                    // carrying a typed label across would quietly attribute it to a different voice.
                    aliases: [:]
                )
                let quarantined = try DiarizationArtifactStore.save(
                    artifact, for: request.meetingID, in: store.rootDirectory
                )
                invalidateSpeakerOverlayCache()
                if let quarantined {
                    // A rerun landed on a damaged previous result. The new analysis was saved, but a
                    // file the user never made is now beside their recording, so it is named.
                    alertMessage = "Speaker analysis finished. The previous result was damaged, so a copy of it was kept beside the recording as \(quarantined)."
                }
            } catch is CancellationError {
                // Nothing written and nothing said: the user asked for this.
            } catch {
                alertMessage = ErrorPresentation.readable(error)
            }
        }
    }

    /// Publishes the runtime's live progress for the review sheet.
    func apply(diarizationProgress fraction: Double) {
        // Constant first, both times (F369). `max(fraction, 0)` returns NaN — `max(x, y)` is
        // `y >= x ? y : x` and every comparison against NaN is false — and `min(.nan, 1)` then
        // keeps it, so this was the one clamp in the repo that a NaN passed straight through.
        diarizationProgress = min(1, max(0, fraction))
    }

    /// Stops the in-flight analysis. The task's own epilogue clears the published state; nothing is
    /// written, because the sidecar is saved only after a complete result.
    func cancelSpeakerDiarization() {
        diarizationTask?.cancel()
    }

    /// Discards a meeting's speaker analysis. The recording and the transcript are never touched —
    /// throwing away labels is not throwing away the meeting.
    func clearSpeakerDiarization(for id: UUID) {
        guard libraryAcceptsChanges("Clearing speaker labels") else { return }
        do {
            try DiarizationArtifactStore.clear(meetingID: id, in: store.rootDirectory)
        } catch {
            alertMessage = "Those speaker labels could not be removed. Your recording and transcript are unchanged. \(ErrorPresentation.readable(error))"
        }
        invalidateSpeakerOverlayCache()
    }

    /// Stores the label a person typed for one anonymous cluster, in this meeting only. It is an alias
    /// on a cluster, never an identity claim, and it never reaches the transcript or any default
    /// export. Renaming is refused unless that cluster is actually being shown — with one voice
    /// distinguished there is nothing safe to name, because the name would also cover whoever else the
    /// runtime failed to separate.
    func renameSpeaker(clusterID: Int, to alias: String, in id: UUID) {
        guard libraryAcceptsChanges("Renaming a speaker label") else { return }
        guard let presentation = speakerOverlay(for: id),
              !presentation.isSingleCluster,
              presentation.clusterIDs.contains(clusterID) else {
            alertMessage = "There is no speaker label to rename for this meeting."
            return
        }
        let artifact: DiarizationArtifactV1
        switch DiarizationArtifactStore.load(meetingID: id, in: store.rootDirectory) {
        case let .ready(loaded):
            artifact = loaded
        case let .unavailable(reason):
            alertMessage = Self.speakerLabelNotSavedMessage(reason)
            return
        case .absent, .stale:
            // The overlay above was drawn from a sidecar that has since gone or stopped matching.
            alertMessage = "That meeting's speaker analysis is no longer available, so the label was not saved. Your transcript is unchanged."
            return
        }
        var updated = artifact
        // Clamped by the codec's own rule, in bytes as well as characters. A `.prefix` on graphemes
        // alone satisfies half the bound and hands `encode` a value it refuses — 64 flag emoji is 512
        // UTF-8 bytes, 64 Devanagari clusters 768 — so an ordinary name in a non-Latin script used to
        // die on the way to disk (F227).
        guard let trimmed = DiarizationArtifactV1.clampedAlias(alias) else {
            // No prefix of this name fits, and an empty alias means "clear the label" — so saving it
            // would delete the name already on this speaker rather than store the new one.
            alertMessage = "That name is too long to save as a speaker label. Your transcript is unchanged, and so is the label already on this speaker."
            return
        }
        if trimmed.isEmpty {
            updated.aliases.removeValue(forKey: String(clusterID))
        } else {
            updated.aliases[String(clusterID)] = trimmed
        }
        do {
            if let quarantined = try DiarizationArtifactStore.save(
                updated, for: id, in: store.rootDirectory
            ) {
                // The label was saved, and a file the user did not create now sits beside their
                // recording. Saying nothing would leave them to discover it and guess.
                alertMessage = "The label was saved. The previous speaker-analysis file was damaged, so a copy of it was kept beside the recording as \(quarantined)."
            }
        } catch {
            alertMessage = ErrorPresentation.readable(error)
            return
        }
        invalidateSpeakerOverlayCache()
    }

    /// Why a speaker label could not be saved, in the user's terms. Three situations hide behind
    /// "could not be read" and their advice is opposite: a damaged file left a copy the user can go
    /// and find by name, a newer build's file needs an update rather than a repair, and a file the
    /// OS will not open is a permissions problem somewhere else entirely. One generic sentence for
    /// all three sends people looking in the wrong place. Every one still ends by saying the
    /// transcript is untouched — labels are an optional extra and losing one is not losing a meeting.
    static func speakerLabelNotSavedMessage(_ reason: DiarizationUnavailableReason) -> String {
        switch reason {
        case let .corrupt(quarantinedAs: name):
            let kept = name.map { " A copy of the damaged file was kept beside the recording as \($0)." }
                ?? " The damaged file was left exactly as it is."
            return "That meeting's speaker-analysis file is damaged, so the label was not saved.\(kept) Your transcript is unchanged."
        case let .newerSchema(version):
            return "That meeting's speaker analysis was written by a newer version of WhisperMeet (format \(version)), so the label was not saved. Update WhisperMeet to edit it. Your transcript is unchanged."
        case .unreadable:
            return "That meeting's speaker-analysis file could not be opened, so the label was not saved. Check the permissions on the recording's folder. Your transcript is unchanged."
        }
    }

    /// The labels to render for one meeting, or nil when none may be shown. A stale result is withheld
    /// here rather than re-mapped onto timings it was never computed against.
    func speakerOverlay(for id: UUID) -> SpeakerOverlayPresentation? {
        guard let presentation = diarizationPresentation(for: id),
              !presentation.isStale, !presentation.isUnreadable else { return nil }
        return presentation
    }

    /// What the transcript's review banner shows for one meeting (F220).
    ///
    /// Five of these end with no labels on screen, and they are deliberately NOT collapsed: a person
    /// who ran an analysis and then sees an ordinary transcript has no way to tell "one voice",
    /// "nothing found", "your file is damaged" and "these labels no longer line up" apart, and the
    /// right next action differs in each. `SpeakerAnalysisCopy.reviewHeadline/reviewDetail` supply the
    /// words; this decides only which of them applies.
    ///
    /// Computed from the cached presentation, so a call is a dictionary hit plus a timing fingerprint —
    /// but the view still stores the result rather than calling this from a body, because the body
    /// runs on the 4 Hz playback tick (the F160 rule).
    func speakerReviewState(for id: UUID) -> SpeakerReviewState {
        if diarizationRunningID == id { return .analyzing }
        guard let presentation = diarizationPresentation(for: id) else { return .notAnalyzed }
        if presentation.isUnreadable { return .unreadable }
        if presentation.isStale { return .stale }
        if presentation.turnCount == 0 { return .noTurnsFound }
        // Asked of the stored TURNS, not of the rows: if two voices were told apart and the overlay
        // still could not attribute a line, saying "only one voice" would be false.
        if presentation.distinguishedVoiceCount <= 1 { return .singleVoice }
        // Emptiness, not "fewer than two" (F339). The two meant the same thing while the gate in
        // `computeSpeakerOverlay` cleared `clusterIDs` whenever it held fewer than two — it no
        // longer does, and a meeting showing one named speaker beside an unnamed sub-second row has
        // confident labels on screen, so calling it `.noConfidentLabels` would contradict them.
        if presentation.clusterIDs.isEmpty { return .noConfidentLabels }
        return .labeled
    }

    /// The visible label for each transcript row, keyed by segment index — built ONCE per change and
    /// read by the row body as a single dictionary lookup (F220).
    ///
    /// This is the whole point of the layer: `PlayableTranscriptView` redraws every visible row on the
    /// 4 Hz playback tick, so resolving a label per row would put an overlay search and an alias
    /// lookup on the render path — the regression F160 documents for the search highlighter, repeated.
    /// Empty whenever no labels may be shown, which is also every state but `.labeled`.
    func speakerRowLabels(for id: UUID) -> [Int: String] {
        guard let presentation = speakerOverlay(for: id), !presentation.clusterIDs.isEmpty else {
            return [:]
        }
        return SpeakerOverlay.labelsByIndex(rows: presentation.rows, aliases: presentation.aliases)
    }

    /// The full state, INCLUDING a stale result — which the review surface has to explain plainly
    /// rather than silently show nothing.
    func diarizationPresentation(for id: UUID) -> SpeakerOverlayPresentation? {
        guard let meeting = store.meeting(id: id) else { return nil }
        let fingerprint = TranscriptTimingFingerprint.compute(meeting.segments)
        if let cached = speakerOverlayCache, cached.meetingID == id, cached.fingerprint == fingerprint {
            return cached.presentation
        }
        let presentation = computeSpeakerOverlay(for: meeting, fingerprint: fingerprint)
        speakerOverlayCache = (id, fingerprint, presentation)
        return presentation
    }

    private func computeSpeakerOverlay(
        for meeting: MeetingRecord,
        fingerprint: String
    ) -> SpeakerOverlayPresentation? {
        // Deliberately loaded WITHOUT the recording hash: hashing a multi-gigabyte recording belongs on
        // the analysis path, not on a render. The app never mutates a recording, so that hash is a
        // corruption check; the timing fingerprint is the one that moves during normal use.
        let artifact: DiarizationArtifactV1
        switch DiarizationArtifactStore.load(meetingID: meeting.id, in: store.rootDirectory) {
        case let .ready(loaded):
            artifact = loaded
        case .absent:
            return nil
        case .stale:
            // The recording's own bytes changed. Loaded here without the audio hash, so this is the
            // shape a future caller could produce; reported as stale rather than silently as nothing.
            return SpeakerOverlayPresentation(
                rows: [], clusterIDs: [], aliases: [:], isStale: true, isSingleCluster: false,
                turnCount: 0, distinguishedVoiceCount: 0, isUnreadable: false
            )
        case .unavailable:
            return SpeakerOverlayPresentation(
                rows: [], clusterIDs: [], aliases: [:], isStale: false, isSingleCluster: false,
                turnCount: 0, distinguishedVoiceCount: 0, isUnreadable: true
            )
        }
        let turnCount = artifact.turns.count
        let distinguishedVoiceCount = Set(artifact.turns.map(\.clusterID)).count
        guard artifact.transcriptTimingFingerprint == fingerprint else {
            return SpeakerOverlayPresentation(
                rows: [], clusterIDs: [], aliases: [:], isStale: true, isSingleCluster: false,
                turnCount: turnCount, distinguishedVoiceCount: distinguishedVoiceCount,
                isUnreadable: false
            )
        }
        let overlay = SpeakerOverlay.overlay(
            segments: meeting.segments,
            turns: artifact.turns,
            recordingDuration: meeting.duration > 0 ? meeting.duration : nil
        )
        let rows = overlay.rows
        // The legend lists the clusters actually on screen; the gate below counts what the analysis
        // distinguished, which is not the same thing once F317's sub-second rule has had its say
        // (F339). Counting the named rows here stripped every label from a two-cluster meeting whose
        // second participant only ever spoke in sub-second rows.
        let clusterIDs = SpeakerOverlay.clusterIDs(in: rows)
        guard overlay.distinguishedClusterIDs.count >= 2 else {
            return SpeakerOverlayPresentation(
                rows: rows.map { SpeakerOverlayRow(segmentIndex: $0.segmentIndex, label: .unlabeled) },
                clusterIDs: [], aliases: [:], isStale: false, isSingleCluster: true,
                turnCount: turnCount, distinguishedVoiceCount: distinguishedVoiceCount,
                isUnreadable: false
            )
        }
        var aliases: [Int: String] = [:]
        for (key, value) in artifact.aliases {
            guard let clusterID = Int(key), clusterIDs.contains(clusterID) else { continue }
            aliases[clusterID] = value
        }
        return SpeakerOverlayPresentation(
            rows: rows, clusterIDs: clusterIDs, aliases: aliases, isStale: false,
            isSingleCluster: false, turnCount: turnCount,
            distinguishedVoiceCount: distinguishedVoiceCount, isUnreadable: false
        )
    }

    /// Dropped whenever the sidecar changes. The cache key carries the transcript's timings, so an
    /// edited transcript misses by construction; only a change to the artifact itself needs this.
    private func invalidateSpeakerOverlayCache() {
        speakerOverlayCache = nil
        // The transcript view precomputes its row labels off the render path, so it needs an explicit
        // signal that the stored analysis moved — a finished run, a rename, a clear. Publishing a
        // counter rather than the labels themselves keeps the 4 Hz playback tick out of this entirely.
        speakerOverlayRevision &+= 1
    }

    /// Why a segment re-run was refused before it started: the transcript was edited by hand (F436).
    static let segmentReRunRefusedForEdits = "This transcript was edited by hand, so a segment can't be "
        + "re-transcribed — putting the new line in rebuilds the text from the original lines and would "
        + "replace your edits."
    /// Why a finished segment re-run was not put in: the transcript was edited while it ran (F436).
    static let segmentReRunDiscardedForEdits = "The transcript was edited while that segment was being "
        + "re-transcribed, so the new line was not put in — it would have replaced your edits."
    /// Why a finished segment re-run was not put in: its line was removed or changed while it ran (F573).
    static let segmentReRunDiscardedLineGone = "That line was removed or changed while it was being "
        + "re-transcribed, so the new text was not put in. Nothing else in the transcript was changed."
    /// Why a segment re-run did not start: the conflict banner is waiting for an answer (F863). The
    /// person's changes wait for it (F619), and the line a re-run puts in is one.
    static let segmentReRunRefusedForConflict = "Choose Keep My Edit or Use the Other Copy in the banner at "
        + "the top of the window first. Until you do, changes to your meetings wait, so a re-transcribed line "
        + "could not be put in."
    /// Why a finished segment re-run was not put in: the conflict banner appeared while it ran (F863).
    static let segmentReRunDiscardedForConflict = "That segment was re-transcribed, but the new line was not "
        + "put in: the banner at the top of the window is waiting for you to choose Keep My Edit or Use the "
        + "Other Copy, and changes to your meetings wait until you do. Choose one, then re-transcribe the "
        + "segment again."
    /// Whether the conflict banner is up and holding the person's changes back (F863). Not while a
    /// restore runs: the banner is hidden then, and the store's own refusal says why.
    private var conflictBannerHoldsChanges: Bool {
        store.conflictOffer != nil && !store.isRestoringLibrary
    }
    /// Why Second Opinion's Replace was refused: the transcript was edited by hand (F436).
    static let secondOpinionReplaceRefusedForEdits = "This transcript was edited by hand, so a line can't "
        + "be replaced with the other engine's reading — that rebuilds the text from the original lines "
        + "and would replace your edits."

    /// Re-transcribe a single segment (F92): slice that segment's audio from the recording, run the
    /// meeting's engine on the clip, and splice the result back — the recording is never modified.
    /// The heavy work is here so tests can await it directly; `requestSegmentReTranscription` guards
    /// + wraps.
    func reTranscribeSegment(id: UUID, index: Int) async {
        guard libraryAcceptsChanges("Re-transcribing a segment") else { return }
        if let refusal = refusalWhileShrinking(id, "Re-transcribing a segment") {
            alertMessage = refusal
            return
        }
        guard !conflictBannerHoldsChanges else {
            alertMessage = Self.segmentReRunRefusedForConflict
            return
        }
        guard let meeting = store.meeting(id: id),
              meeting.segments.indices.contains(index),
              let start = meeting.segments[index].start,
              let end = meeting.segments[index].end else { return }
        // The line this run is for, remembered by what it is rather than where it was (F573).
        let target = meeting.segments[index]
        // F436: the splice rebuilds the text from the lines, which is every hand edit gone. Refused
        // here, before any engine time, and again at the write below.
        guard !store.isTranscriptEdited(meeting) else {
            alertMessage = Self.segmentReRunRefusedForEdits
            return
        }
        // The engine and language the meeting was transcribed with, not the ones Settings hold now
        // (F471): Settings are for the next meeting, and a line re-run under another language pin
        // can come back translated. The engine falls back to Settings only for a meeting that never
        // recorded one, as Second Opinion's does (F142). The language is pinned only when the
        // meeting's own run was pinned — `requestedLanguage`, which `apply(result:)` records — and
        // never read off `languageCode`: under Automatic that is the detected majority, and pinning
        // it forces the majority language onto a minority-language line of a code-switched meeting,
        // this ticket's mistranslation from the other side. A meeting transcribed before the field
        // was recorded detects too: nothing is known about a pin, so none is applied.
        let pin = WhisperLanguage(storedRequestedLanguage: meeting.requestedLanguage)
        let selection = MeetingTranscriptionSelection(
            engine: meeting.transcriptionEngine ?? selectedEngine, language: pin
        )
        // F560: a single-segment re-run is still a real engine pass (seconds to minutes), so the Mac
        // must not idle-sleep partway through it.
        await withEngineActivityHeld(reason: "Re-transcribing a segment") {
            do {
                // Off the main actor (F660 review): a compressed import's span is decoded here, and a
                // line can be minutes long. Detached rather than relying on `segmentClip` being
                // nonisolated, so where it runs does not depend on the language mode's default.
                let recordingURL = store.recordingURL(for: meeting)
                let clipURL = try await Task.detached(priority: .userInitiated) {
                    try await Self.segmentClip(from: recordingURL, startSeconds: start, endSeconds: end)
                }.value
                defer { Self.removeSegmentClip(clipURL) }
                let result = try await executeEngine(selection, on: clipURL)
                // A re-run can validly return text with no timestamped segments (alignment failure).
                // Splicing an empty array would DELETE the segment's text — keep the original instead
                // (F92 audit fix).
                guard !result.segments.isEmpty else {
                    alertMessage = "Re-transcribing that segment produced no timestamped text, so the original was kept."
                    return
                }
                // F422: a re-run can loop like any transcription, so its echoes go the same way before
                // it is spliced in, and are added to the meeting's count rather than replacing it — the
                // rest of the transcript's earlier removals still happened.
                let cleaned = TranscriptRepetitionCleanup.clean(result.segments)
                // F863: the banner came up while the engine ran. The store would refuse the splice
                // without a word — the banner explains a refused keystroke — so it is said here.
                guard !conflictBannerHoldsChanges else {
                    alertMessage = Self.segmentReRunDiscardedForConflict
                    return
                }
                var spliced = false
                var editedMeanwhile = false
                var lineGone = false
                store.update(id: id) { meeting in
                    // F436: re-checked on the record being written, not the one read before the engine
                    // ran. The engine takes seconds to minutes, and an edit made in that time wins.
                    guard !self.store.isTranscriptEdited(meeting) else {
                        editedMeanwhile = true
                        return
                    }
                    // F573: found again, not trusted to be where it was. Line removals and their Undo
                    // are not blocked while an engine runs, so the index captured before it can now
                    // hold a neighbouring line, and splicing there overwrote a line nobody chose.
                    guard let current = Self.currentIndex(of: target, in: meeting.segments, wasAt: index) else {
                        lineGone = true
                        return
                    }
                    spliced = true
                    let merged = TranscriptSegmentSplice.splice(meeting.segments, replacingIndex: current, with: cleaned.segments)
                    meeting.segments = merged
                    meeting.transcriptText = TranscriptFormatter.timestamped(merged)
                    if cleaned.removedCount > 0 {
                        meeting.repeatsRemoved = Self.adding(cleaned.removedCount, to: meeting.repeatsRemoved)
                    }
                    // The header confidence re-derived from the lines as they now are, the way
                    // `apply(result:)` and a line removal derive it (F471): the splice keeps the re-run's
                    // metrics, so a flagged replacement has to be able to lower it.
                    let quality = TranscriptQuality.review(merged)
                    meeting.confidence = quality.isUnscored ? nil : quality.confidence
                }
                if editedMeanwhile {
                    alertMessage = Self.segmentReRunDiscardedForEdits
                } else if lineGone {
                    alertMessage = Self.segmentReRunDiscardedLineGone
                }
                // Said rather than refused: see `segmentRerunWarning` for why a line in the other
                // script is more likely the faithful one (F471). Keyed on the language the transcript
                // came back in, not on the pin, so a switch is reported under Automatic too.
                if spliced, let warning = LanguageConsistency.segmentRerunWarning(
                    meetingLanguage: WhisperLanguage(storedLanguageCode: meeting.languageCode),
                    replacementText: cleaned.segments.map(\.text).joined(separator: " ")
                ) {
                    alertMessage = warning
                }
            } catch is CancellationError {
                // Cancelled, or the meeting was deleted (F512): the original line stays, and nothing to say.
            } catch {
                alertMessage = ErrorPresentation.readable(error)
            }
        }
    }

    /// Where `line` is in `segments` now (F573): still at `index` if it is there, otherwise the first
    /// line with its start and text — the identity Second Opinion's Replace uses — or nil when no
    /// line has both, because it was removed or rewritten.
    static func currentIndex(of line: TranscriptSegment, in segments: [TranscriptSegment], wasAt index: Int) -> Int? {
        func isLine(_ candidate: TranscriptSegment) -> Bool {
            candidate.start == line.start && candidate.text == line.text
        }
        if segments.indices.contains(index), isLine(segments[index]) { return index }
        return segments.firstIndex(where: isLine)
    }

    func requestSegmentReTranscription(id: UUID, index: Int) {
        guard !hasActiveTranscription, !isRunningAuxiliaryEngine else {
            alertMessage = "Finish the current transcription before re-transcribing a segment."
            return
        }
        guard !isDictationActive() else {
            alertMessage = "Finish the current Quick Dictation before re-transcribing a segment."
            return
        }
        // Guarded here as well as in the delegate, so the refusal is one immediate message rather
        // than one raised from inside a detached task after the engine flag was already claimed (F187).
        guard libraryAcceptsChanges("Re-transcribing a segment") else { return }
        if let refusal = refusalWhileShrinking(id, "Re-transcribing a segment") {
            alertMessage = refusal
            return
        }
        // F863: the line could not be put in while the banner waits for an answer, so the engine is
        // not run for it.
        guard !conflictBannerHoldsChanges else {
            alertMessage = Self.segmentReRunRefusedForConflict
            return
        }
        // The same reasoning for a hand-edited transcript (F436); `reTranscribeSegment` checks again.
        guard let current = store.meeting(id: id), !store.isTranscriptEdited(current) else {
            alertMessage = Self.segmentReRunRefusedForEdits
            return
        }
        isRunningAuxiliaryEngine = true
        segmentReTranscriptionRunningID = id
        auxiliaryEngineTask = Task {
            await reTranscribeSegment(id: id, index: index)
            segmentReTranscriptionRunningID = nil
            auxiliaryEngineTask = nil
            endAuxiliaryEngineRun()
        }
    }

    /// Stops the in-flight segment re-run (F512). The line keeps its original text.
    func cancelSegmentReTranscription() {
        guard segmentReTranscriptionRunningID != nil else { return }
        auxiliaryEngineTask?.cancel()
    }

    /// The clip a segment re-run transcribes, from any recording (F660): a WAV by `makeSegmentClip`, as
    /// before; an import kept in its own container (.m4a, .mp3, .aiff, .caf…) decoded, span only, by
    /// `decodedSegmentClip`, which AVFoundation reads them with as it reads a WAV of any layout (F581).
    ///
    /// An import with more than one audio track is refused (`severalAudioTracks`): its transcription
    /// heard every track mixed (F942), and AVAudioFile reads the first one only, so a clip of it would be
    /// other audio than the line came from. A file AVFoundation cannot read at all is refused as before
    /// (`unsupportedRecordingFormat`). The recording is only read.
    nonisolated static func segmentClip(from recording: URL, startSeconds: Double, endSeconds: Double) async throws -> URL {
        do {
            return try makeSegmentClip(from: recording, startSeconds: startSeconds, endSeconds: endSeconds)
        } catch SegmentReRunError.unsupportedRecordingFormat {
            guard let tracks = await RecordingMixer.tracks(of: recording), !tracks.isEmpty else {
                throw SegmentReRunError.unsupportedRecordingFormat
            }
            guard tracks.count == 1 else { throw SegmentReRunError.severalAudioTracks }
            do {
                return try decodedSegmentClip(from: recording, startSeconds: startSeconds, endSeconds: endSeconds)
            } catch SegmentReRunError.unsupportedAudioLayout {
                throw SegmentReRunError.unsupportedRecordingFormat
            }
        }
    }

    /// Writes a temp WAV holding just one segment's audio, sliced from the meeting's recording. Reads
    /// the sample rate and where the audio starts from the WAV header (the recording is 48 kHz, not
    /// 16 kHz), then re-wraps the PCM slice with a fresh header. Never modifies the source (F92).
    ///
    /// Only 16-bit mono integer PCM can be sliced this way, because the fresh header says exactly
    /// that. The app's own recordings are always it; an import is copied verbatim and can be
    /// anything, and a stereo or 24-bit file used to be re-wrapped as mono — audio at the wrong time
    /// and the wrong speed, transcribed and spliced in with nothing said (F471). Anything else is
    /// decoded instead, span only, by `decodedSegmentClip` (F581).
    nonisolated static func makeSegmentClip(from wavURL: URL, startSeconds: Double, endSeconds: Double) throws -> URL {
        let handle = try FileHandle(forReadingFrom: wavURL)
        defer { try? handle.close() }
        guard let magic = try handle.read(upToCount: 12), magic.count == 12 else {
            throw SegmentReRunError.unreadableRecording
        }
        // Only a RIFF/WAVE (or its 64-bit RF64 form, F302) can be byte-sliced. Imported recordings
        // keep their original container (.m4a/.mp3/.mp4/.mov/.aiff/.caf); slicing those as raw WAV
        // bytes would produce garbage, so this refuses them (F92 audit fix), and `segmentClip`
        // decodes them instead (F660).
        guard magic.prefix(4).elementsEqual(Array("RIFF".utf8)) || magic.prefix(4).elementsEqual(Array("RF64".utf8)),
              magic.subdata(in: 8..<12).elementsEqual(Array("WAVE".utf8)) else {
            throw SegmentReRunError.unsupportedRecordingFormat
        }
        // The chunks are walked, not read at fixed offsets (F224, F471): ffmpeg's LIST chunk sits
        // before `data`, so byte 44 is not where its audio starts.
        guard let header = WAVInspection.header(at: wavURL) else {
            throw SegmentReRunError.unreadableRecording
        }
        guard header.formatTag == 1, header.channels == 1, header.bitsPerSample == 16, header.sampleRate > 0 else {
            return try decodedSegmentClip(from: wavURL, startSeconds: startSeconds, endSeconds: endSeconds)
        }
        let dataOffset = Int(header.dataOffset)
        let fileSize = (try? wavURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? dataOffset
        // The audio ends where the `data` chunk says, or where the file does if that is sooner. A
        // chunk a writer appended after the audio (BWF's iXML, a trailing LIST) is not PCM.
        let audioEnd = min(fileSize, Int(clamping: header.requiredFileBytes))
        let range = try SegmentAudioRange.byteRange(
            startSeconds: startSeconds, endSeconds: endSeconds, sampleRate: Int(header.sampleRate),
            availableBytes: audioEnd, dataOffset: dataOffset
        )
        let clamped = range.clamped(to: dataOffset..<max(dataOffset, audioEnd))
        // Partial read: seek to the clip's byte range and read only those bytes — never the whole file,
        // so a multi-hundred-MB recording doesn't load into memory on the main actor (F92 audit fix).
        try handle.seek(toOffset: UInt64(clamped.lowerBound))
        let pcm = (try handle.read(upToCount: clamped.count)) ?? Data()
        // The 64-bit form: `UInt32(pcm.count)` traps past 4 GiB rather than saturating, and it
        // writes the same classic 44-byte header below that (F302).
        var clip = WAVWriter.header(sampleRate: header.sampleRate, dataByteCount64: UInt64(pcm.count))
        clip.append(pcm)
        let url = try newSegmentClipURL()
        try clip.write(to: url)
        return url
    }

    /// Where a new segment clip is written: `clip.wav` in a folder of its own named for this process
    /// (`OwnedTemporaryFolders`, F996), so a launch after a crash mid-re-run can remove it. The caller
    /// removes the clip's folder (`removeSegmentClip`) when the run ends.
    nonisolated static func newSegmentClipURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            OwnedTemporaryFolders.name(prefix: segmentClipFolderPrefix), isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("clip.wav")
    }

    /// Removes a clip `makeSegmentClip` wrote, with its folder (F996).
    nonisolated static func removeSegmentClip(_ clipURL: URL) {
        let folder = clipURL.deletingLastPathComponent()
        if OwnedTemporaryFolders.owner(of: folder.lastPathComponent, prefix: segmentClipFolderPrefix) != nil {
            try? FileManager.default.removeItem(at: folder)
        } else {
            try? FileManager.default.removeItem(at: clipURL)
        }
    }

    /// A segment clip from a WAV that cannot be byte-sliced — more than one channel, 24- or 32-bit,
    /// float, or the WAVE_FORMAT_EXTENSIBLE wrapper (F581) — or from a one-track import in its own
    /// container, such as .m4a or .caf (F660, through `segmentClip`). Decodes just the segment's frames with
    /// AVFoundation, averages every channel into one, and writes 16-bit mono at the recording's own
    /// rate — the layout `makeSegmentClip` writes for a native recording, which every engine already
    /// takes. The recording is opened for reading only; the clip goes to a fresh temp file, as before.
    ///
    /// **The channels are averaged here, by hand, not by an `AVAudioConverter`.** The first version
    /// used `MonoDownmixConverter`, which does mix stereo and a speaker-labelled layout. But a WAV
    /// with three or more channels and a plain `fmt ` (no WAVE_FORMAT_EXTENSIBLE speaker mask) opens
    /// with a discrete, unlabelled channel layout, and the converter turned that into an all-zero
    /// clip: the engine ran on silence, and its guess was spliced in or "no timestamped text" was
    /// reported — F471's "wrong audio, nothing said", which the refusal this replaced had prevented.
    /// Averaging the decoded float channels has no layout to misread. (The same converter in capture
    /// and dictation is F659.)
    ///
    /// Refused, as F471 refused every such file, only when AVFoundation cannot decode the format at
    /// all. The span is bounded exactly as a byte slice is (`SegmentAudioRange.frameRange`), so a
    /// timestamp past the end is refused here too rather than decoded to the end of the file (F416).
    ///
    /// The one raise the SDK headers name on this path is `AVAudioPCMBuffer`'s initializer, for a
    /// non-PCM format (`AVAudioBuffer.h`); a file's processing format is always PCM — deinterleaved
    /// float, which is also why `floatChannelData` is there to average.
    nonisolated static func decodedSegmentClip(from wavURL: URL, startSeconds: Double, endSeconds: Double) throws -> URL {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: wavURL)
        } catch {
            throw SegmentReRunError.unsupportedAudioLayout
        }
        let source = file.processingFormat
        let channels = Int(source.channelCount)
        // F1045: a file AVAudioFile opens but counts no frames in (an MP4 holding Opus, F1037) raises an
        // Objective-C exception at `framePosition` below, which no `catch` sees. The re-run refuses a
        // non-WAV recording before this; the probe makes the raise impossible here whatever the caller.
        guard source.sampleRate > 0, channels > 0, !DecodedAudio.opensButCountsNoFrames(wavURL) else {
            throw SegmentReRunError.unsupportedAudioLayout
        }
        let frames = try SegmentAudioRange.frameRange(
            startSeconds: startSeconds, endSeconds: endSeconds,
            sampleRate: Int(saturating: source.sampleRate), availableFrames: file.length
        )
        // `AVAudioFrameCount` is 32-bit: a span past `UInt32.max` frames (about a day at 48 kHz) is
        // refused rather than truncated.
        guard let count = AVAudioFrameCount(exactly: frames.count) else {
            throw SegmentReRunError.unsupportedAudioLayout
        }
        var pcm = Data()
        var remaining = count
        do {
            file.framePosition = AVAudioFramePosition(frames.lowerBound)
            // In a loop: a read "attempts to fill the buffer" and reports what it managed
            // (`AVAudioFile.h`), and one read of a mono float file came back 267 frames short of a
            // second in this ticket's test. At most 64 Ki frames a pass, so a long span is never one
            // float buffer the size of the whole passage. Stops at the span's end, or the file's.
            while remaining > 0 {
                let pass = min(65_536, remaining)
                guard let decoded = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: pass) else {
                    throw SegmentReRunError.unsupportedAudioLayout
                }
                try file.read(into: decoded, frameCount: pass)
                let length = Int(decoded.frameLength)
                guard length > 0 else { break }
                guard let channelData = decoded.floatChannelData else { throw SegmentReRunError.unreadableRecording }
                var mono = [Int16](repeating: 0, count: length)
                let scale = 1 / Float(channels)
                for frame in 0..<length {
                    var sum: Float = 0
                    for channel in 0..<channels { sum += channelData[channel][frame] }
                    // NaN becomes silence and ±∞ the rail, not a trap (F354).
                    mono[frame] = Int16(clampedAudioSample: sum * scale)
                }
                mono.withUnsafeBytes { pcm.append(contentsOf: $0) }
                remaining -= min(remaining, decoded.frameLength)
            }
        } catch let error as SegmentReRunError {
            throw error
        } catch {
            throw SegmentReRunError.unreadableRecording
        }
        var clip = WAVWriter.header(sampleRate: UInt32(saturating: source.sampleRate), dataByteCount64: UInt64(pcm.count))
        clip.append(pcm)
        let url = try newSegmentClipURL()
        try clip.write(to: url)
        return url
    }

    /// Backs the library up to a destination as a verified generation snapshot. Injectable so the
    /// Settings wiring is testable without touching a real disk destination; defaults to the real
    /// `BackupCoordinator` (F90). `now` is the generation stamp (epoch seconds).
    var runLibraryBackup: @Sendable (_ source: URL, _ destination: URL, _ now: Int, _ retain: Int) throws -> BackupSummary = {
        try BackupCoordinator.backUp(source: $0, destination: $1, now: $2, retain: $3)
    }
    /// Newest N backup generations to keep at the destination (Settings-controlled, F90).
    ///
    /// Persisted like `selectedEngine`/`linkImportEnabled` above (F461): it used to have no
    /// `UserDefaults` backing at all, so every relaunch silently reset it to 5 regardless of what
    /// the Settings picker showed last, and the next "Back up library…" pruned generations the
    /// user had chosen to keep. A stored value outside the picker's offered set (3/5/10/20) —
    /// hand-edited, or a future build offering a different set — falls back to 5 rather than being
    /// trusted, the same way `selectedLanguage` falls back to `.automatic` on an unrecognised value.
    @Published var backupRetention: Int {
        didSet { defaults.set(backupRetention, forKey: Self.backupRetentionKey) }
    }
    static let backupRetentionKey = "backupRetention"
    static let offeredBackupRetentions = [3, 5, 10, 20]

    /// One reviewed restore awaiting the user's answer (F191 slice E3). Nil when none is pending.
    @Published var pendingLibraryRestore: PendingLibraryRestore?

    /// A restore offer: the plan, and the generation it came from.
    struct PendingLibraryRestore: Equatable {
        let generation: URL
        let plan: BackupRestorePlan
    }

    /// Offers a restore for review. Restores nothing itself (F191 slice E3, in F193's shape).
    ///
    /// The guards are stricter than `backUpLibrary`'s and for a concrete reason: a backup only
    /// READS the library, while this overwrites it — so running during a capture would replace the
    /// index of a meeting being recorded right now.
    ///
    /// **Not refused while the library is read-only (F466)**, where `backUpLibrary` is. A read-only
    /// library is the state a restore exists to repair: when the index and its backup copy are
    /// unreadable and no earlier generation was kept, a full backup is the only way out, and
    /// refusing it is the dead end `MeetingStore.restoreIndexGeneration` is documented to avoid.
    /// It is safe for the same reason that one is: nothing in memory is trusted. The restore copies
    /// files from the backup, keeps the library's current state aside first, and reloads.
    ///
    /// The plan is built with the deep check. It costs minutes on a library of recordings, and this
    /// is the one place that is the right trade: the user is about to overwrite everything they
    /// have, and the cheap check cannot see same-size corruption. A fast answer that might be wrong
    /// is worth less here than a slow one that is not.
    func requestLibraryRestore(from generation: URL) async {
        if let reason = libraryRestoreBlockedReason {
            alertMessage = reason
            return
        }
        let library = store.rootDirectory
        do {
            let plan = try await Task.detached(priority: .userInitiated) {
                try BackupRestorePlan.make(from: generation, into: library, deep: true)
            }.value
            pendingLibraryRestore = PendingLibraryRestore(generation: generation, plan: plan)
        } catch {
            alertMessage = "That backup could not be read, so nothing was changed. \(ErrorPresentation.readable(error))"
        }
    }

    /// Applies the reviewed restore. Does nothing at all unless `confirmed` is true.
    ///
    /// The unconfirmed call is the seam the confirmation hangs on, as in
    /// `recoverLibrary(from:confirmed:)` and `performSourceRebuild(confirmed:)`, and it leaves the
    /// offer standing because the user has not answered yet.
    ///
    /// Only a plan this model produced can be applied — F193's structural guarantee, so a caller
    /// cannot restore something the user never saw described.
    ///
    /// **Synchronous, and the confirmation's buttons call it directly (F434).** SwiftUI runs a
    /// button's action and then dismisses the dialog, and the dismissal's `isPresented` setter
    /// clears `pendingLibraryRestore` before any Task the action started has run. When this was
    /// `async` and the buttons wrapped it in `Task { await … }`, the offer was gone by the time it
    /// was read, so both Restore Library and Restore Anyway closed the dialog and did nothing. The
    /// offer is read here, inside the button's own call, and handed to the work that follows. The
    /// returned Task is that work, for a caller that needs to wait for it.
    ///
    /// Asks `libraryRestoreBlockedReason` again rather than trusting the answer from when the
    /// offer was made (F506): the plan's deep check takes minutes and the dialog can stay open for
    /// longer, and a queued transcription starts on its own when the one before it finishes. From
    /// here until the restore ends the store takes no changes — see `MeetingStore.isRestoringLibrary`.
    @discardableResult
    func performLibraryRestore(confirmed: Bool, acceptingUnverifiedBackup: Bool = false) -> Task<Void, Never>? {
        guard confirmed, let pending = pendingLibraryRestore else { return nil }
        // Taken now: the user has answered, and the dialog that showed it is closing.
        pendingLibraryRestore = nil
        if let reason = libraryRestoreBlockedReason {
            alertMessage = reason
            return nil
        }
        // Before the Task, so the hold covers every moment the restore could still be running.
        objectWillChange.send()
        store.beginLibraryRestore()
        return Task {
            await applyLibraryRestore(pending, acceptingUnverifiedBackup: acceptingUnverifiedBackup)
        }
    }

    /// Why Improve ▸ Suggest Vocabulary Terms… is unavailable, or nil (F611). The terms it suggests go
    /// into the vocabulary, so a list that would refuse them — read-only by itself (F464), or with the
    /// library — must not offer them: the user picked terms and they were refused and lost.
    var suggestVocabularyBlockedReason: String? {
        if let readOnly = libraryReadOnlyFootnote { return readOnly }
        guard store.isListReadOnly(.vocabulary) else { return nil }
        return "Suggest Vocabulary Terms is unavailable while the vocabulary list is read-only. Choose \(DamagedListNotice.actionTitle(for: .vocabulary, health: store.health(of: .vocabulary))) in Business Vocabulary first."
    }

    /// Why a restore is refused while launch's startup recovery is still running (F612).
    nonisolated static let startupRecoveryRestoreRefusal = "WhisperMeet is still recovering recordings from the last session. Wait for it to finish before restoring the library; a restore now would leave out what it recovers."

    /// Why a whole-library restore cannot start now, or nil (F506).
    ///
    /// Anything that writes into a meeting when it finishes would write into the restored one:
    /// a transcription, a summary, a second opinion or segment re-run. A recording or import in
    /// progress would have its index entry overwritten. And so would launch's startup recovery
    /// while it is still indexing interrupted recordings (F612).
    private var libraryRestoreBlockedReason: String? {
        if store.isRestoringLibrary {
            return "A restore is already running. Wait for it to finish."
        }
        // F795: a shrink deletes a meeting's original audio once its compressed copy is saved; a
        // restore copying originals back underneath it could have them deleted again.
        if shrinkRunningID != nil {
            return "Wait for the meeting being shrunk to finish before restoring the library."
        }
        if isRecordingActive || isImporting {
            return "Finish recording or importing before restoring the library."
        }
        if isRunningStartupRecovery {
            return Self.startupRecoveryRestoreRefusal
        }
        if hasActiveTranscription || isRunningAuxiliaryEngine || isSummarizing {
            // F983: by name, as the queued refusal is (F843): the running card and its Cancel are on
            // the meeting's own page.
            var running: [(job: RunningJob, title: String)] = []
            func add(_ job: RunningJob, _ id: UUID?) {
                guard let id else { return }
                running.append((job, store.meeting(id: id)?.title ?? ""))
            }
            add(.transcription, transcription.activeID)
            add(.secondOpinion, secondOpinionRunningID)
            add(.passageRerun, segmentReTranscriptionRunningID)
            // F983, round 2: speaker analysis holds `isRunningAuxiliaryEngine` too, with its own id.
            add(.speakerAnalysis, diarizationRunningID)
            add(.summary, activeSummarizationID)
            return Self.runningJobRestoreRefusal(running)
        }
        // F583: a queued job writes into its meeting when it finishes exactly as a running one does,
        // and a job queued behind Quick Dictation (F470) has no running job to be caught above. The
        // card's own control is "Remove", so that is the word.
        if hasQueuedTranscriptions {
            // F843: by name, so the user can find the page that holds Remove.
            return Self.queuedTranscriptionRestoreRefusal(titles: transcription.pending.map { id in
                store.meeting(id: id)?.title ?? ""
            })
        }
        return nil
    }

    /// The refusal of a restore over queued transcriptions, naming the meetings that are queued
    /// (F843). "The queued transcription" sent the user to find it; the queued card, with its
    /// Remove, is on the meeting's own page, so the meeting is named by its live title. Up to three
    /// are named in full — a batch Transcribe of a whole library can queue dozens, and an alert is
    /// not the place to list them. `nonisolated` and static: text over values, so the wording is
    /// testable without the main actor.
    nonisolated static func queuedTranscriptionRestoreRefusal(titles: [String]) -> String {
        let named = titles.map { title -> String in
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return "“\(trimmed.isEmpty ? "Untitled meeting" : trimmed)”"
        }
        if named.count == 1 {
            return "Wait for the queued transcription of \(named[0]) to finish, or remove it from the queue on that meeting's page, before restoring the library. Its result would be written into the meeting you are restoring."
        }
        let shown = named.count > 3
            ? named.prefix(3).joined(separator: ", ") + " and \(named.count - 3) more"
            : named.joined(separator: ", ")
        return "Wait for the \(named.count) queued transcriptions (\(shown)) to finish, or remove them from the queue on each meeting's page, before restoring the library. Their results would be written into the meetings you are restoring."
    }

    /// A job that writes into its meeting when it finishes, for `runningJobRestoreRefusal` (F983).
    enum RunningJob {
        case transcription, secondOpinion, passageRerun, speakerAnalysis, summary

        func named(_ quotedTitle: String) -> String {
            switch self {
            case .transcription: "the transcription of \(quotedTitle)"
            case .secondOpinion: "the second opinion on \(quotedTitle)"
            case .passageRerun: "the re-run of a passage of \(quotedTitle)"
            case .speakerAnalysis: "the speaker analysis of \(quotedTitle)"
            case .summary: "the summary of \(quotedTitle)"
            }
        }
    }

    /// The refusal of a restore over running work, naming each job and its meeting by its live title
    /// (F983), as `queuedTranscriptionRestoreRefusal` names the queued ones (F843). With nothing to
    /// name — a flag set with no meeting recorded — it falls back to the sentence it replaced.
    nonisolated static func runningJobRestoreRefusal(_ running: [(job: RunningJob, title: String)]) -> String {
        guard !running.isEmpty else {
            return "Wait for the running transcription or summary to finish, or cancel it, before restoring the library. Its result would be written into the meeting you are restoring."
        }
        let named = running.map { entry -> String in
            let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return entry.job.named("“\(trimmed.isEmpty ? "Untitled meeting" : trimmed)”")
        }
        let list = named.count == 1
            ? named[0]
            : named.dropLast().joined(separator: ", ") + " and " + named[named.count - 1]
        if named.count == 1 {
            return "Wait for \(list) to finish, or cancel it on that meeting's page, before restoring the library. Its result would be written into the meeting you are restoring."
        }
        return "Wait for \(list) to finish, or cancel them on each meeting's page, before restoring the library. Their results would be written into the meetings you are restoring."
    }

    /// Whether the Settings restore controls should show a restore in progress. The store holds
    /// the fact; this is its view-facing name.
    var isRestoringLibrary: Bool { store.isRestoringLibrary }

    private func applyLibraryRestore(
        _ pending: PendingLibraryRestore, acceptingUnverifiedBackup: Bool
    ) async {
        let library = store.rootDirectory
        // A restore writes a new safety copy, and one that fails after its snapshot leaves it too
        // (`BackupRestore`); Settings' list must not omit it (F855).
        defer { refreshRestoreSnapshots() }
        // The launch skips its recovery work on a read-only library (F466), so a restore that
        // repairs one has that work to resume — see below.
        let wasReadOnly = store.isDegraded
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try BackupRestore.apply(
                    pending.plan,
                    from: pending.generation,
                    into: library,
                    acceptingUnverifiedBackup: acceptingUnverifiedBackup
                )
            }.value
            // The files on disk changed underneath this object, with no write algorithm to notice.
            store.reloadAfterLibraryRestore()
            endLibraryRestore()
            if wasReadOnly, !store.isDegraded {
                // As `recoverLibrary` does, and for its reason: `performStartupRecovery` marked
                // itself done before its read-only early return, so without this the notes backfill
                // and the interrupted-recording rebuild wait for a relaunch nobody is told to do.
                // After the hold ends, because that work writes to the library.
                didPerformStartupRecovery = false
                Task { await performStartupRecovery() }
            } else if !store.isDegraded {
                // F610: a backup can be taken while a transcription runs (`backUpLibrary` does not
                // refuse then), so the restored index can hold a meeting as `.processing` that no
                // job in this process owns — the restore refused to start over a running or queued
                // one. Left alone it shows a spinner, a Cancel that does nothing, and "already being
                // transcribed", until a relaunch runs this sweep. Only this sweep, because on a
                // healthy library the launch runs the rest of its startup work itself; that is what
                // separates this branch from the one above, which re-runs all of it because the
                // launch skipped it. The orphan sweep in that work lists again every recording folder
                // the restored index does not reference — the recordings made since the backup — so
                // the branch above lists them now and the next launch does on this one; the message
                // below says which (F699, tested in `RestoreLeftOutRecordingsTests`). Synchronous,
                // and after the hold ends, because it writes to the library.
                recoverInterruptedTranscriptions()
            }
            // Asked of the reload, not assumed from the copy (F463). Every file can land and the
            // library still not open — an older backup carries no checksums, so a damaged index in
            // it is found only now — and announcing success over a read-only library is the F187
            // honesty rule broken in the one place the user is most likely to believe it.
            var message = store.isDegraded
                ? ReadOnlyLibraryNotice.stillReadOnly(
                    afterWriting: "The backup's files were copied into your library", store.health,
                    onDisk: store.indexOnDisk
                )
                : "Your library was restored from the backup."
            if let snapshot = outcome.preRestoreSnapshot {
                // Named, because the user may want it back and because a restore that silently
                // disposed of their previous library would not be reversible.
                message += " Your previous library was kept at \(snapshot.lastPathComponent) inside the library folder."
            }
            // F699: what happens to the recordings the backup lacks, said per branch, because the
            // branches differ. The repaired read-only library re-runs startup recovery above, whose
            // orphan sweep lists them again now; a healthy one leaves that to the next launch; and a
            // library still read-only lists nothing until it opens normally (`orphanedRecordings`
            // returns nothing while degraded).
            let recordings = pending.plan.recordingsNotInBackup.count
            if recordings > 0 {
                let one = recordings == 1
                let comeBack: String
                let when: String
                if wasReadOnly, !store.isDegraded {
                    comeBack = one ? "is being added back now as a recovered recording" : "are being added back now as recovered recordings"
                    when = ""
                } else {
                    comeBack = one ? "will come back as a recovered recording" : "will come back as recovered recordings"
                    when = store.isDegraded ? " once the library opens normally" : " the next time WhisperMeet opens"
                }
                // Round 2: not "without its title". The sweep reads back the title typed while
                // recording from `session.json` (F298); what does not come back is the transcript,
                // the notes, and a title changed after Stop.
                let without = one ? "without its notes or transcript" : "without their notes or transcripts"
                let title = one
                    ? "a title typed while it was recording comes back with it"
                    : "a title typed while recording comes back with each"
                message += one
                    ? " 1 recording made since that backup is not in it. It stays on disk and \(comeBack)\(when), \(without); \(title)."
                    : " \(recordings) recordings made since that backup are not in it. They stay on disk and \(comeBack)\(when), \(without); \(title)."
            }
            let others = pending.plan.otherFilesNotInBackup.count
            if others > 0 {
                message += " \(others) \(recordings > 0 ? "other " : "")file(s) not in that backup were left in place."
            }
            alertMessage = message
        } catch {
            endLibraryRestore()
            // The offer is not put back. It was taken when the user answered, and the dialog it
            // belonged to has closed; `BackupRestore` either wrote nothing or has already rolled
            // the library back, so choosing the same backup again is safe.
            alertMessage = "The library could not be restored, and nothing was changed. \(ErrorPresentation.readable(error))"
        }
    }

    /// Ends the hold `performLibraryRestore` began (F506), on both of the restore's paths, and
    /// starts anything the hold kept waiting (F583) — normally nothing, since the busy reason
    /// refuses a restore over a queued job; this is what makes the pump's refusal a deferral.
    private func endLibraryRestore() {
        objectWillChange.send()
        store.endLibraryRestore()
        pumpTranscriptionQueue()
    }

    /// One retained index generation, described for the user to choose between (F193).
    ///
    /// On the model and static for the same reason the two restore messages are: the view that
    /// shows it is `private` and unreachable from tests, and a user picking which copy of their
    /// library to go back to is choosing from these strings alone.
    ///
    /// Record count and date are what distinguish them — a fingerprint is not a decision aid. An
    /// entry whose bytes no longer match its own name is labelled rather than hidden, because
    /// `restoreIndexGeneration` will refuse it and a silently-absent option looks like a bug.
    /// `nonisolated` because it is pure text over a `Sendable` value and touches no model state —
    /// so a test can assert the strings without driving the main actor.
    nonisolated static func generationLabel(_ generation: RetainedGeneration) -> String {
        var parts: [String] = []
        if let count = generation.recordCount {
            parts.append(count == 1 ? "1 meeting" : "\(count) meetings")
        }
        if let epoch = generation.wroteAtEpochSeconds {
            parts.append(Date(timeIntervalSince1970: TimeInterval(epoch))
                .formatted(date: .abbreviated, time: .shortened))
        }
        if !generation.bytesMatchName { parts.append("damaged — cannot be used") }
        return parts.isEmpty ? generation.name : parts.joined(separator: " · ")
    }

    /// The restore confirmation's body (F191 slice E3).
    ///
    /// On the model rather than in the view, and static, for the reason
    /// `rebuildConfirmationMessage` is: the view is `private` and unreachable from tests, and this
    /// text makes four promises the user is deciding on. A promise nothing asserts is a promise
    /// that drifts.
    ///
    /// It leads with what is NOT in the backup when there is anything, because that is the only
    /// item on the list the user cannot undo by restoring again — E1 computes that set precisely so
    /// this sentence can exist.
    ///
    /// It counts recordings, not files, and says they come back as recovered recordings (F699): the
    /// launch's orphan sweep lists them again, and the user chose keeping that over hiding them. They
    /// come back without notes or transcript, but with a title typed while recording, which the sweep
    /// reads from `session.json` (F298; corrected in round 2).
    /// `libraryIsReadOnly` because a restore that repairs a read-only library re-runs that sweep
    /// at once, so "the next time WhisperMeet opens" would be wrong there.
    static func restoreConfirmationMessage(
        _ pending: PendingLibraryRestore,
        libraryIsReadOnly: Bool = false
    ) -> String {
        let plan = pending.plan
        var lines: [String] = []
        let recordings = plan.recordingsNotInBackup.count
        if recordings > 0 {
            let when = libraryIsReadOnly ? "as soon as the restored library opens" : "the next time WhisperMeet opens"
            lines.append(recordings == 1
                ? "1 recording in your library is not in this backup. It will stay on disk, and will come back as a recovered recording \(when), without its notes or transcript. A title typed while it was recording comes back with it; a title changed after that does not."
                : "\(recordings) recordings in your library are not in this backup. They will stay on disk, and will come back as recovered recordings \(when), without their notes or transcripts. A title typed while recording comes back with each; a title changed after that does not.")
        }
        let others = plan.otherFilesNotInBackup.count
        if others > 0 {
            lines.append("\(others) \(recordings > 0 ? "other " : "")file(s) in your library are not in this backup. They will be left on disk.")
        }
        lines.append("\(plan.wouldOverwrite.count) file(s) will be replaced and \(plan.wouldAdd.count) restored.")
        lines.append("Your current library will be copied aside first and kept, so this can be undone.")
        if plan.verification.isUnverifiable {
            lines.append("This backup was made by an earlier version and carries no checksums, so WhisperMeet could not confirm it is intact.")
        } else if !plan.verification.isIntact {
            lines.append("This backup did not pass its own checks and cannot be restored: " + plan.verification.problems.prefix(3).joined(separator: " "))
        }
        return lines.joined(separator: "\n\n")
    }

    /// Dismisses a pending restore offer without restoring anything.
    func cancelLibraryRestore() {
        pendingLibraryRestore = nil
    }

    /// Copy the meeting library to a chosen backup folder as a new verified snapshot. Read-only on the
    /// source; surfaces success or the failure reason through `alertMessage` (F90). Refuses while a
    /// recording or import is active so it never snapshots changing files, and runs the copy/hash work
    /// off the main actor so the UI doesn't stall (F137).
    func backUpLibrary(to destination: URL, now: Int = Int(Date().timeIntervalSince1970)) async {
        // Refused while the library is read-only, ahead of the busyness guard below and of any
        // filesystem work — this is not about a transient conflict but about the library being
        // untrustworthy (F187). A backup taken from a library the app could not fully read is worse
        // than no backup: the snapshot captures the DAMAGED `meetings.json`, and the same run prunes
        // complete generations beyond `backupRetention`, so the user's last good off-library copies of
        // a readable index are replaced by copies of the truncated one. "Back this up before I touch
        // anything" is the most intuitive move here and would be the destructive one. While degraded
        // the only safe action is to change nothing at all; recovery is the manual path in
        // `docs/RECOVERY.md`, and a backup taken after that is a backup worth having.
        guard libraryAcceptsChanges("Backing up the library") else { return }
        // F611: the same reason for a damaged word list. Since F464 a damaged `vocabulary.json` or
        // `replacement-rules.json` leaves the library writable, so the guard above no longer covers
        // the lists — and every backup run here copied the damaged file and pruned, one run at a
        // time, the generations that held a readable one. Deferred until the user keeps the list
        // they see, which is one button and lifts this at once.
        if let refusal = store.backupRefusalForReadOnlyList() {
            alertMessage = refusal
            return
        }
        guard !isRecordingActive, !isImporting else {
            alertMessage = "Finish recording or importing before backing up the library."
            return
        }
        guard shrinkRunningID == nil else {
            alertMessage = "Wait for the meeting being shrunk to finish before backing up the library."
            return
        }
        isBackingUp = true
        defer { isBackingUp = false }
        let source = store.rootDirectory
        let retain = backupRetention
        let run = runLibraryBackup
        do {
            let summary = try await Task.detached(priority: .userInitiated) {
                try run(source, destination, now, retain)
            }.value
            alertMessage = "Library backed up: \(summary.copied) file(s) copied, \(summary.skipped) unchanged."
                + (summary.prunedGenerations.isEmpty ? "" : " Removed \(summary.prunedGenerations.count) old backup(s).")
        } catch {
            alertMessage = ErrorPresentation.readable(error)
        }
    }

    /// The one place that turns a rebuild's truncation into words (F256).
    ///
    /// Both `InterruptedRecordingRecovery.recover` call sites need it, and they disagreed: the
    /// startup sweep reported the truncation and `stopRecording`'s error path did not, so the same
    /// bad block produced a "Partly Recovered Meeting" on one route and an ordinary four-second
    /// meeting under the user's own title on the other. The throwing-read half of F256 was global;
    /// this half was not.
    static func recoveryWarning(for recovered: RecoveredRecording) -> String? {
        recovered.truncatedAtSeconds.map {
            "The rebuilt audio stops at \(TranscriptFormatter.clock($0)) because a source track could not be read past that point. Anything recorded after that is missing from this file."
        }
    }

    /// Shown instead of the ordinary recovery notice when almost nothing survived (F256). Names the
    /// raw tracks because they are the only remaining route to the missing audio — nothing re-runs
    /// recovery on a folder once it is indexed (F267).
    static let severelyTruncatedRecoveryMessage = "Most of this recording could not be rebuilt because a source track became unreadable. The original microphone and system tracks are still in this meeting's folder and have not been changed."

    func performStartupRecovery() async {
        guard !didPerformStartupRecovery else { return }
        didPerformStartupRecovery = true
        // Every return below ends it, so a restore is held off only while this runs (F612).
        startupRecoveryRuns += 1
        defer { startupRecoveryRuns -= 1 }
        // F318: the watched folder starts only once everything below has settled the library.
        defer { restartWatchedFolder() }
        // F257: idempotent, and started here because this is the one method that runs once per
        // launch regardless of window state now that `AppLifecycle` owns the call.
        observeStorageErrors()
        // F370/F476: captured here, not reported, and put first in the ONE combined summary so it
        // survives. Before the runtime reclaims below, because those can take seconds and the stamp
        // (`crashReportsSinceLastLaunch`'s side effect) should advance promptly — but the notice
        // text itself is only ever shown at the bottom, alongside whatever else this launch has to
        // say, or a later report would silently replace it: there is only one `alertMessage` slot,
        // and a crash mid-meeting (F356's shape) is exactly the launch where the orphan sweep below
        // also has something to report.
        //
        // F640: only the reports are captured here; `startupSummary` words the notice at the end,
        // because whether it may say "Nothing was lost" depends on everything below — it may only
        // when nothing else is said.
        var messages: [String] = []
        let crashes = crashReportsSinceLastLaunch()
        // F996: what an engine, helper or re-run left in the temporary folder when a crash or a
        // force-quit skipped its `defer`. Off the main actor, and never from a test process (F937).
        if TestProcess.allowsRealAccess(to: Self.launchFolderSweepRefusal) {
            let scratch = FileManager.default.temporaryDirectory
            Task.detached(priority: .utility) { Self.removeAbandonedTemporaryFolders(in: scratch) }
        }
        // F520: the meetings-critical Whisper venv first, for the reason all four share — an install
        // interrupted mid-swap leaves the working runtime in a hidden backup, and the probe below
        // must see it restored.
        await reclaimInterruptedWhisperInstall()
        // Self-heal an interrupted Qwen install *before* refreshing runtime state, so a runtime that a
        // force-quit mid-install stranded in a backup dir is restored and shows as installed rather
        // than "not installed" (F33 wires the tested `setup-qwen-asr.sh` recovery branch to launch).
        await reclaimInterruptedQwenInstall()
        // The same self-heal for the speaker-analysis runtime, and for the same reason (F219): an
        // install interrupted mid-swap can leave the previous runtime in a `.Diarization-backup-*`
        // dir with `Diarization/` gone, which reports as "not installed" until it is reclaimed. It
        // must therefore also run BEFORE the probe below, or this launch shows the wrong state.
        await reclaimInterruptedDiarizationInstall()
        // And the summarizer (F167), for the same reason and before the same probe: an install
        // interrupted mid-swap reports as "not installed" until it is reclaimed.
        await reclaimInterruptedSummarizerInstall()
        refreshRuntime()
        refreshRecordingPreflight()
        messages.append(contentsOf: store.startupRecoveryMessages)
        // A library that did not fully load must never be "recovered" into a lesser one (F187). Every
        // recording folder looks orphaned when the in-memory index is empty, which is how ten meetings
        // became blank stubs on 2026-08-14. Show the state and stop; the user decides what happens next.
        if store.isDegraded {
            // Said per state (F540): "the unreadable index was copied aside" was false for the wipe
            // shape and for a stale-backup load, and nothing said two versions were found.
            messages.append(ReadOnlyLibraryNotice.startup(for: store.health, onDisk: store.indexOnDisk))
            // `report`, not a bare assignment (F257): this is the startup-recovery summary, and a
            // launch with no window — a login item, or a window closed before this ran — showed it
            // to nobody. It is the notice that tells a user their recording came back.
            if let summary = Self.startupSummary(crashes: crashes, messages: messages) { report(summary) }
            return
        }

        // Every meeting's transcript and summary is mirrored as notes.md beside its audio, so the
        // text survives even an index loss (F198). Idempotent: an up-to-date library writes nothing.
        // After a time-zone change each sidecar is rewritten once, its date in the new zone and
        // naming that offset (F568).
        // Awaited, but the sweep itself runs detached off the main actor — see the store.
        await store.backfillNotesSidecars()
        // F753: an indexed capture whose `stop()` failed to write `source-tracks.json` gets it from
        // the alignment its session kept. A restore cannot begin meanwhile (F612).
        await retryMissingSourceTrackManifests()
        // F609: what a delete set aside and could not remove — or a crash left between its rename
        // and its removal — goes now; anything that still will not go is said.
        if let remnants = store.sweepSetAsideRecordings() { messages.append(remnants) }

        do {
            let recover = recoverInterruptedRecording
            // F255: refuse to rebuild while another live instance owns the library. A running
            // capture's folder holds only growing `.f32` tracks and no finalized WAV — `meeting.wav`
            // is written by `AudioCaptureEngine.stop()` — so it is structurally identical to an
            // interrupted one. Without this, a second instance rebuilds the LIVE folder, indexes the
            // partial result, and the complete `meeting.wav` that arrives afterwards has nothing
            // pointing at it: the user's real recording is stranded on disk.
            //
            // Evaluated ONCE. The lease is loop-invariant, and testing it per folder would append
            // the same paragraph N times to `messages`, which are joined with a blank line.
            //
            // Only this loop is gated. `recover` is also reached from `stopRecording`'s error path,
            // where this instance is recovering its OWN folder after its own finalization failed —
            // and since nothing gates `startRecording` on the lease, that instance may well not hold
            // it. Gating the function instead of the loop would break exactly that case.
            // F188: re-ask before deciding, because the answer in hand is from `MeetingStore.init`.
            // This method runs AGAIN mid-session — `recoverLibrary` and `rebuildLibraryFromFolders`
            // both reset `didPerformStartupRecovery` and call it once the library is writable — so
            // without this, the second sweep refuses to rebuild the user's own crashed recording on
            // the strength of a rival copy that quit before they pressed Restore, and the notice
            // below tells them to quit something that is not running. `refreshWriterLease()`
            // returns a lease we already hold without re-acquiring it — no `open`, no `flock`, only
            // the path resolution that keys the memo (F407) — so the ordinary launch pays almost
            // nothing for it.
            store.refreshWriterLease()
            let lease = store.writerLease
            // Asked even when the gate is shut, so the notice below is about folders that actually
            // exist. `orphanedRecordings()` is a pure read-and-report — that is the stated reason
            // the gate is not inside it — so calling it while refusing to act on it is safe.
            // Without this, opening a second copy over a perfectly clean library told the user to
            // quit and relaunch to finish recovering nothing, on every launch.
            let orphans = try store.orphanedRecordings()
            // F297: the lease answers "is another copy open"; the folder's own capture lock answers
            // "is THIS folder's writer alive", and the kernel answers it — a crashed writer's lock
            // is free, a live one's is held. So a recording that crashed in one instance is
            // rebuilt even while another copy is open, which F255 had recorded as its accepted
            // trade-off; a folder whose writer is alive is refused even when the lease says go,
            // which F255 could not do; and a folder with no lock file (a build before this one)
            // is decided by the lease exactly as before. `mayRebuild(folder:lease:)` is that rule.
            //
            // A free lock is TAKEN here and held through the rebuild below, so a third instance
            // probing the same folder meanwhile sees a live holder rather than joining in.
            var live: Set<URL> = []
            // F894: the link imports `settleInterruptedLinkImport` decided, tidied once all are indexed.
            var settledLinkImports: [UUID] = []
            var probeLocks: [URL: RecordingCaptureLock.Handle] = [:]
            var candidates: [OrphanedRecording] = []
            var deferredForLease = 0
            for orphan in orphans {
                let probe = RecordingCaptureLock.probe(in: orphan.directory)
                if case .released(let handle) = probe { probeLocks[orphan.directory] = handle }
                if case .heldByLiveWriter = probe {
                    // Kept among the candidates so the "still in progress" notice below covers it,
                    // and in `live` so the loop never touches it.
                    live.insert(orphan.directory)
                    candidates.append(orphan)
                } else if InterruptedRecordingRecovery.mayRebuild(folder: probe, lease: lease) {
                    candidates.append(orphan)
                } else {
                    deferredForLease += 1
                }
            }
            if deferredForLease > 0 {
                // Only about folders the lease actually deferred. Before F297 this named the other
                // copy for every orphan, including the user's own crashed recording.
                messages.append(
                    "Another copy of WhisperMeet is open, so interrupted recordings were left untouched. Your audio is safe where it is. Quit the other copy and reopen WhisperMeet to finish recovering them."
                )
            }
            // F279: refuse any folder that is being written to right now, whatever the lease says.
            //
            // The lease answers "is another instance open", which is not the same question and
            // misses the case F255 left open: an instance whose rival has since quit still
            // believes `.heldElsewhere` for the rest of its life, nothing gates `startRecording`
            // on the lease, and a third instance then holds `.held` and rebuilds its live folder.
            // Growth between two samples answers the actual question directly.
            //
            // One sleep for the whole sweep rather than one per folder, and skipped entirely when
            // nothing looks orphaned — which is the normal case, so this costs launches nothing.
            // An ADDITIONAL refusal, never a replacement for the lease gate: if the probe is wrong
            // in some case nobody has thought of, the failure is a deferred recovery rather than a
            // re-run of F255. (F297's capture lock is the same kind of thing — it adds a refusal,
            // and vouches only for a folder it has positive evidence about — so the two stack.)
            if !candidates.isEmpty {
                // F283: a capture inside an outage it intends to resume is NOT growing, because
                // nothing is capturing — that is what the gap is. Growth alone therefore reads a
                // sleeping recording as dead, and F255's lease gate does not cover it either: the
                // instance sweeping here is a first launch after wake and holds the lease
                // legitimately, while the recorder holds a valid one and is about to resume. Both
                // guards miss it, which is why this one is not optional.
                //
                // Asked BEFORE the growth probe and short-circuiting it: a folder the writer has
                // declared mid-outage needs no sampling, and skipping the sleep is the common
                // case's reward.
                let now = Date()
                for candidate in candidates {
                    if RecordingSessionSidecar.read(in: candidate.directory)?
                        .isMidOutage(now: now) == true {
                        live.insert(candidate.directory)
                    }
                }
                let sampled = candidates.filter { !live.contains($0.directory) }
                let before = sampled.map {
                    ($0.directory, sampleRecordingFolderLiveness($0.directory))
                }
                if !before.isEmpty {
                    try? await Task.sleep(for: .milliseconds(400))
                    for (directory, first) in before {
                        let second = sampleRecordingFolderLiveness(directory)
                        if RecordingFolderLiveness.isGrowing(from: first, to: second) {
                            live.insert(directory)
                        }
                    }
                }
                // F946: growth misses a writer that is alive but stalled for longer than the samples
                // are apart, and for a link import that meant choosing the download over a WAV ffmpeg
                // was still writing. An open file is a positive sign, so a link import whose files a
                // process holds open is live too — for as long as that process holds them, which ends
                // when it exits, however it exits. Link imports only (`source.json`); a capture's
                // folder has its own lock (F297).
                var heldImportFiles: [URL: [String]] = [:]
                for candidate in candidates where !live.contains(candidate.directory)
                    && MediaSource.read(in: candidate.directory) != nil {
                    let held = await importFilesHeldOpen(in: candidate.directory)
                    if !held.isEmpty {
                        live.insert(candidate.directory)
                        heldImportFiles[candidate.directory] = held
                    }
                }
                if !live.isEmpty {
                    // F453: since the probe also watches an import's files, a live folder can be a
                    // link import whose downloader outlived the app — told apart by the provenance
                    // sidecar only a link import writes. Nothing adds it "when that recording
                    // stops"; the next launch after it finishes does, so it gets its own sentence.
                    let liveImports = live.filter { MediaSource.read(in: $0) != nil }
                    if liveImports.count < live.count {
                        messages.append(Self.recordingStillInProgress)
                    }
                    if !liveImports.isEmpty {
                        // F973: by the name of whatever holds its files, so a user with a stuck
                        // writer knows what to quit. A folder found live by growth alone is asked
                        // which of its files are held too.
                        var holders = Set<String>()
                        for directory in liveImports {
                            let held: [String]
                            if let known = heldImportFiles[directory] {
                                held = known
                            } else {
                                held = await importFilesHeldOpen(in: directory)
                            }
                            let names = importFileHolderNames
                            let found = await Task.detached(priority: .utility) {
                                held.flatMap { names(directory.appendingPathComponent($0)) }
                            }.value
                            holders.formUnion(found)
                        }
                        messages.append(Self.linkImportStillBeingWritten(heldBy: holders.sorted()))
                    }
                }
            }
            for orphan in candidates where !live.contains(orphan.directory) {
                let recovered: RecoveredRecording?
                do {
                    recovered = try await Task.detached(priority: .utility) {
                        try recover(orphan.directory)
                    }.value
                } catch {
                    // One unreadable/broken orphan folder must not abort recovery of the rest (F47).
                    // The folder is left untouched (raw tracks preserved) and reported.
                    messages.append(
                        "An interrupted recording folder at \(orphan.directory.path) could not be rebuilt and was left untouched. \(ErrorPresentation.readable(error))"
                    )
                    continue
                }
                // F308: read back what `importFromURL` wrote. The sidecar goes into the folder
                // before the download starts, "so a crash mid-download still leaves a recoverable
                // link import" — and until now nothing read it, so that crash recovered the audio
                // and lost the link. The same shape as F274's `session.json`.
                //
                // Read ONCE, above every branch, and passed to all four upserts — including the
                // two capture-only ones, where a capture folder has no `source.json` and this is
                // nil. F303 exists because a field was set on one branch and not its sibling; a
                // value every branch receives cannot be forgotten by one of them.
                //
                // Nil for absent, unreadable or corrupt: it can add provenance to a recovery and
                // can never fail one.
                let mediaSource = MediaSource.read(in: orphan.directory)
                let provenanceTags = Self.provenanceTags(for: mediaSource)
                guard var recovered else {
                    if let imported = InterruptedRecordingRecovery.importedRecordingCandidate(
                        in: orphan.directory
                    ) {
                        let failedTitle = "Unverified Import \(orphan.createdAt.formatted(date: .abbreviated, time: .shortened))"
                        let message = "WhisperMeet preserved this interrupted import, but it was empty or macOS could not verify it as playable audio or video. The original file remains on this Mac; replace it with a valid recording or delete this entry."
                        store.upsert(MeetingRecord(
                            id: orphan.id,
                            title: failedTitle,
                            createdAt: orphan.createdAt,
                            recordingPath: store.relativeRecordingPath(for: imported),
                            status: .failed,
                            errorMessage: message,
                            tags: provenanceTags,
                            // F303: stated literally because there is no `RecoveredRecording` here
                            // — this branch is the `guard let recovered else`, reached precisely
                            // via `importedRecordingCandidate`, so the source is known from how we
                            // got here. That asymmetry with the branch below is why F273 missed
                            // both: the sibling had `recovered.source` to hand and this one did
                            // not, so the omission reads as a scope limit rather than a decision.
                            recoverySource: RecoveredRecording.Source.importedRecording.rawValue,
                            source: mediaSource
                        ))
                        messages.append("\(failedTitle) needs attention. \(message)")
                        continue
                    }
                    // F311: a link import that died before any audio arrived. `importFromURL`
                    // writes `source.json` BEFORE the download starts, deliberately, "so a crash
                    // mid-download still leaves a recoverable link import" — but yt-dlp writes
                    // `recording.<ext>.part` until it finishes and the candidate scan does not
                    // match a `.part`. So the folder holds the sidecar and maybe a partial file:
                    // no audio to recover, no candidate to index, and `removeIfEmpty` refuses
                    // because it is not empty. It fell through to the message below, and since
                    // nothing about the folder changed it said so again on every launch, forever.
                    // Reproduced by `InterruptedLinkImportTests`, not only traced.
                    //
                    // Indexed once rather than deleted, which is a decision and mine — no user
                    // input settled it. The sidecar exists so the URL outlives a crash and its
                    // comment promises the folder is "recoverable as a link import rather than an
                    // anonymous orphan folder"; the user has that URL nowhere else, so deleting it
                    // after one message would break the promise to save a directory. An indexed
                    // entry also ends the repetition on its own, because `orphanedRecordings()`
                    // skips folders whose UUID is already in the index.
                    //
                    // Only for a link import. A capture folder that produced no audio has no
                    // sidecar, nothing to retry and no URL worth keeping, so it keeps the message.
                    if let mediaSource {
                        let failedTitle = "Interrupted import from \(mediaSource.host)"
                        let message = "This import stopped before any audio finished downloading, so there is nothing to play. Its link was kept — open the source to try again, or delete this entry."
                        store.upsert(MeetingRecord(
                            id: orphan.id,
                            title: failedTitle,
                            createdAt: orphan.createdAt,
                            status: .failed,
                            errorMessage: message,
                            tags: provenanceTags,
                            source: mediaSource
                        ))
                        messages.append("\(failedTitle) needs attention. \(message)")
                        continue
                    }
                    if (try? InterruptedRecordingRecovery.removeIfEmpty(
                        in: orphan.directory
                    )) == true {
                        continue
                    }
                    messages.append(
                        "An interrupted recording folder was kept at \(orphan.directory.path), but it did not contain enough audio to rebuild a WAV."
                    )
                    continue
                }
                // F274: read back what F258 wrote. Hoisted above the title because F298 needs it
                // here — the user's own title is the one field distinguishing two meetings recorded
                // the same afternoon, and it was being overwritten by a synthesized name.
                let session = RecordingSessionSidecar.read(in: orphan.directory)
                let synthesizedTitle = "Recovered Meeting \(orphan.createdAt.formatted(date: .abbreviated, time: .shortened))"
                // Trimmed, because a whitespace-only title is not a title: it would render as a
                // blank row, indistinguishable from a bug in the sidebar.
                let userTitle = session?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = userTitle.isEmpty ? synthesizedTitle : userTitle
                var duration = recovered.duration > 0
                    ? recovered.duration
                    : await Self.loadDuration(of: recovered.recordingURL)
                // F453, F911: a link import interrupted while ffmpeg extracted its audio. The folder
                // can hold the complete download beside the WAV the import was making, and which of
                // the two the meeting is made from — and whether a download macOS cannot open is
                // converted here — is `settleInterruptedLinkImport`'s decision. Only for a link import
                // (`source.json`): a file import's `recording.<ext>` is the user's own file, with no
                // conversion in progress. The download is never touched.
                var linkImportWarning: String?
                if recovered.source == .importedRecording, let mediaSource {
                    settledLinkImports.append(orphan.id)
                    switch await settleInterruptedLinkImport(recovered, duration: duration) {
                    case .leaveForNextLaunch:
                        // Nothing is indexed, so the next launch finds the folder as it was.
                        continue
                    case let .unfinished(reason, download):
                        messages.append(indexUnfinishedLinkImport(
                            orphan: orphan, download: download, reason: reason,
                            mediaSource: mediaSource, provenanceTags: provenanceTags
                        ))
                        continue
                    case let .converting(conversion, download):
                        // F912: still converting when the launch stopped waiting. Left running; the
                        // meeting is added when it ends, and a quit cancels it (`cancelWorkForQuit`),
                        // which indexes nothing, so the next launch finds the folder as it was.
                        messages.append(Self.linkImportStillConverting(host: mediaSource.host))
                        let id = orphan.id
                        deferredLinkImportConversions[id] = Task { [weak self] in
                            // Cancelling this task cancels the conversion it waits for: `conversion`
                            // is its own task, which a cancelled await would otherwise leave running.
                            await withTaskCancellationHandler {
                                await self?.finishDeferredLinkImportConversion(
                                    orphan: orphan, download: download, conversion: conversion,
                                    mediaSource: mediaSource, provenanceTags: provenanceTags
                                )
                            } onCancel: {
                                conversion.cancel()
                            }
                            self?.deferredLinkImportConversions[id] = nil
                        }
                        continue
                    case let .recording(settled, settledDuration, warning):
                        recovered = settled
                        duration = settledDuration
                        linkImportWarning = warning
                    }
                }
                if recovered.source == .importedRecording, duration <= 0 {
                    let failedTitle = "Unverified Import \(orphan.createdAt.formatted(date: .abbreviated, time: .shortened))"
                    let message = "WhisperMeet preserved this interrupted import, but macOS could not verify it as playable audio or video. The original file remains on this Mac; replace it with a valid recording or delete this entry."
                    store.upsert(MeetingRecord(
                        id: orphan.id,
                        title: failedTitle,
                        createdAt: orphan.createdAt,
                        recordingPath: store.relativeRecordingPath(for: recovered.recordingURL),
                        status: .failed,
                        errorMessage: message,
                        tags: provenanceTags,
                        // F303: without this the meeting renders no recording caveat at all —
                        // `recoveryCaveats(for:)` is built from `recoveryWarning`,
                        // `staleTranscriptWarning` and `recoverySource`, and this upsert set none
                        // of the three. So the only record that it came from an interrupted import
                        // was `errorMessage`, which `performTranscription` clears on start and on
                        // success. That is F273's defect exactly, in the branch F273 skipped, and
                        // transcription is deliberately still offered here (see the comment below
                        // on the severely-truncated sibling).
                        recoverySource: recovered.source.rawValue,
                        source: mediaSource
                    ))
                    messages.append("\(failedTitle) needs attention. \(message)")
                    continue
                }
                // The sidecar is the only place a marker offset survives a crash, ⌘Q or a
                // shutdown, and until F274 nothing read it — so a recovered meeting came back with
                // zero markers while its offsets sat on disk beside it. `interruptedBySleepAt` was
                // write-only for the same reason: F253 records WHY the capture stopped and nothing
                // ever said so.
                //
                // No health report is read, because there is none: `RecordingSession` has no such
                // field, so F258 never wrote one. The ticket lists it; the code does not have it.
                //
                // Absent or unreadable is a normal state, not a failure. `session.json` is written
                // best-effort — a metadata write must never be able to fail a capture that is
                // working — so recovery cannot depend on it and must not invent what it says.
                // (`session` itself is read above, where the title needs it.)
                let recoveredMarkers = session?.markers.isEmpty == false ? session?.markers : nil
                // F256. The rebuild reports where it stopped; say so on the meeting itself, not
                // only in the startup alert the user dismisses once.
                // F911: a link import's WAV that could not be checked against its download says so.
                let recoveryWarning = linkImportWarning ?? Self.recoveryWarning(for: recovered)
                // Below a tenth of what the tracks promised, "technically recovered" would
                // masquerade as recovered — a two-second stub titled like an ordinary meeting. It
                // lands as `.failed` naming the raw tracks instead. What `.failed` buys is the
                // title, the red icon and the error text; transcription is still offered, as it is
                // for `.recorded`, because the surviving audio may still be worth transcribing.
                if recovered.isSeverelyTruncated {
                    // F298: keep the user's own title and the caveat, not one or the other. The
                    // caveat is what they scan the list for; the title is how they find this
                    // meeting among three from the same day.
                    let failedTitle = userTitle.isEmpty
                        ? "Partly Recovered Meeting \(orphan.createdAt.formatted(date: .abbreviated, time: .shortened))"
                        : "\(userTitle) (partly recovered)"
                    store.upsert(MeetingRecord(
                        id: orphan.id,
                        title: failedTitle,
                        createdAt: orphan.createdAt,
                        duration: duration,
                        recordingPath: store.relativeRecordingPath(for: recovered.recordingURL),
                        status: .failed,
                        errorMessage: Self.severelyTruncatedRecoveryMessage,
                        // Markers travel even here — arguably especially here. They are the user's
                        // own notes about where something happened, and a meeting whose audio is
                        // mostly gone is the one where they matter most.
                        markers: recoveredMarkers,
                        tags: provenanceTags,
                        recoveryWarning: recoveryWarning,
                        recoverySource: recovered.source.rawValue,
                        source: mediaSource
                    ))
                    messages.append("\(failedTitle) needs attention. \(Self.severelyTruncatedRecoveryMessage)")
                    // The clock time belongs in the worse case too. Without this the startup alert
                    // named where the audio stops only for the MILD truncation.
                    if let recoveryWarning { messages.append(recoveryWarning) }
                    continue
                }
                store.upsert(MeetingRecord(
                    id: orphan.id,
                    title: title,
                    createdAt: orphan.createdAt,
                    duration: duration,
                    recordingPath: store.relativeRecordingPath(for: recovered.recordingURL),
                    // F274 named the interruption here and said why: "Recovered after an
                    // interruption" is true and unhelpful — the user knows they closed the lid and
                    // wants the app to know it too. Its conclusion was "no new field for it", and
                    // F305 reverses that: `performTranscription` clears `errorMessage` on start and
                    // on success, so the reason died while the fact of the recovery survived. F273
                    // had ruled that out one commit earlier, for provenance, and the rule was not
                    // carried to the next fact that came along.
                    //
                    // The sleep sentence is therefore NOT appended here any more — it is generated
                    // from `recoveryInterruption` below, which also ends the duplication where the
                    // same thing was said twice on one screen until a transcription cleared one copy.
                    errorMessage: recovered.wasRebuiltFromRawTracks
                        ? "Recovered from source audio after an interruption. The raw microphone and system tracks were preserved; their exact start alignment was unavailable."
                        : "Recovered after an interruption. The original recording and source tracks were preserved.",
                    markers: recoveredMarkers,
                    tags: provenanceTags,
                    recoveryWarning: recoveryWarning,
                    // F273: the same fact structurally, because `performTranscription` clears
                    // `errorMessage` and used to take the provenance with it.
                    recoverySource: recovered.source.rawValue,
                    // F305: and the reason, for exactly the same reason.
                    recoveryInterruption: session?.interruptedBySleepAt == nil
                        ? nil
                        : RecoveryInterruption.systemSleep.rawValue,
                    source: mediaSource
                ))
                // `title` already begins with "Recovered Meeting", so do not prefix it again (F187).
                messages.append("\(title) was added back to meeting history.")
                if let recoveryWarning {
                    messages.append(recoveryWarning)
                }
            }
            // F894: once its meeting is indexed (each upsert above saves the index), a link import
            // made from its complete download loses the WAV ffmpeg never finished beside it. A folder
            // left for the next launch has no meeting, so it is left as it is.
            for id in settledLinkImports {
                if let meeting = store.meeting(id: id) { await removeUnfinishedExtraction(of: meeting) }
            }
            // F936: a `capture.lock` nobody holds in a folder whose meeting IS indexed — left by a
            // build that removed the file only on the capture's own Stop, or by a crash between the
            // index save and the removal — is removed, because the launch's empty-index check reads a
            // finished folder's lock file as "never indexed" and such a folder would hide a wipe of
            // the index beside it. Only a lock the kernel says is free; the live recording's, and
            // any other writer's, is left as it is. A folder still orphaned keeps its file (above).
            // And only for a meeting the index on disk lists at this moment (F990): another copy can
            // have replaced the index since this launch loaded it, and a meeting no longer in it
            // keeps its file, so its folder is adopted by the next launch rather than counted as a
            // meeting an index lost. An unreadable index heals nothing; the next launch asks again.
            // The index is parsed only when some folder has a lock file to heal (F990 round 2): the
            // parse is about 0.42 s of main-actor time on a 1,000-meeting library, and a lock file
            // left in an indexed folder is rare.
            let lockedFolders = store.meetings.filter { $0.id != activeMeetingID }.compactMap { meeting -> (UUID, URL)? in
                let folder = store.recordingURL(for: meeting).deletingLastPathComponent()
                return RecordingCaptureLock.lockFileExists(in: folder) ? (meeting.id, folder) : nil
            }
            if !lockedFolders.isEmpty {
                let savedIDs = store.meetingIDsInSavedIndex() ?? []
                for (id, folder) in lockedFolders where savedIDs.contains(id) {
                    RecordingCaptureLock.removeIfFree(in: folder)
                }
            }
            // F297: let go of every lock the probe took. The file goes too for a folder that is
            // now indexed — it no longer looks crashed, because it no longer is. A folder still
            // orphaned after the sweep keeps its file: it is the evidence that lets the NEXT
            // launch rebuild it under a rival lease, and a 0-byte file costs nothing to keep.
            for (directory, handle) in probeLocks {
                let indexed = orphans.contains { orphan in
                    orphan.directory == directory && store.meeting(id: orphan.id) != nil
                }
                handle.release(removingFile: indexed)
            }
        } catch {
            messages.append(
                "WhisperMeet could not finish scanning interrupted recordings. Existing recording folders were not changed. \(ErrorPresentation.readable(error))"
            )
        }
        recoverInterruptedTranscriptions()
        // Read-only integrity sweep over the whole library (including anything just recovered above):
        // flags missing/truncated/inconsistent audio without ever touching it (F83 wires the F66 core).
        messages.append(contentsOf: Self.integrityMessages(verifyLibraryIntegrity()))
        if let summary = Self.startupSummary(crashes: crashes, messages: messages) {
            // `report`, not a bare assignment (F257): this is the startup-recovery summary, and a
            // launch with no window — a login item, or a window closed before this ran — showed it
            // to nobody. It is the notice that tells a user their recording came back.
            report(summary)
        }
        // F295: deletions older than the grace window lose their text from the saved history. Last
        // (F907): it rewrites every retained generation on the main actor, so the recordings above
        // and the notice that says they came back no longer wait behind it. After the orphan sweep is
        // also the safer order: a deleted meeting the sweep re-adopted is live again, and the shred
        // then cancels its deletion rather than scrubbing it.
        store.processPendingShreds()
    }

    func installLocalWhisper() {
        // F510/F514: `recognitionRuntimeInstallBlockedReason` is this same guard (every condition
        // `installBlockedReason(for: .whisper)` lists, F823's dictation download among them), asked once — a second opinion or segment re-run may be running Whisper's own CLI right
        // now, and installing atop it can move or delete the venv a live process is using (F140's
        // guarantee, which `installQwenASR` already carried).
        guard recognitionRuntimeInstallBlockedReason == nil else { return }
        guard let scriptURL = installerScriptURL("setup-local-whisper") else {
            alertMessage = "The local Whisper installer is missing. Rebuild the app and try again."
            return
        }
        isInstallingRuntime = true
        installationMessage = "Installing FFmpeg and local Whisper…"
        let runtimeDirectory = LocalWhisperRuntime.managedDirectory()
        let job = InstallerJob(
            component: .whisper,
            scriptURL: scriptURL,
            arguments: [runtimeDirectory.path],
            logURL: runtimeDirectory.appendingPathComponent("install.log")
        )
        let run = runInstallerJob
        let wasInstalled = isRuntimeInstalled
        launchInstall(.whisper) { [self] in
            let outcome = await performInstall(.whisper, wasInstalled: wasInstalled, isInstalled: { $0.isRuntimeInstalled }) {
                try await run(job)
            }
            switch outcome {
            case .installed:
                installationMessage = "Local Whisper is ready. The selected model downloads once, when first used."
            case let .failed(error):
                installationMessage = error.statusMessage
                alertMessage = ErrorPresentation.readable(error)
            case let .cancelled(previousKept):
                installationMessage = Self.cancelledInstallMessage(previousKept: previousKept)
            }
            isInstallingRuntime = false
        }
    }

    func installQwenASR() {
        // F514: see `installLocalWhisper`'s identical guard — one property for both.
        guard recognitionRuntimeInstallBlockedReason == nil else { return }
        guard MeetingTranscriptionEngine.qwenBalanced.isSupportedOnCurrentMac else {
            alertMessage = "Qwen3-ASR requires an Apple-silicon Mac. Whisper remains available on Intel Macs."
            return
        }
        guard let scriptURL = installerScriptURL("setup-qwen-asr") else {
            alertMessage = "The Qwen3-ASR installer is missing. Rebuild the app and try again."
            return
        }
        isInstallingQwenRuntime = true
        qwenInstallationMessage = "Installing Qwen3-ASR and its timestamp model…"
        let runtimeDirectory = QwenASRRuntime.managedDirectory()
        let job = InstallerJob(
            component: .qwen,
            scriptURL: scriptURL,
            arguments: [runtimeDirectory.path],
            logURL: runtimeDirectory.deletingLastPathComponent().appendingPathComponent("qwen-install.log")
        )
        let run = runInstallerJob
        let wasInstalled = isQwenInstalled
        launchInstall(.qwen) { [self] in
            let outcome = await performInstall(.qwen, wasInstalled: wasInstalled, isInstalled: { $0.isQwenInstalled }) {
                try await run(job)
            }
            switch outcome {
            case .installed:
                qwenInstallationMessage = "Qwen3-ASR is ready for local transcription."
            case let .failed(error):
                qwenInstallationMessage = error.statusMessage
                alertMessage = ErrorPresentation.readable(error)
            case let .cancelled(previousKept):
                qwenInstallationMessage = Self.cancelledInstallMessage(previousKept: previousKept)
            }
            isInstallingQwenRuntime = false
        }
    }

    /// Installs the on-device summarization model, choosing 8B vs 4B by physical RAM (F164). Mirrors
    /// `installQwenASR`: resolve the bundled installer, run it off-actor exporting the chosen model
    /// repository, then refresh and report. The previous model is preserved on failure.
    func installSummarizer() {
        // F567: the same check the Settings button is disabled on — the button used to ignore a
        // running second opinion, which this guard has always refused, so pressing it did nothing.
        guard canInstall(.summarizer) else { return }
        guard SummarizerRuntime.isSupportedOnCurrentMac else {
            alertMessage = "Local summaries require an Apple-silicon Mac. Use Claude summaries on Intel Macs."
            return
        }
        guard let scriptURL = installerScriptURL("setup-local-summarizer") else {
            alertMessage = "The local-summarizer installer is missing. Rebuild the app and try again."
            return
        }
        let repository = SummarizerRuntime.recommendedRepository()
        isInstallingSummarizer = true
        summarizerInstallationMessage = "Installing the local summarization model…"
        let runtimeDirectory = SummarizerRuntime.managedDirectory()
        var environment = ProcessInfo.processInfo.environment
        environment["SUMMARIZER_REPOSITORY"] = repository
        let job = InstallerJob(
            component: .summarizer,
            scriptURL: scriptURL,
            arguments: [runtimeDirectory.path],
            environment: environment,
            logURL: runtimeDirectory.deletingLastPathComponent().appendingPathComponent("summarizer-install.log")
        )
        let run = runInstallerJob
        let wasInstalled = isSummarizerInstalled
        launchInstall(.summarizer) { [self] in
            let outcome = await performInstall(.summarizer, wasInstalled: wasInstalled, isInstalled: { $0.isSummarizerInstalled }) {
                try await run(job)
            }
            switch outcome {
            case .installed:
                summarizerInstallationMessage = "Local summaries are ready — private and offline."
            case let .failed(error):
                summarizerInstallationMessage = error.statusMessage
                alertMessage = ErrorPresentation.readable(error)
            case let .cancelled(previousKept):
                summarizerInstallationMessage = Self.cancelledInstallMessage(previousKept: previousKept)
            }
            isInstallingSummarizer = false
        }
    }

    /// Installs the pinned speaker-analysis runtime (F219). Mirrors `installQwenASR`: the same
    /// compound busy guard, the same architecture gate, the same bundled-script resolution, and the
    /// installer run off the main actor.
    ///
    /// The part that is not cosmetic is the verification. Success is decided by **re-probing the
    /// filesystem** afterwards (`refreshRuntime()` → `isDiarizationInstalled`), never by the
    /// installer's exit status: this script downloads, hash-verifies and atomically swaps, and any of
    /// those steps can leave the previous runtime in place while the shell still exits 0. Believing
    /// the exit code would leave the app announcing a model that is not there, and the first thing a
    /// user would see is analysis failing on a meeting instead of an honest install failure here.
    ///
    /// The guard also refuses while an analysis is running: the installer swaps the very binary that
    /// run is executing.
    func installSpeakerDiarization() {
        // F567: the one check its Settings button shares. It includes a running analysis (never
        // swap the runtime under one), which the button already covered through
        // `isRunningAuxiliaryEngine`; what the button missed was a summarizer or search-model
        // install, which this guard refuses through `isInstallingAnyRuntime`.
        guard canInstall(.diarization) else { return }
        guard Self.diarizationIsSupportedOnCurrentMac else {
            alertMessage = "Speaker analysis requires an Apple-silicon Mac. Everything else in WhisperMeet is unchanged on Intel Macs."
            return
        }
        guard let scriptURL = Bundle.main.url(
            forResource: "setup-speaker-diarization",
            withExtension: "sh"
        ) ?? Self.developmentScriptURL("setup-speaker-diarization.sh") else {
            alertMessage = "The speaker-analysis installer is missing. Rebuild the app and try again."
            return
        }
        let runtimeDirectory = diarizationRuntimeDirectory
        let install = runDiarizationInstaller
        let wasInstalled = isDiarizationInstalled
        isInstallingDiarizationRuntime = true
        diarizationInstallationMessage = "Installing the speaker-analysis model…"
        launchInstall(.diarization) { [self] in
            // Exit status is not evidence: `performInstall` asks the filesystem.
            let outcome = await performInstall(.diarization, wasInstalled: wasInstalled, isInstalled: { $0.isDiarizationInstalled }) {
                try await install(scriptURL, runtimeDirectory)
            }
            switch outcome {
            case .installed:
                diarizationInstallationMessage = "Speaker analysis is ready — it runs entirely on this Mac."
            case let .failed(error):
                diarizationInstallationMessage = error.statusMessage
                alertMessage = ErrorPresentation.readable(error)
            case let .cancelled(previousKept):
                diarizationInstallationMessage = Self.cancelledInstallMessage(previousKept: previousKept)
            }
            isInstallingDiarizationRuntime = false
        }
    }

    /// The pinned runtime asset is `osx-arm64`, so speaker analysis is Apple-silicon only — the same
    /// constraint Qwen3-ASR and on-device summaries already carry (F219). Kept here rather than on
    /// `DiarizationRuntime` so this task touches only the files it owns.
    static var diarizationIsSupportedOnCurrentMac: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    func startRecording() async {
        guard recordingState == .idle, !isImporting, !isMicrophoneBusy else { return }
        // F543: the refusals this function words go through `report`, not onto `alertMessage` alone.
        // The menu bar's Start Recording has no window behind it, and a refusal set only on the
        // window's alert reached nobody there — so a refused Start looked exactly like one that
        // worked. (The restore guard's message is `libraryIsNotBeingRestored`'s, shared with other
        // actions, and is left as it is.)
        guard !isInstallingRecognitionRuntime else {
            report("Wait for the local recognition model installation to finish before recording.")
            return
        }
        guard !isDictationActive() else {
            report("Finish Quick Dictation before recording a meeting — they can't share the microphone at the same time.")
            return
        }
        // Must precede every side effect below, including the recording folder: while the library is
        // read-only the `store.upsert` in `stopRecording` is refused, so the meeting would be captured
        // to disk and then never indexed — and `orphanedRecordings()` reports nothing while degraded,
        // so the user would lose a whole meeting with no error shown (F187).
        guard !store.isDegraded else {
            report(ReadOnlyLibraryNotice.recordingRefused)
            return
        }
        // F506: the same hole as the read-only one above — `stopRecording`'s `upsert` would be
        // refused while a restore runs — and the restore would overwrite the index regardless.
        guard libraryIsNotBeingRestored("Recording") else { return }
        refreshRecordingPreflight()
        if recordingPreflight.microphoneAccess == .unavailable {
            report("Recording cannot start because no microphone is connected or available. Connect an input device and choose Check Again.")
            return
        }
        // F744: the floor the live low-storage warning holds a recording to (F597), not a literal of
        // this gate's own. Two copies of one number drift, and then a recording starts in a band it
        // is warned about at once, or runs below what this gate calls at risk with nothing said.
        if let available = recordingPreflight.availableStorageBytes,
           available < RecordingHealthMonitor.lowStorageFloorBytes {
            report("Recording cannot start because this Mac has less than \(RecordingHealthMonitor.lowStorageFloorBytes / 1_000_000) MB available. Free some storage so the meeting audio is not put at risk.")
            return
        }
        recordingState = .starting
        recordingHealth = nil
        riskAnnouncer = RecordingRiskAnnouncer()
        recordingMeter.reset()
        pendingMarkers = []
        let id = UUID()
        activeMeetingID = id
        captureRestartNotice = nil
        nextCaptureRestartAttemptAt = nil
        failedCaptureRestartAttempts = 0
        let directory = store.recordingDirectoryURL(for: id)
        do {
            _ = try store.recordingDirectory(for: id)
            // F297: claim the folder before a single sample is written to it, so there is no
            // window in which it exists, looks interrupted, and nobody vouches for it.
            captureLock = RecordingCaptureLock.acquire(in: directory)
            try await recorder.start(in: directory) { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeMeetingID == id,
                          case .recording = self.recordingState else {
                        return
                    }
                    self.recordingHealth = snapshot
                    // F294/F528: said once per problem, wherever the user is looking.
                    self.announceRecordingRisk(from: snapshot)
                    // F275: this 1 Hz tick is the only trigger that catches the case with no power
                    // event — a docked lid close, where the display-bound stream dies and the Mac
                    // never sleeps. Before this the banner appeared here and nothing else happened.
                    // F363: `captureDidDie`, not `hasStreamError`. A buffer that failed to convert
                    // or write also sets an error, and restarting a stream that is still delivering
                    // costs real audio and pads the timeline with silence that never happened. A
                    // write failure now falls through to `noteCaptureAlive()`, which is correct —
                    // the capture IS alive — and is why the anchor no longer freezes under one.
                    // Surfacing that failure to the user is F368; it is not surfaced today either.
                    if self.recorder.captureDidDie {
                        await self.handleCaptureInterruption(trigger: .streamFailed)
                    } else if !self.isRestartingCapture {
                        // F292: the engine clears the death before the new stream starts, so a tick
                        // mid-restart would otherwise stamp "alive" on a capture that may yet fail
                        // — and the retry would then measure its gap from that false moment.
                        self.noteCaptureAlive()
                    }
                }
            } onLevels: { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeMeetingID == id,
                          case .recording = self.recordingState else {
                        return
                    }
                    self.recordingMeter.update(snapshot)
                }
            }
            let startedAt = Date()
            recordingState = .recording(startedAt: startedAt)
            // F292: the capture is alive from its first moment. Left nil until the first 1 Hz tick,
            // a capture that died in that second measured every gap as 0 — so the padding cap never
            // ended it, and a late success padded nothing and spliced the timeline.
            captureLastAliveAt = startedAt
            // F258: put the session's metadata on disk alongside the audio, from the first moment of
            // capture. Everything the user enters during a recording used to exist only in RAM, so
            // any end the app did not control returned the audio and lost the meeting.
            persistRecordingSession(id: id, startedAt: startedAt)
            // F253: watch for sleep only while a capture is actually live.
            observeSystemSleep()
            refreshRecordingPreflight()
        } catch {
            recordingState = .idle
            activeMeetingID = nil
            recordingHealth = nil
            recordingMeter.reset()
            refreshRecordingPreflight()
            // The lock file first, or `removeIfEmpty` would find the folder non-empty (F297).
            releaseCaptureLock(removingFile: true)
            _ = try? InterruptedRecordingRecovery.removeIfEmpty(in: directory)
            report(ErrorPresentation.readable(error))
        }
    }

    /// - Parameter transcribe: whether a saved meeting's transcription starts now. `false` only for
    ///   Stop & Quit (F673): the process is about to end, so a job started here would be killed
    ///   mid-run and the meeting reopen as "Local transcription was interrupted". It is saved
    ///   `.recorded` instead, ready to transcribe at the next launch. A quit that is waiting for
    ///   this stop by the time it saves has the same effect (F812).
    func stopRecording(title: String, transcribe: Bool = true) async -> UUID? {
        guard let id = activeMeetingID else { return nil }
        // F292: one stop at a time, and never mid-start — `start()` is still building the stream and
        // its writers, and a stop then would finalize under it. Stop is pressed again once live.
        guard !isStopInFlight else { return nil }
        if case .starting = recordingState {
            // Silent until F344: `SCShareableContent.current` can take seconds, and ⌘R or the
            // menu-bar Stop in that window looked like a key that did nothing.
            report("The recording is still starting. Try Stop again in a moment.")
            return nil
        }
        stopInFlightMeetingID = id
        defer { stopInFlightMeetingID = nil }
        // The menu-bar Stop and ⌘R pass "" — the windowless paths — which threw away a title typed
        // during the recording (found by the F292 review). An empty title means "the one typed".
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? recordingTitle : title
        // F1049: the meeting is dated, and named when untitled, by when it began, read before `.stopping`
        // replaces the phase that holds it. A stop the Mac's sleep or a lost capture began is already
        // `.stopping`, and the session sidecar written at Start says when instead (whole seconds).
        let startedAt: Date
        if case let .recording(at) = recordingState {
            startedAt = at
        } else {
            startedAt = RecordingSessionSidecar.read(in: store.recordingDirectoryURL(for: id))?.startedAt ?? Date()
        }
        // F253: the capture is ending, so stop watching for sleep. Dropped here rather than in each
        // exit branch, because every path out of this function ends the recording.
        stopObservingSystemSleep()
        recordingState = .stopping
        // F477: a cancel-confirmation raised from a pane other than "New Meeting" (or from the menu
        // bar) and never acted on must not survive past the recording it was about — otherwise it
        // reappears against whatever recording comes next. Every path out of `.recording`/
        // `.starting` goes through here or `cancelRecording()`.
        isConfirmingCancellation = false
        // F292: `.stopping` first, so no new restart starts; then let one already running finish
        // — or cancel it if it will not (F365).
        await settleCaptureRestartBeforeTeardown()
        let directory = store.recordingDirectoryURL(for: id)
        do {
            // F929: the finalize's writes (the mix, chunk by chunk) are what a waiting quit reads
            // as progress, so a long save is never mistaken for a stuck one.
            let artifact = try await WriteProgress.$current.withValue(finalizeWriteProgress) {
                try await recorder.stop()
            }
            // F753: what `source-tracks.json` says beyond the frame counts, kept in the session
            // sidecar before the meeting is indexed, so the launch can write the manifest if `stop()`'s
            // own best-effort write failed (F502) without inventing alignment (F754).
            if let alignment = artifact.capturedAlignment {
                updateRecordingSession { $0.capturedAlignment = alignment }
            }
            let fallbackTitle = "Meeting \(startedAt.formatted(date: .abbreviated, time: .shortened))"
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let meeting = MeetingRecord(
                id: id,
                title: cleanTitle.isEmpty ? fallbackTitle : cleanTitle,
                createdAt: startedAt,
                duration: artifact.duration,
                recordingPath: store.relativeRecordingPath(for: artifact.mixedRecordingURL),
                markers: pendingMarkers.isEmpty ? nil : pendingMarkers,
                healthReport: artifact.healthReport,
                // F292: the same field startup recovery uses for a sleep, so the meeting page and
                // notes.md say why this recording is short whichever way it was saved.
                recoveryInterruption: isStoppingForSleep ? RecoveryInterruption.systemSleep.rawValue : nil,
                // F786: made now, so the zone the Mac is in now is the one it was held in.
                createdTimeZone: currentTimeZone().identifier
            )
            // A result, not an edit (F662): saved even while a conflict banner is up, which used to
            // leave the meeting out of the list with its audio on disk and nothing said.
            store.upsert(meeting, as: .result)
            // F477: cleared here, once the meeting has been upserted with it — not by the view,
            // which only ever ran after the in-window Stop button or an import. The menu-bar Stop,
            // the ⌘R toggle, the sleep-triggered stop and the capture-loss finalize all reach this
            // same success path and previously left the field set, so the NEXT recording silently
            // started with the PREVIOUS meeting's title.
            recordingTitle = ""
            pendingMarkers = []
            recordingState = .idle
            activeMeetingID = nil
            recordingHealth = nil
            recordingMeter.reset()
            refreshRecordingPreflight()
            // Indexed, so the folder no longer needs vouching for (F297) — unless the save lost
            // twice and the banner is holding the meeting out of the list (F667): then the file
            // stays, as the failed-finalize path below keeps it, so a quit before the answer leaves
            // a folder the next launch can tell from a wiped meeting's (F936).
            releaseCaptureLock(removingFile: store.meeting(id: id) != nil)

            refreshRuntime()
            let engineInstalled = isSelectedEngineInstalled
            // F812: when a quit is waiting for this stop (F672), the process ends as soon as this
            // returns. A job started here would be cut off and the meeting reopen "Local
            // transcription was interrupted", so it is saved `.recorded` instead, exactly as Stop &
            // Quit's own stop does (F673). Read here, at the decision, because the quit can arrive
            // at any point while this stop is saving.
            let transcribe = transcribe && !isQuitWaitingForStop
            if engineInstalled, transcribe {
                beginTranscription(id: id)
            }
            // F470: what the queue actually holds, not whether an engine is installed — a meeting
            // queued behind a second opinion is not being transcribed yet.
            let start = transcriptionStart(for: id)
            // F292: saved normally, but the audio ends before the recording did. Said once — not
            // when the policy's own finalize already said it — and in the same alert as the
            // missing-engine message, so neither replaces the other.
            if artifact.captureStoppedEarly, !isFinalizingAfterCaptureLoss {
                var message = Self.captureStoppedEarlyMessage(audioDuration: artifact.duration, start: start)
                if !engineInstalled, transcribe, let unavailable = transcriptionUnavailableMessage { message += " " + unavailable }
                report(message)
            } else if !engineInstalled, transcribe {
                // F262: name the engine that is installed instead of telling a user who just
                // installed one to install one.
                alertMessage = transcriptionUnavailableMessage
            }
            return id
        } catch let recordingError {
            activeMeetingID = nil
            recordingHealth = nil
            recordingMeter.reset()
            // F928: still `.stopping` while the meeting is rebuilt from its tracks, and `.idle` only
            // on the way out, as the success path does once it has saved. The rebuild reads
            // `pendingMarkers` and clears `recordingTitle` after it has run, so an `.idle` here let a
            // recording start during it (Start, the menu bar and ⌘R all read `canStartRecording`),
            // lend the old meeting its markers and lose its own title; and it showed the title field
            // and freed every other gate that waits for a recording to finish. "Finishing…" is what
            // the record screen and the menu bar then say, which is the truth.
            defer {
                recordingState = .idle
                refreshRecordingPreflight()
            }
            // F297: the lock is released on every exit below. The FILE is kept unless this
            // instance indexes the folder itself: a folder left for a later launch keeps the
            // evidence that its writer is gone, which is what lets that launch rebuild it even
            // while another copy of the app is open.
            defer { releaseCaptureLock(removingFile: store.meeting(id: id) != nil) }
            do {
                // Through the same seam the orphan sweep uses. It was calling the type directly,
                // which is why this branch — the one that runs when the user's own stop fails —
                // had no way to be tested at all.
                let recover = recoverInterruptedRecording
                // F929: bound inside the detached task, which inherits no task-locals, so the
                // rebuild's writes count as this stop's progress for a waiting quit.
                let progress = finalizeWriteProgress
                let recovered = try await Task.detached(priority: .userInitiated) {
                    try WriteProgress.$current.withValue(progress) { try recover(directory) }
                }.value
                if let recovered {
                    // F256 applies here too. This is the second, deliberately ungated `recover`
                    // call site — this instance rebuilding its OWN folder after its own
                    // finalization failed — and a bad block truncates it exactly the same way. The
                    // user's typed title is kept either way: they chose it and will recognise the
                    // meeting by it; only an untitled severe truncation gets the synthesized name.
                    let severe = recovered.isSeverelyTruncated
                    let fallbackTitle = severe
                        ? "Partly Recovered Meeting \(startedAt.formatted(date: .abbreviated, time: .shortened))"
                        : "Recovered Meeting \(startedAt.formatted(date: .abbreviated, time: .shortened))"
                    let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let recoveredMarkers = pendingMarkers.isEmpty ? nil : pendingMarkers
                    pendingMarkers = []
                    let recoveryWarning = Self.recoveryWarning(for: recovered)
                    store.upsert(MeetingRecord(
                        id: id,
                        title: cleanTitle.isEmpty ? fallbackTitle : cleanTitle,
                        createdAt: startedAt,
                        duration: recovered.duration,
                        recordingPath: store.relativeRecordingPath(for: recovered.recordingURL),
                        status: severe ? .failed : .recorded,
                        errorMessage: severe
                            ? Self.severelyTruncatedRecoveryMessage
                            : "The recording was recovered after a finishing error. The source files remain on this Mac, and transcription can be tried again.",
                        markers: recoveredMarkers,
                        recoveryWarning: recoveryWarning,
                        recoverySource: recovered.source.rawValue,
                        recoveryInterruption: isStoppingForSleep ? RecoveryInterruption.systemSleep.rawValue : nil,
                        createdTimeZone: currentTimeZone().identifier   // F786: this Stop, so now
                    ), as: .result)
                    // F477: this recovery path also upserts a meeting using `title`, so it must
                    // also clear the field the fallback read from — see the success path above.
                    recordingTitle = ""
                    var alert = severe
                        ? "The meeting could not finish normally, and most of its audio could not be rebuilt. \(Self.severelyTruncatedRecoveryMessage)"
                        : "The meeting could not finish normally, but its recording was recovered and added to history."
                    if let recoveryWarning { alert += " \(recoveryWarning)" }
                    // F294: through `report` — a recording that could not finish normally is the
                    // app's most serious message, and it reaches a user whose window is closed
                    // only through this channel. The stop that produced it is often itself
                    // triggered by sleep or a dead display, so "the user is right there" does not
                    // hold for any of these three.
                    report(alert + " \(ErrorPresentation.readable(recordingError))")
                    return id
                }
            } catch {
                // F969: the title goes with the recording it was typed for, on this exit as on the
                // saving ones (F477). The folder's sidecar holds it for the launch that rebuilds the
                // folder; kept here, it named the next meeting, unseen when Start came from the menu bar.
                recordingTitle = ""
                report("The recording could not be finalized automatically. Its folder was preserved at \(directory.path). Finishing error: \(ErrorPresentation.readable(recordingError)) Recovery error: \(ErrorPresentation.readable(error))")
                return nil
            }
            recordingTitle = ""
            report("No usable audio could be rebuilt, but the recording folder was left untouched at \(directory.path). \(ErrorPresentation.readable(recordingError))")
            return nil
        }
    }

    /// Whether a stop already owns the recording, so that a quit waits for it instead of asking or
    /// terminating (F672, F808): the phase is `.stopping` (a Stop, a sleep's or a lost capture's
    /// finalize, or a Cancel discarding it), or a `stopRecording` call has not returned yet. The
    /// second half was F808's: a stop whose finalize failed went `.idle` and only then rebuilt the
    /// meeting from its tracks. Since F928 that rebuild stays `.stopping` until it returns, so the
    /// second half no longer has a window of its own; it stays so that a stop still running can
    /// never read as over. The quit's input (`AppLifecycle.isRecordingFinishing`, wired in
    /// `wireQuitDuringRecording`) and `stopRecordingBeforeQuit`'s wait both read this, so they
    /// cannot disagree about when a stop is over; before F808 only the wait knew about the rebuild.
    var isRecordingFinishing: Bool { recordingState == .stopping || isStopInFlight }

    /// Ends the recording before a quit: stops it for Stop & Quit (F529), or waits for a stop that
    /// already owns it (F672, F808). Returns whether the app may quit now: `true` once the meeting is
    /// saved, or when the recording had already ended by the time this ran; `false` when the stop
    /// could not save it, so the quit is cancelled and the failure `stopRecording` reported stays on
    /// screen instead of vanishing with the process. The folder is kept either way, so a later quit
    /// loses nothing a launch cannot rebuild. Also `true` once the stop has completed no write for
    /// `quitWaitStallBound` (F929): the app quits and leaves the folder for the next launch to rebuild.
    func stopRecordingBeforeQuit() async -> Bool {
        switch recordingState {
        case .idle where !isRecordingFinishing:
            return true
        case .recording:
            // "" is the windowless stop — the title typed on the record screen is used (F298). No
            // transcription: the app is about to quit under it (F673). Started rather than awaited
            // (F929), so that the quit's bound covers this stop exactly as it covers one already
            // under way: the stop goes on saving, and the wait below answers for it. Saved (or
            // rebuilt) means indexed, and a stop that could not save leaves its folder unindexed,
            // which is what `stopRecording`'s own `nil` meant here before.
            let id = activeMeetingID
            Task { _ = await stopRecording(title: "", transcribe: false) }
            return await waitForStopBeforeQuit(meeting: id)
        case .idle, .stopping:
            // F672: a stop already owns the capture — the user's Stop, or a sleep's or a lost
            // capture's finalize, including one that began while the question was on screen.
            // F808: that includes a stop whose finalize failed and that is rebuilding the meeting
            // from its tracks (`.stopping` since F928; `.idle` with the stop in flight before it).
            // Starting a second would be refused (`isStopInFlight`), and quitting under it kills the
            // save midway, so wait for it to finish. Polled: that stop is someone else's call and
            // leaves no handle to await. The meeting is the stop's own record of it, since a failed
            // stop has already cleared `activeMeetingID`; a Cancel's, or a sleep stop's before it
            // calls in, is still active. The wait also holds while anything has begun since (not
            // `.idle`), as F672's did.
            return await waitForStopBeforeQuit(meeting: stopInFlightMeetingID ?? activeMeetingID)
        case .starting:
            // Not reached through `AppLifecycle.shouldTerminate`, which terminates at once during a
            // start (nothing captured yet); kept correct for any other caller.
            report("The recording is still starting. Quit again in a moment.")
            return false
        }
    }

    /// How long a quit waits for a saving stop that has completed no write before it lets the app
    /// quit anyway (F929).
    ///
    /// F809 bounded `stopCapture()`, but a stop still waits without limit on the disk work after it:
    /// the capture queue's flush, the finish of the tracks (`F_FULLFSYNC`), the mix, a failed stop's
    /// rebuild, a Cancel's removal of the folder. On a volume that stops answering, any of these held
    /// every quit until Force Quit. Quitting at the bound is the deferred branch, and leaves things
    /// as Force Quit would have: the stop's folder is still unindexed and its tracks are on disk, so
    /// the next launch rebuilds the meeting (F297, F808). Nothing captured is discarded. A Cancel
    /// stuck the same way can leave its folder behind for that launch too, which keeps a recording
    /// the user meant to discard rather than losing one they meant to keep.
    ///
    /// A bound on the quiet, not on the whole wait. A save legitimately takes as long as its mix,
    /// which grows with the recording: one hour measured 53 s in a debug build on a developer Mac,
    /// completing writes all the way through. A volume that has stopped answering completes none, so
    /// every write the finalize or the rebuild completes (`finalizeWriteProgress`) starts the quiet
    /// period over, and a long save is never cut short however long it runs.
    ///
    /// Not a new figure. The longest a healthy stop goes without a counted write is the two waits it
    /// already bounds, back to back, each `AudioCaptureEngine.captureSettleBound`: an in-flight
    /// restart's settle (F292, F365), then `stopCapture()` itself (F809). The third covers the other
    /// quiet steps: before the mix's first write the flush and the finish of the tracks with their
    /// `F_FULLFSYNC`, and after its last the manifest. Those took 0.4 s together for an hour of
    /// tracks written 4.4 s before the stop (the same measurement's 53.5 s stop less its 53.2 s mix).
    /// It gets the same constant again, whose meaning is how long Stop waits for work it does not
    /// control before it goes on without it.
    ///
    /// Counted in time the Mac is awake (`quitWaitClock`), so a lid closed mid-save is not quiet.
    nonisolated static let quitWaitStallBound: Duration = AudioCaptureEngine.captureSettleBound * 3

    /// Waits for the stop that owns the recording to finish, then says whether the app may quit
    /// (F672, F808, F812, F929). Polled: that stop is someone else's call and leaves no handle to
    /// await. `id` is the stop's meeting.
    private func waitForStopBeforeQuit(meeting id: UUID?) async -> Bool {
        // F812: that stop saves the meeting ready to transcribe rather than starting a job this
        // quit would cut off. Cleared when the wait ends, whatever it decides, so a quit that is
        // cancelled leaves the next stop transcribing as usual.
        isQuitWaitingForStop = true
        defer { isQuitWaitingForStop = false }
        // F929: the quit's own bound, on how long the save has gone without completing a write.
        // Read from memory between polls, and answered without touching the disk, so a volume that
        // never answers cannot hold the answer too.
        let now = quitWaitClock
        var stall = ProgressStallWatch(bound: Self.quitWaitStallBound, ticks: finalizeWriteProgress.ticks, now: now())
        while isRecordingFinishing || recordingState != .idle {
            if stall.hasStalled(ticks: finalizeWriteProgress.ticks, now: now()) { return true }
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { return false }
        }
        guard let id else { return true }
        // Quit when nothing is left unsaved: the meeting is indexed, or its folder is gone (a
        // cancel). A folder left unindexed is a failed stop, whose report must stay on screen.
        return store.meeting(id: id) != nil
            || !FileManager.default.fileExists(atPath: store.recordingDirectoryURL(for: id).path)
    }

    /// The quit wait's clock: the suspending clock, which stops while the Mac sleeps, or a test's
    /// (F929). Not `ContinuousClock`, which counts the sleep: a Stop & Quit whose lid closed mid-mix
    /// then woke to a quiet period already past the bound, and could quit under a save about to
    /// resume.
    private var quitWaitClock: @Sendable () -> SuspendingClock.Instant {
        #if DEBUG
        if let quitWaitClocksForTesting { return quitWaitClocksForTesting.suspending }
        #endif
        return { SuspendingClock.now }
    }

    /// What a user is told when Stop saved a capture that had died and never came back (F292).
    nonisolated static func captureStoppedEarlyMessage(audioDuration: TimeInterval, start: TranscriptionStart) -> String {
        let tail: String
        switch start {
        case .running: tail = " and is being transcribed."
        case .queued: tail = ", and it will be transcribed when the work ahead of it finishes."
        case .notStarted: tail = "."
        }
        return "The audio capture stopped \(CaptureRestartPolicy.durationPhrase(audioDuration)) into this " +
            "recording and could not be restarted, so the saved audio ends there. Everything captured " +
            "before that was kept" + tail
    }

    /// Where a meeting's transcription stands right after it was requested (F470).
    enum TranscriptionStart: Equatable {
        case running, queued, notStarted
    }

    func transcriptionStart(for id: UUID) -> TranscriptionStart {
        if transcription.activeID == id { return .running }
        if transcription.isPending(id) { return .queued }
        return .notStarted
    }

    /// Lets go of the live capture's folder lock (F297). Idempotent; a nil lock is a no-op.
    private func releaseCaptureLock(removingFile: Bool) {
        captureLock?.release(removingFile: removingFile)
        captureLock = nil
    }

    /// Presents the discard-recording confirmation. Owned by the model so both the in-window button and
    /// the ⌘ Cancel command route through the SAME confirmation, and never prompt when nothing is being
    /// recorded (F139).
    @Published var isConfirmingCancellation = false
    /// Cancel is only valid while capturing or starting — NOT during finalization (`.stopping`), where a
    /// cancel would race the Stop, nor when idle (F139).
    var canCancelRecording: Bool {
        switch recordingState {
        case .recording, .starting: return true
        case .stopping, .idle: return false
        }
    }
    func requestCancelConfirmation() {
        guard canCancelRecording else { return }
        isConfirmingCancellation = true
    }

    func cancelRecording() async {
        // A cancel that arrives during finalization (`.stopping`) or when idle must be a no-op so it
        // can't race/corrupt a simultaneous Stop (F139).
        guard canCancelRecording else { return }
        // F292: out of `.recording` first, so no health tick starts a restart while the engine is
        // being cancelled; then let a restart already running finish — or cancel it (F365).
        recordingState = .stopping
        // F477: the menu bar's own two-step "Cancel Recording… ▸ Discard Recording" submenu calls
        // this directly, bypassing `isConfirmingCancellation`/the dialog entirely — so a flag left
        // over from a DIFFERENT, unacted-on confirmation (raised from some other pane) would
        // otherwise survive this cancel and reappear against whatever recording starts next.
        isConfirmingCancellation = false
        await settleCaptureRestartBeforeTeardown()
        stopObservingSystemSleep()   // F253
        // Before the engine removes the folder, so nothing is held on a directory being deleted
        // (F297).
        releaseCaptureLock(removingFile: true)
        await recorder.cancel()
        recordingState = .idle
        activeMeetingID = nil
        recordingHealth = nil
        recordingMeter.reset()
        pendingMarkers = []
        refreshRecordingPreflight()
    }

    // MARK: - Recording markers

    /// Drops a marker at the current point in the live recording. No-op unless recording. The audio
    /// is never touched — this only records an offset. See `docs/RECORDING_MARKERS.md`.
    func addLiveMarker(label: String? = nil) {
        guard case let .recording(startedAt) = recordingState else { return }
        let offset = max(0, Date().timeIntervalSince(startedAt))
        pendingMarkers = RecordingMarkers.inserting(
            RecordingMarker(offset: offset, label: label),
            into: pendingMarkers
        )
        // F258: persist on every drop rather than at stop. A marker's offset is the one piece of
        // recording metadata that cannot be reconstructed afterwards — a title can be retyped in
        // seconds, a flagged moment in ninety minutes of audio cannot be found again.
        if let id = activeMeetingID {
            persistRecordingSession(id: id, startedAt: startedAt)
        }
    }

    /// The `willSleep` subscription, held only for the lifetime of a capture (F253).
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var displayObserver: NSObjectProtocol?
    /// When the Mac began sleeping, so a wake can measure the gap it has to pad (F275).
    private var sleepBeganAt: Date?

    /// Subscribes to `NSWorkspace.willSleepNotification` for the duration of a recording (F253).
    ///
    /// On `AppModel` rather than a view, deliberately: every other lifecycle hook in this app hangs
    /// off `ContentView` inside the `WindowGroup` (F257), which means a menu-bar-only session gets
    /// none of them. `AppModel` is the app's own `@StateObject`, so a recording started from the
    /// menu bar with no window open is still covered. That also makes F253 independent of F257
    /// rather than blocked behind it.
    ///
    /// `queue: .main` with `assumeIsolated` rather than a `Task`: the handler has to run *inside*
    /// the notification, because the few seconds macOS grants are the entire budget. Hopping to a
    /// Task would return immediately and let the machine suspend before the note was written.
    private func observeSystemSleep() {
        guard sleepObserver == nil else { return }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleepBeganAt = Date()
                self?.handleSystemWillSleep()
            }
        }
        // F275's other two triggers. Both can fire without the stream being dead, and the policy
        // says so — a display change that left the capture alive, or a wake after a sleep the
        // recording was already finalized through, is a no-op.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // The gap is the sleep itself, which only this handler knows: no audio existed for
                // anyone during it, so it is exactly the span to pad.
                let slept = self.sleepBeganAt.map { Date().timeIntervalSince($0) }
                self.sleepBeganAt = nil
                Task { await self.handleCaptureInterruption(trigger: .didWake, gap: slept) }
            }
        }
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.handleCaptureInterruption(trigger: .displayReconfigured) }
            }
        }
    }

    /// Drops the subscriptions once the recording is over, so an idle app is not woken by them.
    private func stopObservingSystemSleep() {
        let center = NSWorkspace.shared.notificationCenter
        if let sleepObserver { center.removeObserver(sleepObserver) }
        if let wakeObserver { center.removeObserver(wakeObserver) }
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        sleepObserver = nil
        wakeObserver = nil
        displayObserver = nil
        sleepBeganAt = nil
        captureLastAliveAt = nil
        nextCaptureRestartAttemptAt = nil
        failedCaptureRestartAttempts = 0
        // F292: except the "keeps trying" line, which describes a recording that is still live.
        if captureRestartNoticeIsRetrying {
            captureRestartNotice = nil
            captureRestartNoticeIsRetrying = false
        }
        // `captureRestartNotice` deliberately survives this. Its entire job is to explain a stop the
        // user did not ask for, and this teardown runs *as part of* that stop — clearing it here
        // meant the explanation was written and erased in the same breath, so the recording just
        // ended for no stated reason. Caught by a red test. It is cleared when the next recording
        // starts instead.
    }

    /// Reacts to the Mac being about to sleep during a capture (F253).
    ///
    /// Internal so `SleepInterruptionWiringTests` can drive it without a real power event.
    ///
    /// Two steps, in this order, because only the first is guaranteed. macOS posts `willSleep` and
    /// waits a few seconds; finalizing a 63-minute recording means mixing ~1.4 GB, which will not
    /// fit in that window. So the sidecar note — a few hundred atomic bytes — lands first and always,
    /// and the stop is attempted after it as best-effort.
    ///
    /// If the stop is cut off mid-mix it degrades safely rather than corrupting: `FloatTrackMixer`
    /// writes the WAV header **last**, so a truncated `meeting.wav` fails `wavDuration`'s magic and
    /// size checks, `finalizedRecording(in:)` returns nil, and startup recovery rebuilds from the
    /// raw tracks as it would have anyway — now with the note explaining why.
    func handleSystemWillSleep(now: Date = Date()) {
        guard RecordingSleepPolicy.action(for: recordingState.policyState, on: .willSleep)
                == .finalize,
              let id = activeMeetingID,
              case let .recording(startedAt) = recordingState else {
            return
        }
        noteSleepInterruption(id: id, startedAt: startedAt, at: now)
        // F292: say why it stopped, now — before the Mac sleeps, and to a user with no window.
        // The rerun on 2026-09-19 stopped here one second after a successful restart, and the only
        // things on record were the "resumed" banner and notification, which this replaces.
        let notice = Self.sleepStopNotice
        captureRestartNotice = notice
        captureRestartNoticeIsRetrying = false
        report(notice)
        // Move the state machine SYNCHRONOUSLY before handing off to the async stop. Without this
        // the policy's `.stopping` no-op never fires: macOS can post `willSleep` more than once
        // around a failed sleep attempt, and `stopRecording` is async, so a second notification
        // arrived while the phase was still `.recording` and re-noted a later moment over the one
        // the Mac actually slept at. Caught by a red test rather than in the field.
        //
        // `.stopping` is also the correct phase to be in: it is what makes Cancel refuse
        // (`canCancelRecording`), so a cancel cannot race this finalize — the same guard F139 added.
        recordingState = .stopping
        // F298: the user's title survives a sleep-triggered stop for the same reason.
        Task { [recordingTitle] in
            // The stop is marked so the saved meeting carries the reason, and so a capture that had
            // also died does not report its early end on top of the notice above.
            isStoppingForSleep = true
            isFinalizingAfterCaptureLoss = true
            defer {
                isStoppingForSleep = false
                isFinalizingAfterCaptureLoss = false
            }
            _ = await stopRecording(title: recordingTitle)
        }
    }

    /// The last thing a restart did, for the banner. Nil when nothing has happened (F275).
    @Published var captureRestartNotice: String?

    /// When the capture was last seen alive, so a gap can be measured without a power event (F275).
    private var captureLastAliveAt: Date?

    /// Whether a restart is already in flight (F275).
    ///
    /// The 1 Hz health tick fires `.streamFailed` every second while the stream is dead, and the
    /// display and wake notifications can land in the same window. `handleCaptureInterruption` is
    /// async, so without this two calls both observe `captureDidDie == true` before either has
    /// restarted, and the recording is padded twice for one gap — shifting the timeline by the gap
    /// all over again, which is precisely the defect padding exists to prevent. Found by a red test.
    private var isHandlingCaptureInterruption = false

    /// Whether `restartAfterFailure` is running right now (F292). Narrower than
    /// `isHandlingCaptureInterruption`, which also covers the finalize that calls `stopRecording`:
    /// Stop, Cancel and sleep wait on THIS, and waiting on the wider flag from inside the finalize
    /// would wait on itself.
    private(set) var isRestartingCapture = false

    /// When a failed restart may be tried again, and how many have failed in a row (F292).
    private var nextCaptureRestartAttemptAt: Date?
    private var failedCaptureRestartAttempts = 0

    /// Set while the policy's own finalize is stopping the recording, so `stopRecording` does not
    /// report the early end a second time — the finalize notice already said it (F292).
    private var isFinalizingAfterCaptureLoss = false

    /// The stop in progress was started by `willSleep` — a lid close, docked or not (F292).
    private var isStoppingForSleep = false

    /// What a user is told when a lid close or sleep stops the recording (F292). "About to", because
    /// a docked lid close posts `willSleep` and then does not sleep.
    nonisolated static let sleepStopNotice = "Recording stopped and saved because this Mac was going to sleep — closing the lid does this. Everything captured up to that point is kept and will be transcribed."

    /// One `stopRecording` at a time (F292). ⌘R stays enabled while "Finishing…", and a second stop
    /// used to run a second finalize over the first — two mixes into one `meeting.wav`, a manifest
    /// rewritten without its padded gaps, a record upserted without its markers. Not `.stopping`:
    /// the sleep and capture-loss paths set that themselves before calling in.
    ///
    /// Kept as the meeting the stop is working on, not as a flag (F808): a stop whose finalize fails
    /// clears `activeMeetingID` before it rebuilds the meeting from its tracks, and a quit waiting for
    /// that rebuild has to know which meeting to look for afterwards.
    private var stopInFlightMeetingID: UUID?
    private var isStopInFlight: Bool { stopInFlightMeetingID != nil }

    /// A quit is waiting for the stop under way (F672), so the app is about to end, and that stop
    /// must not start a transcription the quit would cut off (F812). Set and cleared by
    /// `stopRecordingBeforeQuit()`'s wait; read by `stopRecording` at its transcription decision.
    private var isQuitWaitingForStop = false

    /// The writes a stop's finalize and its rebuild have completed, which a quit waiting for that
    /// stop reads as progress (F929). One counter for every stop: the wait looks only at changes.
    private let finalizeWriteProgress = WriteProgress()

    /// Whether `captureRestartNotice` is the "keeps trying" line, which only describes a live
    /// recording and must not outlive it (F292).
    private var captureRestartNoticeIsRetrying = false

    /// Seconds to wait after the `failures`-th consecutive failed restart (F292).
    ///
    /// The first retry comes quickly because the realistic cause is a display that is still coming
    /// back — the user's docked lid close turned the display off and on within two seconds. Later
    /// ones slow down so a display that is gone for good costs a query every ten seconds, not every
    /// tick, until the padding cap saves the recording.
    nonisolated static func captureRestartBackoff(afterFailures failures: Int) -> TimeInterval {
        switch failures {
        case ..<1: return 0
        case 1: return 2
        case 2: return 4
        case 3: return 8
        default: return 10
        }
    }

    /// Waits for an in-flight restart to finish before a stop, cancel or sleep touches the engine
    /// (F292). The engine has no lock; a stop landing inside a restart could tear down the new
    /// stream's writers under it, or leave a freshly started stream running with nothing to stop
    /// it. Bounded, so a restart that hangs cannot hold a Stop hostage.
    ///
    /// **Returns whether it settled, and the caller must act on it (F365.)** This used to return
    /// nothing: both callers proceeded to `stop()`/`cancel()` either way, so the bound was a
    /// fall-through rather than a decision and nothing recorded that it had run out. AGENTS.md's
    /// rule is require the precondition or remove it; `settleAbandoningRestart()` below is the
    /// requiring half.
    private func waitForCaptureRestartToSettle() async -> Bool {
        var waited = 0
        while isRestartingCapture, waited < captureRestartSettleTicks {
            try? await Task.sleep(for: Self.captureRestartSettleTick)
            waited += 1
        }
        return !isRestartingCapture
    }

    /// Ticks of `captureRestartSettleTick` that make up `AudioCaptureEngine.captureSettleBound`
    /// (200 × 50 ms = 10 s): one bound for both of Stop's waits on capture work it does not control,
    /// this one and the stream's own `stopCapture()` (F809).
    private var captureRestartSettleTicks: Int {
        #if DEBUG
        return captureRestartSettleTicksForTesting ?? Self.captureRestartSettleTicksInProduction
        #else
        return Self.captureRestartSettleTicksInProduction
        #endif
    }
    private static let captureRestartSettleTick: Duration = .milliseconds(50)
    private static let captureRestartSettleTicksInProduction =
        Int(saturating: (AudioCaptureEngine.captureSettleBound / captureRestartSettleTick).rounded(.up))

    #if DEBUG
    /// Test seam (F365): the bound, shortened so the expiry can be driven without a ten-second
    /// test. Nothing in the app assigns it.
    var captureRestartSettleTicksForTesting: Int?
    #endif

    /// Waits for a restart, and cancels it if it will not settle (F365).
    ///
    /// The deferred branch, not the destructive one: bumping the engine's session generation makes
    /// the restart's next `ensureSession` throw, so it stops any stream it started and touches no
    /// state that is no longer its. Without this, Stop's finalize ran in parallel with a restart
    /// that was still writing — an unsynchronized `FloatTrackWriter` reference, a descriptor
    /// `finish()` had already closed, and a `paddedGaps` array two threads were appending to.
    private func settleCaptureRestartBeforeTeardown() async {
        guard await !waitForCaptureRestartToSettle() else { return }
        // The engine logs it — it owns the state and already has the logger this file does not.
        recorder.abandonInFlightRestart()
    }

    /// Marks the capture as alive now, so a later failure can measure how long it was dead (F275).
    func noteCaptureAlive(at now: Date = Date()) {
        captureLastAliveAt = now
    }

    /// Reacts to something that may have killed the capture (F275).
    ///
    /// Internal so `CaptureRestartWiringTests` can drive it without a display to lose.
    ///
    /// **The case this exists for has no power event at all.** A lid close on a *docked* Mac kills
    /// the display-bound `SCStream` and the machine never sleeps, so neither `willSleep` nor
    /// `didWake` fires; the recording stays "running" while nothing is captured. That is what took
    /// 63 minutes of the user's meeting. So the triggers are the display set changing, the stream
    /// reporting its own death, and waking — and the decision is the same for all three, which is
    /// why `CaptureRestartPolicy` takes the trigger for the record and not for the outcome.
    func handleCaptureInterruption(
        trigger: CaptureRestartPolicy.Trigger,
        gap: TimeInterval? = nil,
        now: Date = Date()
    ) async {
        guard !isHandlingCaptureInterruption else { return }
        isHandlingCaptureInterruption = true
        defer { isHandlingCaptureInterruption = false }
        // Measured from when the capture was last known alive, unless the caller knows better (a
        // wake knows the sleep duration; a test states it outright).
        // F292: never measure from nothing. A missing anchor (a caller that did not start the
        // recording through `startRecording`) becomes this moment, so the gap still grows from here.
        if captureLastAliveAt == nil, recordingState.isLive { captureLastAliveAt = now }
        // F460: `captureLastAliveAt` is stamped by the last CONFIRMED-alive tick, roughly
        // `AudioCaptureEngine.healthTickInterval` apart — the true death could have happened
        // anywhere in that interval, so `now - captureLastAliveAt` over-counts by up to one
        // tick's worth of audio that was actually captured before it. F275 chose to let that
        // stand on purpose ("a short pad shifts the timeline and a long one only adds silence"),
        // which was right before F151: `CaptureGapPolicy` now compares the resumed stream's real
        // first buffer against frames already written, and a positive shortfall there tops up
        // EXACTLY — but a negative one (already over-padded) fails that same guard and corrects
        // nothing, so the over-pad is what shifts the timeline permanently now. Biasing the
        // estimate down by one tick keeps this a safe UNDER-estimate for `CaptureGapPolicy` to
        // finish, rather than an unrecoverable over-estimate. Not applied to an explicit `gap`
        // (a wake's sleep duration, or a test's own value), which is exact already.
        let measuredGap = gap ?? captureLastAliveAt.map {
            max(0, now.timeIntervalSince($0) - AudioCaptureEngine.healthTickInterval)
        } ?? 0
        let action = CaptureRestartPolicy.action(
            trigger: trigger,
            state: recordingState.policyState,
            streamIsAlive: !recorder.captureDidDie,   // F363
            gap: measuredGap,
            // F531: a burst, not a lifetime total — `restartTimestamps` is filtered to the recent
            // window inside `action`, on the same `systemUptime` clock it was recorded with.
            restartTimestamps: recorder.restartTimestamps,
            now: ProcessInfo.processInfo.systemUptime
        )
        switch action {
        case .none:
            if recordingState.isLive, !recorder.captureDidDie { captureLastAliveAt = now }
            return
        case let .restart(padding):
            // F292: a failed attempt is retried after a backoff instead of ending the meeting. Only
            // the 1 Hz tick waits it out: a display reconfiguring or the Mac waking is news that
            // conditions changed — often the display coming back — and is tried at once.
            if trigger == .streamFailed, let next = nextCaptureRestartAttemptAt, now < next { return }
            let meetingID = activeMeetingID
            let frames = CaptureRestartPolicy.paddingFrames(
                forGap: padding,
                sampleRate: AudioCaptureEngine.captureSampleRate
            )
            // F283: the outage began `padding` seconds ago, not now — a rival reading this while
            // the restart is in flight should see when the audio actually stopped, since that is
            // what its own growth probe is measuring against.
            updateRecordingSession { $0.outageBeganAt = now.addingTimeInterval(-padding) }
            isRestartingCapture = true
            do {
                try await recorder.restartAfterFailure(paddingFrames: frames)
                isRestartingCapture = false
                // F292: a Stop or sleep that waited on this restart owns the recording now. The
                // padding is on disk and the stop will record it; announcing a resume to a user
                // who just pressed Stop would be false.
                guard case .recording = recordingState, activeMeetingID == meetingID else { return }
                // Recorded only now, after the silence is actually on disk. Noting it first meant a
                // failed restart left a claim in the sidecar that a gap had been padded when none
                // was — and startup recovery would then describe an unpatched set of tracks as
                // patched. Found by a red test.
                notePaddedGap(seconds: padding, resumedAt: now)
                // Capture is live again, so the folder will grow and needs no protection. Cleared
                // rather than left to age out: the flag describes now, and `paddedGaps` is the
                // durable record of what happened.
                updateRecordingSession { $0.outageBeganAt = nil }
                captureLastAliveAt = now
                nextCaptureRestartAttemptAt = nil
                failedCaptureRestartAttempts = 0
                let notice = CaptureRestartPolicy.notice(for: action, trigger: trigger)
                captureRestartNotice = notice
                captureRestartNoticeIsRetrying = false
                // F292: the window shows this as a banner; a user with no window was told the
                // recording needed attention and, until now, never that it recovered. A
                // notification only — not `report`, which would also raise an alert to dismiss for
                // good news. And the risk alert re-arms, so a second outage is announced too.
                if let notice { postWindowlessAlert(notice) }
                riskAnnouncer.rearm()
            } catch {
                isRestartingCapture = false
                guard case .recording = recordingState, activeMeetingID == meetingID else { return }
                // F292: retried, not finalized. The first attempt comes about a second after the
                // death, and on the user's docked lid close the display was only back two seconds
                // later — one failure used to end a meeting that had minutes left to recover in.
                // The padding cap still ends it: `captureLastAliveAt` is not moved by a failure, so
                // the measured gap keeps growing until the policy says `.finalize`.
                failedCaptureRestartAttempts += 1
                nextCaptureRestartAttemptAt = now.addingTimeInterval(
                    Self.captureRestartBackoff(afterFailures: failedCaptureRestartAttempts)
                )
                captureRestartNotice = """
                    The audio capture stopped \(CaptureRestartPolicy.durationPhrase(padding)) ago and could not \
                    be restarted yet. WhisperMeet keeps trying; the gap will be silence in the audio.
                    """
                captureRestartNoticeIsRetrying = true
            }
        case .finalize:
            await finalizeAfterFailedRestart(trigger: trigger)
        }
    }

    /// Saves what was captured and tells the user why the recording ended (F275).
    private func finalizeAfterFailedRestart(trigger: CaptureRestartPolicy.Trigger) async {
        guard recordingState.isLive else { return }
        let notice = CaptureRestartPolicy.notice(for: .finalize, trigger: trigger)
        captureRestartNotice = notice
        captureRestartNoticeIsRetrying = false
        // F294: the banner is window-only, and this is the message saying the recording ENDED —
        // the highest-stakes thing the app can tell someone, and the case F257's channel did not
        // carry. A user recording from the menu bar with no window open learned nothing.
        //
        // Only when there is a notice: `notice(for:trigger:)` is optional and a nil one means the
        // policy had nothing to say, which must not become an empty alert.
        if let notice { report(notice) }
        // Synchronously, before the async stop, for the reason `handleSystemWillSleep` documents:
        // a second trigger arriving mid-stop must see `.stopping` and no-op rather than race it.
        recordingState = .stopping
        isFinalizingAfterCaptureLoss = true
        defer { isFinalizingAfterCaptureLoss = false }
        // F298: the user's own title, not `""`. The comment here used to explain that the title
        // lived in `ContentView`'s `@State` and could not reach the model — true when written, and
        // false once F298 moved it. This is the path that ends a recording *because* the capture
        // died, so it is exactly the case where the typed name has to survive.
        _ = await stopRecording(title: recordingTitle)
    }

    /// Reads the live recording's sidecar, applies `change`, and writes it back (F284).
    ///
    /// **The one writer.** There were three, and each built a fresh `RecordingSession` and called
    /// the whole-file `write` without reading, so they erased each other's fields: a sleep note
    /// dropped the padded gaps, a padded gap dropped the sleep note, and adding a marker dropped
    /// both. Found by whisper-62 while checking whether the sidecar could carry F283's outage
    /// signal, rather than assuming it could.
    ///
    /// The lost sleep marker was not the worst of it. Startup recovery reads `paddedGaps` to choose
    /// a rebuild's alignment, so a dropped gap made a patched timeline describe itself as clean —
    /// **F282's defect reachable again**, through a lost field rather than through the label logic
    /// that ticket fixed. A recording that slept, resumed, then slept again did it.
    ///
    /// `markers` is refreshed from `pendingMarkers` on every write rather than merged, because the
    /// model holds the whole list and the file is a mirror of it; the fields that are NOT derivable
    /// from the model — the sleep note, the padded gaps — are what reading first preserves.
    private func updateRecordingSession(_ change: (inout RecordingSession) -> Void) {
        guard let id = activeMeetingID else { return }
        let startedAt: Date
        switch recordingState {
        case let .recording(at): startedAt = at
        // A stop in progress still has a sidecar worth updating: `handleSystemWillSleep` moves the
        // state to `.stopping` synchronously and then notes the interruption, and F275's finalize
        // does the same. Refusing here would drop exactly the notes those paths exist to write.
        case .stopping, .starting, .idle:
            guard let existing = RecordingSessionSidecar.read(
                in: store.recordingDirectoryURL(for: id)
            ) else { return }
            startedAt = existing.startedAt
        }
        let directory = store.recordingDirectoryURL(for: id)
        var session = RecordingSessionSidecar.read(in: directory) ?? RecordingSession(
            id: id,
            startedAt: startedAt,
            title: "",
            markers: []
        )
        session.markers = pendingMarkers
        // F298: the title is a mirror of the model too, for the same reason `markers` is — the
        // model holds the whole value and the file reflects it. Mirrored rather than merged so
        // clearing the field clears it on disk; a user who deleted what they typed has said the
        // meeting has no name, and recovery must not resurrect it.
        session.title = recordingTitle
        change(&session)
        try? RecordingSessionSidecar.write(session, in: directory)
    }

    /// Records a padded gap in the sidecar, so recovery does not read a patched timeline as clean.
    private func notePaddedGap(seconds: TimeInterval, resumedAt: Date) {
        updateRecordingSession {
            $0.paddedGaps.append(
                RecordingSession.PaddedGap(seconds: seconds, resumedAt: resumedAt)
            )
        }
    }

    /// Records in the session sidecar that sleep interrupted this capture (F253).
    private func noteSleepInterruption(id: UUID, startedAt: Date, at now: Date) {
        // Through `updateRecordingSession` since F284: this used to build a fresh session and write
        // the whole file, which erased any padded gaps F275 had recorded.
        updateRecordingSession {
            $0.interruptedBySleepAt = now
            // F283: written HERE, before the machine suspends, so the fact that this capture is
            // about to stop growing is on disk before it stops growing. A second instance launching
            // on wake then reads it whenever it happens to look, instead of the answer depending on
            // whether `didWake` beats that launch.
            $0.outageBeganAt = now
        }
    }

    /// Writes the live recording's session sidecar (F258).
    ///
    /// Best-effort by design: a metadata write must never be able to interrupt or fail a capture
    /// that is working. It is also not surfaced — an alert mid-recording over a marker file would
    /// cost the user more than the markers are worth — so the failure mode is silently losing the
    /// metadata this exists to keep, which is still strictly better than the RAM-only behaviour it
    /// replaces. `RecordingSessionSidecar.read` tolerates everything this can leave behind.
    private func persistRecordingSession(id: UUID, startedAt: Date) {
        // The title rides along now (F298): `updateRecordingSession` mirrors `recordingTitle` on
        // every write, so this call persists it at start and `recordingTitle`'s `didSet` keeps it
        // current as the user types. It used to live in `ContentView`'s `@State` and reach the
        // model only as an argument to `stopRecording(title:)`, which meant the sidecar's `title`
        // was written empty by every caller — a field that looked supported and was not.
        //
        // Through `updateRecordingSession` since F284. This is the caller a user triggers most
        // often — every marker rewrites the sidecar — so as a whole-file write it was the most
        // likely of the three to erase a padded gap or a sleep note.
        updateRecordingSession { _ in }
    }

    /// Adds a marker to an already-saved meeting (e.g. from playback at the current time).
    func addMarker(to meetingID: UUID, offset: TimeInterval, label: String? = nil) {
        store.update(id: meetingID) { meeting in
            meeting.markers = RecordingMarkers.inserting(
                RecordingMarker(offset: offset, label: label),
                into: meeting.markers ?? []
            )
        }
    }

    /// Removes a marker from a saved meeting.
    func removeMarker(_ markerID: UUID, from meetingID: UUID) {
        store.update(id: meetingID) { meeting in
            meeting.markers = (meeting.markers ?? []).filter { $0.id != markerID }
        }
    }

    /// Renames a marker on a saved meeting (a blank label clears it, reverting to "Marker N").
    func renameMarker(_ markerID: UUID, to label: String, in meetingID: UUID) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        store.update(id: meetingID) { meeting in
            guard var markers = meeting.markers else { return }
            for index in markers.indices where markers[index].id == markerID {
                markers[index].label = trimmed.isEmpty ? nil : trimmed
            }
            meeting.markers = markers
        }
    }

    // MARK: - Preflight test recording

    /// Records a short, disposable sample of both channels and reports whether each is capturing.
    /// Uses a dedicated engine and a temp directory — never the meeting library — and never becomes
    /// a meeting. See `docs/PREFLIGHT_TEST.md`.
    func startPreflightTest() {
        guard recordingState == .idle, !isImporting, !isMicrophoneBusy else { return }
        guard !isInstallingRecognitionRuntime else {
            alertMessage = "Wait for the local recognition model installation to finish before testing a recording."
            return
        }
        guard !isDictationActive() else {
            alertMessage = "Finish Quick Dictation before running a test recording — they can't share the microphone at the same time."
            return
        }
        let engine = AudioCaptureEngine()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(OwnedTemporaryFolders.name(prefix: Self.preflightFolderPrefix), isDirectory: true)
        preflightRecorder = engine
        preflightDirectory = directory
        preflightTest = .recording(secondsRemaining: Self.preflightDurationSeconds)
        preflightTask = Task { [weak self] in
            await self?.runPreflightTest(engine: engine, directory: directory)
        }
    }

    /// The task owns the engine's *entire* lifecycle. `AudioCaptureEngine.start()` is not
    /// cancellation-aware, so we always let it finish and then re-check cancellation — that way a
    /// Cancel tapped during `start()` still results in the just-created stream being torn down here
    /// (rather than orphaned). `teardownPreflight()` only cancels this task; it never touches the
    /// engine while the task is live, so `engine.cancel()` is called from exactly one place.
    private func runPreflightTest(engine: AudioCaptureEngine, directory: URL) async {
        do {
            try await engine.start(in: directory, onHealthUpdate: { _ in }, onLevels: { _ in })
            try Task.checkCancellation()  // Cancel during start() → stop the stream we just created.
            for remaining in stride(from: Self.preflightDurationSeconds - 1, through: 0, by: -1) {
                try await Task.sleep(for: .seconds(1))
                try Task.checkCancellation()
                preflightTest = .recording(secondsRemaining: remaining)
            }
            try Task.checkCancellation()
            preflightTest = .analyzing
            let artifact = try await engine.stop()
            try Task.checkCancellation()
            let report = await Self.analyzePreflight(artifact: artifact)
            try Task.checkCancellation()
            let playbackURL = FileManager.default.fileExists(atPath: artifact.mixedRecordingURL.path)
                ? artifact.mixedRecordingURL
                : nil
            preflightRecorder = nil
            preflightTask = nil
            preflightTest = .result(report, playbackURL: playbackURL)
        } catch is CancellationError {
            await engine.cancel()  // stops the stream and removes the temp session directory
            releasePreflightOwnership(of: engine)
            // teardownPreflight() already set the phase to .idle; don't disturb it.
        } catch {
            await engine.cancel()
            let owned = releasePreflightOwnership(of: engine)
            // A Cancel that landed alongside a real error must not resurrect a dismissed sheet, and
            // a newer test that took ownership during engine.cancel() must not be clobbered either.
            if owned, !Task.isCancelled {
                preflightTest = .failed(ErrorPresentation.readable(error))
            }
        }
    }

    /// Clears the engine/task/temp-directory references for a finished run — but only if they still
    /// describe *this* engine. `engine.cancel()` above is a suspension point during which a new test
    /// (e.g. "Test Again") can install its own engine/task; the resuming old task must not nil those.
    /// Returns whether this run still owned the state.
    @discardableResult
    private func releasePreflightOwnership(of engine: AudioCaptureEngine) -> Bool {
        guard preflightRecorder === engine else { return false }
        preflightRecorder = nil
        preflightTask = nil
        preflightDirectory = nil
        return true
    }

    private static func analyzePreflight(artifact: RecordingArtifact) async -> PreflightReport {
        await Task.detached(priority: .utility) {
            let micData = (try? Data(contentsOf: artifact.microphoneTrackURL)) ?? Data()
            let systemData = (try? Data(contentsOf: artifact.systemTrackURL)) ?? Data()
            return PreflightAssessment.evaluate(
                microphone: PreflightSignalAnalyzer.analyze(float32LittleEndian: micData),
                system: PreflightSignalAnalyzer.analyze(float32LittleEndian: systemData)
            )
        }.value
    }

    /// Cancels an in-progress test and discards its temp files.
    func cancelPreflightTest() { teardownPreflight() }

    /// Dismisses a finished (result/failed) test and discards its temp files.
    func dismissPreflightTest() { teardownPreflight() }

    /// Ends any preflight test.
    ///
    /// - If the capture task is still running, we only cancel it and set `.idle`; the task's
    ///   cancellation path (the single owner of the engine) stops the stream and `engine.cancel()`
    ///   removes the temp directory. This avoids a second, concurrent `engine.cancel()`.
    /// - If the task has already finished (a result/failed sheet), the engine is gone and the temp
    ///   files were retained for playback, so we remove the directory directly.
    private func teardownPreflight() {
        if let task = preflightTask {
            task.cancel()
            preflightTest = .idle
            return
        }
        let directory = preflightDirectory
        preflightDirectory = nil
        preflightTest = .idle
        if let directory {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    /// Why an import did not produce a meeting.
    ///
    /// The distinction exists for the watched folder, which owns a queue: `retryable` means nothing
    /// about the file was wrong and the same file will import once the app is free, so it goes back
    /// on the queue (F321). `permanent` means the importer judged the file itself — and the file is
    /// then left to the inbox, which offers it again if and when it changes. Re-queueing those would
    /// re-copy a broken file every three seconds forever.
    /// `copyFailedTransiently` is the third answer, and only the watched folder gets it: the copy
    /// failed for a reason that is not the file's — the disk filled, its share dropped — so the file
    /// goes back on the queue, but each try re-copies it, so the queue counts them (F554).
    /// `UnsurfacedError`: a `Result` discriminator that decides re-queueing, never copy — a refusal
    /// the user is told about has already set `alertMessage` with a sentence of its own (F366), and
    /// `copyFailedTransiently` carries its reason instead, for the watched folder to say if it gives
    /// up.
    enum ImportRefusal: UnsurfacedError, Equatable {
        case retryable
        case permanent
        case copyFailedTransiently(reason: String)
    }

    /// Who handed the file over, which decides what a refusal can promise (F551). Only the watched
    /// folder retries a file on its own: its inbox offers a file again once it has changed and
    /// settled. A file chosen in the picker or sent from Finder, the Dock, Shortcuts or Services is
    /// imported once, so its refusal has to tell the user what to do instead.
    enum ImportOrigin: Equatable {
        case user
        case watchedFolder
    }

    /// The single place a file becomes a meeting, and the only one that classifies its refusals.
    private func importOne(
        from sourceURL: URL,
        title: String,
        requireReadableAudio: Bool,
        origin: ImportOrigin
    ) async -> Result<UUID, ImportRefusal> {
        guard recordingState == .idle, !isImporting, !isPreflightTestActive else { return .failure(.retryable) }
        guard !isInstallingRecognitionRuntime else {
            alertMessage = "Wait for the local recognition model installation to finish before importing."
            return .failure(.retryable)
        }
        // Must precede the copy below: while the library is read-only the `store.upsert` in
        // `adoptImportedRecording` is refused, so the file would be copied into the library and then
        // never indexed — and `orphanedRecordings()` reports nothing while degraded, so the import
        // would vanish with no error shown (F187).
        guard libraryAcceptsChanges("Import") else { return .failure(.retryable) }
        refreshRecordingPreflight()
        if let available = recordingPreflight.availableStorageBytes {
            // The file is copied into the library, so require room for it plus a safety margin. A
            // link or a Finder alias is measured as the recording it points to, which is what is
            // copied: a link's own size is a hundred-odd bytes (F494), an alias's about a kilobyte
            // (F705).
            let needed = Self.importStorageNeeded(forFileSizes: [measureImportSource(sourceURL) ?? 0])
            if available < needed {
                alertMessage = "Importing this recording needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) free, but less is available. Free some storage and try again."
                return .failure(.retryable)
            }
        }
        isImporting = true
        let id = UUID()
        let directory = store.recordingDirectoryURL(for: id)
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let copyFile = copyRecordingIntoLibrary
        do {
            let copiedURL = try await Task.detached(priority: .userInitiated) {
                try Self.copyImportedRecording(from: sourceURL, into: directory, copyingWith: copyFile)
            }.value
            let duration = await Self.loadDuration(of: copiedURL)
            // `loadDuration` returns 0 when `AVURLAsset` cannot parse the file — a truncated MP4 or
            // M4A whose `moov` atom never arrived is the shape a writer that paused longer than the
            // watched folder's settle window leaves behind. Adopting it upserts a zero-duration
            // meeting and queues a transcription for a prefix of a recording, filed as if it were
            // complete (F326). Silent, because nobody pressed anything: the file stays in the user's
            // folder untouched, and the inbox offers it again the moment the writer touches it.
            if requireReadableAudio, duration == 0 {
                isImporting = false
                try? FileManager.default.removeItem(at: directory)
                return .failure(.permanent)
            }
            let fallbackTitle = sourceURL.deletingPathExtension().lastPathComponent
            let displayTitle = cleanTitle.isEmpty
                ? (fallbackTitle.isEmpty ? "Imported Recording" : fallbackTitle)
                : cleanTitle
            return .success(await adoptImportedRecording(
                id: id, at: copiedURL, title: displayTitle, knownDuration: duration
            ))
        } catch {
            isImporting = false
            try? FileManager.default.removeItem(at: directory)
            // No alert, because the watched folder tries the file again and alerts only if it gives
            // up (F554); its "Importing from your watched folder" notification was posted once, when
            // the file first went to the importer, and a retry does not repeat it. A file the user
            // handed over is imported once, so they are told now, as before.
            if origin == .watchedFolder, ImportCopyFailure.isTransient(error) {
                return .failure(.copyFailedTransiently(reason: ErrorPresentation.readable(error)))
            }
            var message = "The recording could not be imported: \(ErrorPresentation.readable(error))"
            if let nextStep = (error as? ImportError)?.nextStep(for: origin) {
                message += " " + nextStep
            }
            switch origin {
            case .watchedFolder:
                // Nobody pressed anything, and there may be no window to show it in (F711).
                report(message)
            case .user:
                // Unchanged: the window's alert. Whether a Finder or Dock hand-off made with no
                // window open should also be posted is F294's remaining window-only sites.
                alertMessage = message
            }
            return .failure(.permanent)
        }
    }

    /// Fetches a link's audio into a new meeting and transcribes it locally (F183). The fetch is
    /// inbound-only: nothing about the meeting is uploaded, and only the audio is retrieved.
    ///
    /// Ordering matters and follows the plan's traps: probe *before* downloading (so the storage guard
    /// and the long-duration confirmation are possible at all), write the provenance sidecar *before*
    /// the bytes arrive (so an interrupted download is recoverable as a link import rather than an
    /// anonymous orphan), download straight into the meeting folder (never temp-then-copy, which would
    /// double peak disk for a long video), and finish through the shared adopt path so transcription
    /// starts exactly the way it does for a file import.
    ///
    /// **Returns what happened, and raises no alert (F539).** The only caller is the Add-from-a-Link
    /// sheet, and the window's alert — where every one of these refusals used to go — is behind an
    /// open sheet, so the sheet reset with no word about why. The refusal comes back as
    /// `.refused(message)` for the sheet to say itself. Every way this declines returns one of
    /// `LinkImportOutcome`'s cases, so a refusal added later should be returned like the rest —
    /// `LinkImportSheetErrorTests` walks the existing ones and asserts the alert stays untouched.
    @discardableResult
    func importFromURL(_ raw: String, confirmedLongDuration: Bool = false) async -> LinkImportOutcome {
        guard linkImportEnabled else { return .refused(Self.linkImportSwitchedOff) }
        guard recordingState == .idle, !isImporting, !isPreflightTestActive else {
            return .refused(Self.linkImportBusy)
        }
        guard !isInstallingRecognitionRuntime else { return .refused(Self.linkImportInstallRunning) }
        // Before the probe, let alone the download: the same unindexed-audio trap as a file import,
        // with a network transfer in front of it (F187).
        if let refusal = libraryRefusal("Import") { return .refused(refusal) }
        // F975: busy from here, before the probe, not from the download. The app is a `WindowGroup`,
        // so two windows can each have a link sheet, and a Download pressed in the second while the
        // first import was still looking its link up (seconds, with yt-dlp) was not refused by the
        // guard above: both imports ran, two downloads competed, and each landed as its own meeting.
        // Every way out short of the download — a refusal, a failed or stopped probe, the long-media
        // confirmation — frees it again, so the confirmed restart is not refused by this import.
        isImporting = true
        var downloading = false
        defer { if !downloading { isImporting = false } }

        let parsed: MediaSourceURL.Parsed
        do {
            parsed = try MediaSourceURL.validate(raw)
        } catch {
            return .refused(Self.linkImportNotAWebLink)
        }
        guard !parsed.isPlaylist else {
            return .refused(ErrorPresentation.readable(MediaDownloadError.playlistNotSupported))
        }

        let probe: MediaProbe
        do {
            probe = try await probeMediaURL(parsed.url)
        } catch is CancellationError {
            // F184: Stop while the link is still being looked up is not a failure, exactly as it
            // is not one during the download below.
            return .cancelled
        } catch {
            return .refused(ErrorPresentation.readable(error))
        }
        guard !probe.isLive else {
            return .refused(ErrorPresentation.readable(MediaDownloadError.liveInProgress))
        }
        // Long media is confirmed, never capped.
        if let duration = probe.durationSeconds,
           duration > Self.longMediaDurationThreshold,
           !confirmedLongDuration {
            pendingLongMediaConfirmation = probe
            return .needsConfirmation
        }
        // The storage guard needs the probe's size: the file-import guard reads `.fileSizeKey` from the
        // source, which is meaningless for a remote URL and would silently degrade to a flat margin.
        refreshRecordingPreflight()
        if let available = recordingPreflight.availableStorageBytes {
            let needed = Self.linkImportStorageNeeded(approximateBytes: probe.approximateBytes)
            if available < needed {
                return .refused("Downloading this needs about \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) free, but less is available. Free some storage and try again.")
            }
        }

        // Past here the import's own paths clear `isImporting` (F975): `adoptImportedRecording` on
        // success, the catch below on failure or Stop.
        downloading = true
        pendingLongMediaConfirmation = nil
        mediaDownloadProgress = MediaDownloadProgress()
        let id = UUID()
        let directory = store.recordingDirectoryURL(for: id)
        let source = MediaSource(
            kind: parsed.kind,
            pageURL: parsed.url,
            host: parsed.host,
            videoID: parsed.videoID,
            uploader: probe.uploader,
            uploadDate: probe.uploadDate,
            fetchedAt: Date()
        )

        // F895: however the import ends, the sheet's stage line goes with it.
        defer { linkImportStage = nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Provenance first, so a crash mid-download still leaves a recoverable link import.
            if let sidecar = try? JSONEncoder().encode(source) {
                try? sidecar.write(to: directory.appendingPathComponent(MediaSource.sidecarFilename))
            }
            let downloaded = try await downloadMedia(parsed.url, directory) { [weak self] progress in
                Task { @MainActor in self?.mediaDownloadProgress = progress }
            }
            mediaDownloadProgress = nil
            // Captions are stored beside the transcript and only ever shown read-only, in the caption
            // comparison (F740, `AppModel+CaptionComparison`), which copies nothing over. They are pinned
            // to the video's OWN language. When the probe doesn't report a language, captions are skipped
            // entirely rather than guessed: asking for a fixed language on an unknown-language video is
            // exactly how an auto-translated track would be fetched, and showing one beside the
            // transcript would put a translation where "preserve the original spoken language" promises none.
            //
            // F895: from here on the sheet has no download progress to show, and "Checking the link…",
            // which it shows otherwise, describes the probe. So each step says what it is.
            let reference: [TranscriptSegment]
            if let language = probe.language?.trimmingCharacters(in: .whitespaces), !language.isEmpty {
                linkImportStage = .fetchingCaptions
                reference = await downloadCaptions(parsed.url, directory, language)
            } else {
                reference = []
            }
            linkImportStage = .addingMeeting
            let title = (probe.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
                $0.isEmpty ? nil : $0
            } ?? "Imported from \(parsed.host)"
            // F453: the last chance to honour Stop, and it has to be checked rather than caught. The
            // caption fetch swallows its own CancellationError — a caption failure must never fail
            // an import — so a Stop pressed while captions were fetched came back as "no captions",
            // and the import went on to create the meeting, start its transcription and navigate
            // to it after the sheet had closed. The duration is measured first, so that once this
            // check passes `adoptImportedRecording` reaches its upsert with no suspension point in
            // between: past here the import is finished, not stoppable.
            let duration = await Self.loadDuration(of: downloaded)
            try Task.checkCancellation()
            return .imported(await adoptImportedRecording(
                id: id, at: downloaded, title: title, source: source, referenceSegments: reference,
                knownDuration: duration
            ))
        } catch {
            isImporting = false
            mediaDownloadProgress = nil
            // No resume in v1: a failed or cancelled download leaves nothing behind.
            try? FileManager.default.removeItem(at: directory)
            if error is CancellationError { return .cancelled }
            return .refused(ErrorPresentation.readable(error))
        }
    }

    /// Starts a link import as a task the model holds until it ends, and returns it for the sheet that
    /// started it to await and, on its Stop, to cancel (F893).
    ///
    /// Held here as well as by the sheet because Quit has to reach it. The downloader runs in a process
    /// group of its own (`ProcessGroupRunner`), which is signalled only when the task running it is
    /// cancelled, so an import whose task nothing on the model held went on after the app quit —
    /// yt-dlp, and the ffmpeg it starts to extract the audio.
    ///
    /// Every start is held until it ends, not only the latest. The app is a `WindowGroup`, so two
    /// windows can each have a link sheet: holding the latest let a second window's Download — refused
    /// while an import ran — take the running import's place, and Quit then cancelled the refusal
    /// (review of F893, finding 4). Nor is a start that will be refused told apart here: whether it is
    /// refused is `importFromURL`'s decision, and a refused start's task ends at once and removes itself.
    /// (Until F975 a second start during the first one's probe was not refused at all, and both ran.)
    func startLinkImport(_ raw: String, confirmedLongDuration: Bool = false) -> Task<LinkImportOutcome, Never> {
        let token = UUID()
        // The task runs on the main actor, so it cannot end before it is recorded below.
        let task = Task {
            let outcome = await importFromURL(raw, confirmedLongDuration: confirmedLongDuration)
            runningLinkImports[token] = nil
            return outcome
        }
        runningLinkImports[token] = task
        return task
    }

    /// What Quit stops (`AppLifecycle.onTerminate`, wired in `AppEntry`): running model installs
    /// (F520) and every link import still running (F893). Both run in processes of their own that
    /// would otherwise go on after the app is gone. Cancelling a link import's task runs its runner's
    /// cancellation handler on this thread, so the downloader's whole process group — yt-dlp and any
    /// ffmpeg it started — has SIGTERM before this returns.
    func cancelWorkForQuit() {
        cancelAllInstalls()
        for task in runningLinkImports.values { task.cancel() }
        // F961, F912: every recovery conversion of an interrupted link import — one the launch is still
        // waiting for, and one left to finish in the background — is stopped the way a quit stops an
        // import's (F893): its runner's cancellation handler signals the ffmpeg's process group on
        // this thread. Nothing is indexed, and the next launch converts the folder again.
        for task in runningLinkImportConversions.values { task.cancel() }
        for task in deferredLinkImportConversions.values { task.cancel() }
    }

    /// What `importFromURL` did (F539). The sheet closes on `.imported`, keeps itself open for
    /// `.needsConfirmation` (its own alert is up), says nothing for `.cancelled` (the user pressed
    /// Stop), and shows `.refused`'s sentence inside itself.
    enum LinkImportOutcome: Equatable {
        case imported(UUID)
        case needsConfirmation
        case cancelled
        case refused(String)

        /// The new meeting's id, when one was created.
        var meetingID: UUID? {
            if case let .imported(id) = self { return id }
            return nil
        }
    }

    /// Why a link import declined (F539). Constants, so a test names the sentence the code uses
    /// instead of copying it.
    static let linkImportSwitchedOff = "Turn on “Import from a link” in Settings to fetch audio from a link."
    static let linkImportBusy = "Finish the current recording or import before adding from a link."
    static let linkImportInstallRunning = "Wait for the local recognition model installation to finish before importing."
    static let linkImportNotAWebLink = "That doesn't look like a web link. Paste a full https:// address to a single video."

    /// Startup recovery's word for a capture folder it left alone because it is live (F279, F283).
    /// "In progress" rather than "being written": after F283 this covers a capture that is paused
    /// inside an outage as well as one actively appending, and a sleeping capture is not being
    /// written to.
    static let recordingStillInProgress = "A recording on this Mac is still in progress, so it was left alone rather than rebuilt. Nothing was changed, and it will be added to your history when that recording stops."

    /// The longest startup recovery waits for one conversion of an interrupted link import's download
    /// (F453; `convertInterruptedLinkImportDownload`). The rest of the recovery sweep and everything
    /// after it — re-queued transcriptions, the integrity check, the launch notice, files opened from
    /// Finder, the watched folder — waits for that conversion, and the imports are converted one after
    /// another, so a launch waits about this long at most for each. Measured with ffmpeg 8.1.2 on an
    /// M3 Pro: an hour of YouTube-style Opus took 7.1 s and four hours 28.3 s, so a conversion of up
    /// to about four hours of audio ends inside the wait there. One still running then used to be
    /// killed and listed as an unfinished import, a second download of something complete on disk;
    /// since F912 it goes on in the background and the meeting is added when it ends, its own expiry
    /// being its output (`linkImportConversionStallLimit`).
    nonisolated static let linkImportConversionTimeLimit: TimeInterval = 30

    /// The start of the temporary folder an engine run mixes a several-track recording into (F942),
    /// named for this process (`OwnedTemporaryFolders`) so a later run can remove one a crash or a
    /// force-quit left — about 115 MB per hour of audio that `executeEngine`'s `defer` cannot remove
    /// when the process dies (F965). Speaker analysis's workspace is named the same way.
    nonisolated static let mixFolderPrefix = "WhisperMeet-Mix-"
    nonisolated static let diarizationFolderPrefix = "WhisperMeet-Diarization-"
    /// What `TestProcess` records when a test's engine run declines to sweep the real temporary folder.
    nonisolated static let mixFolderSweepRefusal = "temporary folder sweep (WhisperMeet-Mix-)"
    nonisolated static let diarizationFolderSweepRefusal = "temporary folder sweep (WhisperMeet-Diarization-)"
    /// A segment re-run's clip folder and the test recording's folder (F996), named the same way.
    nonisolated static let segmentClipFolderPrefix = "WhisperMeet-Segment-"
    nonisolated static let preflightFolderPrefix = "WhisperMeet-Preflight-"

    /// Every temporary folder the app names for its process and leaves to a `defer` (F996): Qwen's run
    /// folder, which holds a decode the size of the recording's; a summary's, an answer's, a correction's
    /// and an embedding's working folders; a segment re-run's clip; the test recording; and the mix and
    /// speaker-analysis folders, which their own runs also sweep (F965). A crash or a force-quit skips
    /// every `defer`, so each launch removes what a process that has exited left of these.
    nonisolated static let launchSweptFolderPrefixes: [String] = [
        QwenASRClient.runFolderPrefix,
        LocalSummarizer.summaryFolderPrefix,
        LocalSummarizer.answerFolderPrefix,
        LocalTranscriptCorrector.workFolderPrefix,
        LocalEmbedder.workFolderPrefix,
        segmentClipFolderPrefix,
        preflightFolderPrefix,
        mixFolderPrefix,
        diarizationFolderPrefix,
    ]
    /// What `TestProcess` records when a test's launch declines to sweep the real temporary folder (F937).
    nonisolated static let launchFolderSweepRefusal = "temporary folder sweep at launch (F996)"

    /// Removes, from `directory`, the folders under `launchSweptFolderPrefixes` whose process has exited
    /// (`OwnedTemporaryFolders.removeAbandoned`: a real directory of exactly that name only, never one
    /// whose process exists), and returns their names.
    @discardableResult
    nonisolated static func removeAbandonedTemporaryFolders(in directory: URL) -> [String] {
        launchSweptFolderPrefixes.flatMap { OwnedTemporaryFolders.removeAbandoned(in: directory, prefix: $0) }
    }

    /// The longest a conversion left to finish in the background (F912) may go without its output
    /// growing before it is killed and listed as an unfinished import
    /// (`InterruptedLinkImportExtraction.finish(outputStallTimeout:)`). Its expiry is its output
    /// rather than a clock: ffmpeg writes the WAV as it converts, at hundreds of times real time, so
    /// a minute with nothing written is a conversion that has stopped, however long the audio is.
    nonisolated static let linkImportConversionStallLimit: TimeInterval = InterruptedLinkImportExtraction.outputStallLimit

    /// Startup recovery's word for a link import whose conversion is still running when the launch
    /// stops waiting for it (F912): it goes on in the background, and the meeting is added when it
    /// ends.
    static func linkImportStillConverting(host: String) -> String {
        "A link import from \(host) is still being converted into audio WhisperMeet can play. It will be added to your history when that finishes; nothing was changed."
    }

    /// The entry for a link import recovered from a download macOS cannot open, whose conversion
    /// could not be finished (F453). Says where the complete download is and how to get a meeting
    /// that can be transcribed; never suggests deleting the entry, because deleting it removes the
    /// folder, and that folder holds the only complete copy of the download.
    static func unfinishedLinkImportTitle(host: String) -> String { "Unfinished import from \(host)" }

    static func unfinishedLinkImportMessage(reason: String) -> String {
        "This link import was interrupted while its download was being converted into audio WhisperMeet can play, and the conversion could not be finished. \(reason) The complete download is kept in this meeting's folder, and the link is kept with it: import that link again to get a meeting you can transcribe."
    }

    /// Startup recovery's word for a link import's folder that something is still writing (F453).
    /// The capture's own sentence says it will be added "when that recording stops", which nothing
    /// does for an import: it is picked up by the next launch after the writer finishes.
    static let linkImportStillBeingWritten = "A link import on this Mac is still being written, so it was left alone. Nothing was changed, and it will be added to your history the next time WhisperMeet opens after it finishes."

    /// `linkImportStillBeingWritten`, naming the processes that hold the import's files (F973) —
    /// yt-dlp, ffmpeg, another WhisperMeet — so a user with a stuck writer can tell what to quit.
    /// The plain sentence when no holder could be named (found live by growth, or the holder exited
    /// before its name was read).
    static func linkImportStillBeingWritten(heldBy names: [String]) -> String {
        guard !names.isEmpty else { return linkImportStillBeingWritten }
        let quoted = names.map { "“\($0)”" }
        let list = quoted.count == 1
            ? quoted[0]
            : quoted.dropLast().joined(separator: ", ") + " and " + quoted[quoted.count - 1]
        return "A link import on this Mac is still being written by \(list), so it was left alone. Nothing was changed, and it will be added to your history the next time WhisperMeet opens after it finishes. If it seems stuck, quit \(list), and WhisperMeet will add it the next time it opens."
    }

    /// The tag a link import carries so it can be found among ordinary meetings, or nil when there
    /// is no source or it suggests nothing usable.
    ///
    /// One function because there are two places a link import becomes a meeting — the import
    /// itself and the startup recovery of one that was interrupted (F308) — and a recovered import
    /// that is tagged differently from a completed one is the kind of drift nobody files.
    ///
    /// The provenance tag is the FIRST tag, never appended to others: `normalized` stops at 12
    /// tags, and the sidebar renders only the first 4, so an appended marker can be silently
    /// dropped or invisible.
    static func provenanceTags(for source: MediaSource?) -> [String]? {
        guard let source else { return nil }
        let tags = MeetingTags.normalized([source.suggestedTag])
        return tags.isEmpty ? nil : tags
    }

    /// The single place an imported recording becomes a real meeting: measure the written file's
    /// duration (never a probe's metadata — `MeetingIntegrityChecker` cross-checks the WAV header
    /// against the indexed duration), upsert the record, then start transcription if the engine is
    /// installed. Both import entry points — local file and link — call this, so there is exactly one
    /// place where a meeting becomes real (F183).
    ///
    /// It carries NO read-only guard of its own, and that is a deliberate dependency on its callers,
    /// not an oversight: `importRecordings` (for the batch) and `importOne` (for each file) call
    /// `libraryAcceptsChanges`, and `importFromURL` asks `libraryRefusal` (the same check, answered
    /// to its sheet — F539), before they copy or download anything, so this is unreachable while the
    /// library is degraded.
    /// A third caller added without that guard would reach the `upsert` below, which `MeetingStore`
    /// silently refuses — correctness is safe, but the user would have paid for the copy first. Guard
    /// any new caller up front, the way the two existing ones do (F187).
    @discardableResult
    func adoptImportedRecording(
        id: UUID,
        at fileURL: URL,
        title: String,
        source: MediaSource? = nil,
        referenceSegments: [TranscriptSegment]? = nil,
        knownDuration: TimeInterval? = nil
    ) async -> UUID {
        // `knownDuration` is the file import's already-measured length (F326), and the link import's,
        // measured before its last cancellation check (F453); every other caller measures here.
        let duration: TimeInterval
        if let knownDuration {
            duration = knownDuration
        } else {
            duration = await Self.loadDuration(of: fileURL)
        }
        store.upsert(MeetingRecord(
            id: id,
            title: title,
            duration: duration,
            recordingPath: store.relativeRecordingPath(for: fileURL),
            status: .recorded,
            tags: Self.provenanceTags(for: source),
            source: source,
            referenceSegments: (referenceSegments?.isEmpty ?? true) ? nil : referenceSegments,
            createdTimeZone: currentTimeZone().identifier   // F786: imported now, in this zone
        ), as: .result)   // F662: the copy is done; saved even while a conflict banner is up
        isImporting = false
        refreshRuntime()
        if isSelectedEngineInstalled {
            beginTranscription(id: id)
        } else if source != nil, openLinkImportSheets > 0 {
            // F836: a link import finishes while its Add from a Link sheet is still open, and the
            // sheet closes a moment later. The window's alert is behind the sheet; the notice waits
            // for the sheet to close (`linkImportSheetClosed`).
            noticeAfterLinkImportSheet = transcriptionUnavailableMessage
        } else {
            alertMessage = transcriptionUnavailableMessage
        }
        return id
    }

    /// The Add from a Link sheet appeared (F836).
    func linkImportSheetOpened() {
        openLinkImportSheets += 1
    }

    /// The Add from a Link sheet went away (F836): a notice a link import finished with while it was
    /// open is raised now, in the window the sheet was covering.
    func linkImportSheetClosed() {
        openLinkImportSheets = Swift.max(0, openLinkImportSheets - 1)
        if let notice = noticeAfterLinkImportSheet {
            noticeAfterLinkImportSheet = nil
            alertMessage = notice
        }
    }

    /// Imports files handed over from outside the app (F181), and says so when it cannot.
    ///
    /// `importRecordings` declines without a word when a recording or another import is running —
    /// fine for a button that is disabled in that state, wrong for a file the user just sent from
    /// Finder, who would see nothing happen. Reported through `report`, so it reaches them with no
    /// window open too.
    func importExternalFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard recordingState == .idle, !isImporting, !isPreflightTestActive else {
            report("Finish the current recording or import before importing \(urls.count == 1 ? urls[0].lastPathComponent : "these files").")
            return
        }
        NSApp?.activate(ignoringOtherApps: true)
        if let id = await importRecordings(from: urls, title: "").firstID {
            pendingNavigation = MeetingNavigationRequest(meetingID: id, seek: nil)
        }
    }

    #if DEBUG
    /// Test seam: the recording state is otherwise only reachable through a real capture.
    func setRecordingStateForTesting(_ state: RecordingState) { recordingState = state }

    /// Test seam: the active meeting is otherwise only set by starting a real capture.
    func setActiveMeetingIDForTesting(_ id: UUID?) { activeMeetingID = id }

    /// Test seam: stands in for the two production sites that re-run startup recovery inside one
    /// launch — `recoverLibrary` and `rebuildLibraryFromFolders`, which both clear
    /// `didPerformStartupRecovery` and call `performStartupRecovery()` again once the library is
    /// writable (F193). Reaching either of them needs a damaged index and a restorable generation;
    /// what F188 needs to exercise is the second run itself, so this is that line and nothing more.
    func resetStartupRecoveryForTesting() { didPerformStartupRecovery = false }

    /// Test seam (F929): the two clocks a quit's wait for a saving stop could measure its quiet with.
    /// Time the Mac spends asleep moves `continuous` and not `suspending`, so a test can put the Mac
    /// to sleep mid-save, and move either past `quitWaitStallBound` instead of waiting it out. The wait
    /// reads `suspending`; `continuous` is here so that a test can show it does. Nothing in the app
    /// sets it.
    var quitWaitClocksForTesting: (
        continuous: @Sendable () -> ContinuousClock.Instant,
        suspending: @Sendable () -> SuspendingClock.Instant
    )?
    #endif

    /// What importing a batch did. `notImported` lists the files a caller that owns a queue should
    /// keep and offer again — it carries only the refusals that can succeed later (F321).
    /// `copyFailures` says which of those were tried and failed to copy, by path, with the reason:
    /// a refusal before the copy costs nothing, and a failed copy is a try the queue counts (F554).
    struct ImportOutcome {
        var firstID: UUID?
        var notImported: [URL]
        var copyFailures: [String: String] = [:]
    }

    /// Imports existing audio or video files as new meetings and transcribes each — the one import
    /// entry point every surface calls: the Import panel, Finder/Dock/Shortcuts/Services through
    /// `importExternalFiles`, and the watched folder through `deliverWatchedFiles` (F707). Each file
    /// is copied into the recording library, so the imported audio becomes the source of truth
    /// exactly like a live recording. Whisper (via FFmpeg) decodes any supported container
    /// directly, so no conversion is needed here. Only a single-file import adopts the typed title;
    /// `firstID` is the first new meeting, for the caller to navigate to.
    @discardableResult
    func importRecordings(
        from urls: [URL],
        title: String,
        requireReadableAudio: Bool = false,
        origin: ImportOrigin = .user
    ) async -> ImportOutcome {
        // Guarded here as well as in `importOne`, so a multi-file drop yields one message
        // instead of the same refusal repeated once per file (F187).
        guard libraryAcceptsChanges("Import") else {
            return ImportOutcome(firstID: nil, notImported: urls)
        }
        var firstID: UUID?
        var notImported: [URL] = []
        var copyFailures: [String: String] = [:]
        for url in urls {
            let itemTitle = urls.count == 1 ? title : ""
            switch await importOne(
                from: url, title: itemTitle, requireReadableAudio: requireReadableAudio, origin: origin
            ) {
            case .success(let id):
                if firstID == nil { firstID = id }
            case .failure(.retryable):
                notImported.append(url)
            case .failure(.copyFailedTransiently(let reason)):
                notImported.append(url)
                copyFailures[url.path] = reason
            case .failure(.permanent):
                continue
            }
        }
        return ImportOutcome(firstID: firstID, notImported: notImported, copyFailures: copyFailures)
    }

    /// Copies an imported file's bytes into the library, as `(source, destination)` — the source
    /// being the recording itself, never a link or an alias to it (F494, F705). A seam in the F47
    /// shape so a test can do what a writer that paused and resumed does — change the source while
    /// it is being copied (F698). Only the byte copy is replaceable: the version check around it in
    /// `copyImportedRecording` stays real under test, because that check is what is tested.
    var copyRecordingIntoLibrary: @Sendable (URL, URL) throws -> Void = { source, destination in
        try FileManager.default.copyItem(at: source, to: destination)
    }

    /// How many bytes importing a file will copy, as both free-space checks measure it — `importOne`'s
    /// for one file and the watched folder's for a whole batch: the recording a link or a Finder
    /// alias points to (F494, F705), read from the file system rather than the URL's resource-value
    /// cache (F698). A seam in the F47 shape so a test can stand in sizes no volume will create, which
    /// is what the checks' sums have to survive (F494).
    var measureImportSource: @Sendable (URL) -> Int64? = { url in
        (try? AppModel.importedOriginal(of: url)).flatMap { AppModel.sourceVersion(of: $0)?.size }
    }

    /// The free space Import from a link needs: the size the probe reports plus the same 500 MB
    /// margin, through the same saturating sum the file imports use (F462). The size is whatever
    /// yt-dlp read off the page (`filesize_approx`/`filesize`), so a page can claim a number within
    /// 500 MB of `Int64.max`, and the bare `+` `importFromURL` used to do trapped on it. A negative
    /// size is no size: it must not eat into the margin, or make the need negative so that every
    /// volume passes.
    nonisolated static func linkImportStorageNeeded(approximateBytes: Int64?) -> Int64 {
        importStorageNeeded(forFileSizes: [max(0, approximateBytes ?? 0)])
    }

    /// The free space importing files of these sizes needs: their bytes plus a 500 MB margin. One
    /// sum for every free-space check — `importOne`'s, the watched folder's, and Import from a link's
    /// (`linkImportStorageNeeded`, F462) — so they cannot drift.
    /// It saturates at `Int64.max` instead of trapping (F494): `Int64` addition traps on overflow,
    /// and the watched folder's copy of this sum did, once per file and once for the margin. A need
    /// past `Int64.max` is no volume's free space, so it is refused as too big, which it is.
    nonisolated private static func importStorageNeeded(forFileSizes sizes: [Int64]) -> Int64 {
        var needed: Int64 = 500_000_000
        for size in sizes {
            let (sum, overflowed) = needed.addingReportingOverflow(size)
            if overflowed { return .max }
            needed = sum
        }
        return needed
    }

    nonisolated private static func copyImportedRecording(
        from sourceURL: URL,
        into directory: URL,
        copyingWith copyFile: (URL, URL) throws -> Void
    ) throws -> URL {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer { if didAccess { sourceURL.stopAccessingSecurityScopedResource() } }

        let original = try importedOriginal(of: sourceURL)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let ext = sourceURL.pathExtension.isEmpty ? "wav" : sourceURL.pathExtension.lowercased()
        let destination = directory.appendingPathComponent("recording").appendingPathExtension(ext)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        let before = sourceVersion(of: original)
        try copyFile(original, destination)
        // Before the re-check below, whose cleanup has to be able to remove the copy (F804).
        unlockLibraryCopy(at: destination)
        // Re-stating the source costs one `stat` — and it catches exactly the case the watched
        // folder's settle window cannot: a writer that paused longer than that window and then
        // resumed, leaving a copy that is a prefix of the real recording (F326). Both reads go to
        // the file system: through the URL's resource-value cache the second returned the first's
        // values, and this check did not fire (F698). Both read the recording, not a link or an
        // alias to it, whose own size and date do not move when the recording grows (F494, F705).
        if let before, let after = sourceVersion(of: original), after != before {
            try? FileManager.default.removeItem(at: destination)
            throw ImportError.sourceChangedDuringCopy
        }
        return destination
    }

    /// Clears Finder's Locked flag (`uchg`) and the append-only flag (`uappnd`) on the copy an import
    /// has just made in the library (F804). `copyItem` carries both over from the user's file, and a
    /// file with either set cannot be removed: Delete Meeting kept the meeting as one that "could not
    /// have its recording removed", and Shrink reported a file it could not remove on every retry.
    ///
    /// The app's call, because the library's copy is the app's own file: the app decides when it is
    /// replaced or deleted, and a lock carried onto it protects nothing of the user's — their
    /// recording is the file they imported, which is never touched and keeps its lock. Best effort:
    /// the owner can always clear these two flags, and a copy that somehow kept them is no worse off
    /// than every import was before. The same clearing runs when a delete or a Shrink removes a copy
    /// an earlier build imported locked (`MeetingStore.clearUserFlags`, F943).
    nonisolated private static func unlockLibraryCopy(at url: URL) {
        MeetingStore.clearUserFlags(at: url)
    }

    /// The recording an import copies: the file itself, or the recording a symbolic link or a Finder
    /// alias points to (F494, F705). The copy reads it, and both free-space checks measure it.
    ///
    /// A symbolic link: `copyItem` copies a link as a link, so the library held a pointer to the
    /// user's file — unplayable once they deleted the original or ejected its drive, and skipped by
    /// backups, which take regular files only (F494). A Finder alias is a regular file holding a
    /// bookmark, so resolving links never touched it, and `copyItem` copied its kilobyte of bookmark
    /// bytes as the "recording": a meeting with no audio in it (F705). `URL(resolvingAliasFileAt:)`
    /// resolves it — through an alias to an alias, or to a link, as measured on this Mac — and throws
    /// when the original cannot be found. `.withoutUI` and `.withoutMounting`, because an import must
    /// not put up a dialog or mount a volume on its own; an original on a drive that is not connected
    /// is refused and said, as a dangling link is.
    nonisolated static func importedOriginal(of url: URL) throws -> URL {
        let original = url.resolvingSymlinksInPath()
        // Still a link once resolved means it points at nothing that exists — copied, it became a
        // meeting with no audio in it.
        if (try? FileManager.default.attributesOfItem(atPath: original.path))?[.type] as? FileAttributeType
            == .typeSymbolicLink {
            throw ImportError.linkTargetMissing
        }
        // `isAliasFile` is also true of a symbolic link, and none is left at this point.
        guard (try? original.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == true else {
            return original
        }
        let target: URL
        do {
            target = try URL(resolvingAliasFileAt: original, options: [.withoutUI, .withoutMounting])
                .resolvingSymlinksInPath()
        } catch {
            throw ImportError.linkTargetMissing
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
              (try? target.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile != true else {
            // Gone since it resolved, a link to nothing, or an alias that still names an alias:
            // whichever, there is no recording here to copy.
            throw ImportError.linkTargetMissing
        }
        if isDirectory.boolValue { throw ImportError.aliasToFolder }
        return target
    }

    /// What the importer refuses on the file's own merits.
    enum ImportError: LocalizedError {
        case sourceChangedDuringCopy
        /// A symbolic link or a Finder alias whose original does not exist — moved, deleted, or on a
        /// drive that is not connected (F494, F705).
        case linkTargetMissing
        /// A Finder alias to a folder, which a name like `interviews.m4a` lets through intake (F705).
        case aliasToFolder

        var errorDescription: String? {
            switch self {
            case .sourceChangedDuringCopy:
                return "it was still being written while it was copied."
            case .linkTargetMissing:
                return "it is a link to a file that cannot be found. The original may have been moved or deleted, or be on a drive that is not connected."
            case .aliasToFolder:
                return "it is an alias to a folder, not to a recording."
            }
        }

        /// What happens next, which depends on who handed the file over (F551). The description
        /// used to promise "It will be imported once it is finished" on every path, and only the
        /// watched folder keeps that promise; nothing retries a file the user chose themselves.
        func nextStep(for origin: ImportOrigin) -> String? {
            switch self {
            case .sourceChangedDuringCopy:
                switch origin {
                case .watchedFolder: return "It will be imported once it is finished."
                case .user: return "Try again once it has finished."
                }
            case .linkTargetMissing, .aliasToFolder:
                return nil
            }
        }
    }

    /// The file's size and modification date as the file system reports them at this moment.
    ///
    /// Read with `attributesOfItem(atPath:)`, not `url.resourceValues(forKeys:)`: Foundation caches
    /// resource values on the URL object, and nothing clears that cache on the detached task the
    /// import runs on, so the second of `copyImportedRecording`'s two reads returned the first one's
    /// values and the re-check could never see a change (F698 — measured: a 4-byte file grown to 34
    /// bytes still read as 4 through the same `URL`, on the main thread and on a detached thread).
    nonisolated private static func sourceVersion(of url: URL) -> WatchedFolderInbox.Version? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        return WatchedFolderInbox.Version(size: size, modified: modified)
    }

    nonisolated static func loadDuration(of url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        let seconds = duration.seconds
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    /// Meetings that have audio on disk but no transcript yet — the queue candidates (F185). Not one
    /// whose finished result is held for the conflict banner (F987, round 2): the list's copy of it
    /// still reads `.recorded`, and its transcript is done, only not saved.
    var readyToTranscribeMeetings: [MeetingRecord] {
        store.meetings.filter { $0.status == .recorded && !$0.recordingPath.isEmpty && !isResultHeld($0.id) }
    }

    /// Queues every ready meeting for transcription in one action (F185). Each goes through the normal
    /// `beginTranscription` path, so the engine/settings snapshot, the install guards, and the existing
    /// one-at-a-time queue all still apply — this only saves the user pressing Transcribe once per
    /// meeting, which is tedious after a bulk import.
    @discardableResult
    func beginTranscriptionForAllReady() -> Int {
        // Guarded here as well as in `beginTranscription`, so the returned count cannot claim work
        // that was never started — the caller reports this number to the user (F187).
        guard libraryAcceptsChanges("Transcription") else { return 0 }
        let ready = readyToTranscribeMeetings
        for meeting in ready {
            beginTranscription(id: meeting.id)
        }
        return ready.count
    }

    /// Requests transcription for a meeting. While another transcription, an auxiliary engine run
    /// (second opinion, segment re-run, speaker analysis), Quick Dictation or a Whisper/Qwen install
    /// holds the models, the job waits in the queue and starts on its own when that work ends (F470,
    /// F582).
    func beginTranscription(id: UUID) {
        // F582: a recognition install used to be refused here with an alert, and no installer's
        // epilogue pumped the queue, so the meeting stayed `.recorded` until the user noticed. It
        // queues now; `pumpTranscriptionQueue` holds it until the install ends, and every install's
        // epilogue (`launchInstall`) pumps.
        //
        // F470: Quick Dictation and an auxiliary engine run used to be refused here with an alert,
        // and every automatic caller — Stop & Transcribe, file, link and watched-folder imports —
        // then left the new meeting `.recorded` with nothing to retry it. They queue instead:
        // `pumpTranscriptionQueue` holds the job while either is running, which is still F140's
        // guarantee that no normal run starts atop an auxiliary one, and each of them pumps the
        // queue when it ends (`endAuxiliaryEngineRun`, `resumeTranscriptionQueue`).
        //
        // Must precede the enqueue: the model can run for minutes, and the `store.update` that stores
        // the transcript is refused while the library is read-only, so the whole run would be thrown
        // away in silence (F187).
        guard libraryAcceptsChanges("Transcription") else { return }
        // F987, round 2: refused here, not only by the two buttons, so no caller — Transcribe N Ready
        // Meetings, a status card, an import — starts a second run of a meeting whose finished result
        // is held for the conflict banner and not yet saved.
        guard !isResultHeld(id) else {
            alertMessage = Self.heldResultNotSavedYet
            return
        }
        refreshRuntime()
        let settings = MeetingTranscriptionSelection(
            engine: selectedEngine,
            language: selectedLanguage
        )
        // F582: the engine being installed right now counts — the job waits for that install
        // rather than being told to install what is already installing. If the install then fails,
        // `resumeTranscriptionQueueAfterInstall` hands the meeting back rather than running it.
        let engineIsInstalled = settings.engine == .qwenBalanced
            ? isQwenInstalled || isInstallingQwenRuntime
            : isRuntimeInstalled || isInstallingRuntime
        guard engineIsInstalled else {
            // F262: one message for all three gates. The per-engine "install this runtime" strings
            // are still right when nothing else is installed, but they cannot say "…and the other
            // engine you just installed is available", which is the case that confused users.
            alertMessage = TranscriptionEngineAvailability.unavailableMessage(
                selected: settings.engine,
                isWhisperInstalled: isRuntimeInstalled,
                isQwenInstalled: isQwenInstalled
            )
            return
        }
        guard transcription.enqueue(id) else { return }
        transcriptionSettings.snapshot(settings, for: id)
        pumpTranscriptionQueue()
    }

    /// Transcribes a meeting that already has a transcript again, replacing it (F515). A completed
    /// meeting had no way to reach `beginTranscription` — the only Transcribe button shows for
    /// `.recorded` and `.failed` — though F420's lost timestamps come back only this way and three
    /// notices say "transcribe again". The confirmation that it replaces edits is the view's.
    func transcribeAgain(id: UUID) {
        beginTranscription(id: id)
    }

    /// Why Transcribe Again cannot run for this meeting now, or nil. Only what `beginTranscription`
    /// cannot already say in an alert: a read-only library, and a meeting already being transcribed
    /// or already waiting to be.
    ///
    /// The waiting case (F602) is its own sentence because it is not the `.processing` one: a
    /// queued Transcribe Again leaves a completed meeting `.completed` until its run starts, so the
    /// status said nothing, and `beginTranscription` answers a second request for a queued id with
    /// a silent `enqueue == false`.
    func transcribeAgainBlockedReason(for id: UUID) -> String? {
        if let readOnly = libraryReadOnlyFootnote { return readOnly }
        guard let meeting = store.meeting(id: id) else { return "This meeting no longer exists." }
        // The active id too (F987): a run whose `.processing` write is held for the banner (F935)
        // leaves the list's status as it was.
        if meeting.status == .processing || transcription.activeID == id {
            return "This meeting is already being transcribed."
        }
        if isQueuedForTranscription(id) { return Self.transcribeAgainAlreadyQueued }
        // F987: a result held for the conflict banner's answer (F885) has not reached the list, so
        // the meeting reads as settled; running again would start a second transcription of a
        // meeting whose last one is not even saved.
        if isResultHeld(id) { return Self.heldResultNotSavedYet }
        return nil
    }

    /// Why Transcribe Again is unavailable for a meeting that is already waiting in the queue (F602).
    /// Names the control that undoes it, because that control is on the meeting's page.
    static let transcribeAgainAlreadyQueued =
        "This meeting is already queued to be transcribed again. Use Remove on its page to take it out of the queue."

    /// Whether something WhisperMeet finished for this meeting is waiting for the conflict banner's
    /// answer before it is saved (F885, F987). The list's copy has not changed while it waits.
    func isResultHeld(_ id: UUID) -> Bool {
        store.heldResultCount(for: id) > 0
    }

    /// Why Transcribe Again is unavailable while a result for the meeting is held (F987).
    static let heldResultNotSavedYet =
        "This meeting's latest result is not saved yet. Choose Keep My Edit or Use the Other Copy at the top of the window first."

    /// The status card's line for a meeting whose result is held (F987). Names the banner's own two
    /// buttons, either of which saves it (`MeetingStore.ConflictOffer`'s held-results sentence).
    static let heldResultCardDetailWritable =
        "What WhisperMeet finished for this meeting is waiting to be saved. Choose Keep My Edit or Use the Other Copy at the top of the window; either saves it."

    /// The same line in a library that cannot be written, where the banner says the held work
    /// "cannot be saved while the library cannot be written" (F987, round 2).
    static let heldResultCardDetailReadOnly =
        "What WhisperMeet finished for this meeting cannot be saved while the library cannot be written."

    /// The status card's line now, decided as the banner decides its own held-results sentence
    /// (`MeetingStore`'s `libraryWritable: !isDegraded && !isRestoringLibrary`).
    var heldResultCardDetail: String {
        !store.isDegraded && !store.isRestoringLibrary
            ? Self.heldResultCardDetailWritable
            : Self.heldResultCardDetailReadOnly
    }

    /// Whether a meeting's page draws its status card (F602). Every meeting that is not settled has
    /// one — and a `.completed` meeting too while a Transcribe Again waits in the queue, because
    /// queuing does not change its status and the card is the only place that says "Queued", says
    /// what the job is waiting for, and holds Remove (the sole UI caller of `cancelTranscription`).
    /// Gating the card on status alone is what hid that job.
    ///
    /// And while a result for it is held for the conflict banner's answer (F987), which leaves the
    /// list's copy as it was: the card is where the page says the work is done but not yet saved. For
    /// the same reason, while its run is active: when the held write is the run's own `.processing`
    /// (F935), the list still reads as before the run started.
    func showsTranscriptionStatusCard(for meeting: MeetingRecord) -> Bool {
        meeting.status != .completed || isQueuedForTranscription(meeting.id)
            || transcription.activeID == meeting.id || isResultHeld(meeting.id)
    }

    /// The card's second line for a queued meeting (F602): what it is waiting for and, when the
    /// meeting already has a transcript, what happens when the wait ends — the new transcript
    /// replaces this one, including edits made while it waits, which the confirmation that queued it
    /// could not have known about.
    func queuedStatusDetail(for meeting: MeetingRecord) -> String {
        guard meeting.status == .completed else { return queuedTranscriptionWaitMessage }
        return queuedTranscriptionWaitMessage + " " + Self.queuedTranscribeAgainReplaces
    }

    /// What a queued Transcribe Again will do to the transcript it sits on (F602).
    static let queuedTranscribeAgainReplaces =
        "It will replace this transcript, including any edits made before it starts."

    /// Starts a transcription that queued while Quick Dictation was active (F470). AppEntry calls it
    /// from `DictationController`'s activity-ended hook; with nothing waiting it does nothing.
    func resumeTranscriptionQueue() {
        pumpTranscriptionQueue()
    }

    /// The queue's half of every model install's epilogue — success, failure or cancel (F582),
    /// called by `launchInstall` once the install's flag is cleared.
    ///
    /// A waiting job whose engine is still not installed goes back to Transcribe instead of
    /// starting: it could only fail with "not installed", and that alert would replace the one
    /// saying why the install failed. It waited because `beginTranscription` let it wait for an
    /// install of its engine; this is where that promise is settled either way.
    func resumeTranscriptionQueueAfterInstall() {
        for id in transcription.pending {
            guard let engine = transcriptionSettings.selection(for: id)?.engine else { continue }
            let installed = engine == .qwenBalanced ? isQwenInstalled : isRuntimeInstalled
            if !installed { cancelTranscription(id: id) }
        }
        pumpTranscriptionQueue()
    }

    /// What a queued meeting is waiting for, for its status card (F470). Read from whatever is
    /// actually holding the queue, so a meeting queued behind a second opinion does not say it is
    /// waiting for a transcription that is not running.
    var queuedTranscriptionWaitMessage: String {
        if hasActiveTranscription { return "Waiting for the current transcription to finish." }
        if isInstallingRecognitionRuntime { return "Waiting for the model installation to finish." }
        if secondOpinionRunningID != nil { return "Waiting for the second opinion to finish." }
        if diarizationRunningID != nil { return "Waiting for speaker analysis to finish." }
        // The third and last holder of the auxiliary flag.
        if isRunningAuxiliaryEngine { return "Waiting for the segment re-run to finish." }
        if isDictationActive() { return "Waiting for Quick Dictation to finish." }
        if let shrinking = shrinkRunningID, transcription.pending.first == shrinking {
            return "Waiting for Shrink to finish with this meeting."
        }
        return "Waiting to start."
    }

    /// The one epilogue of every auxiliary engine run — second opinion, segment re-run, speaker
    /// analysis: release the engine, start whatever queued behind it (F470), and rewarm dictation
    /// only when no meeting transcription took the engine next.
    private func endAuxiliaryEngineRun() {
        isRunningAuxiliaryEngine = false
        pumpTranscriptionQueue()
        if !hasActiveTranscription { warmIdleDictationRecognition() }
    }

    /// Starts the next queued transcription if nothing is running. A queued job also waits while an
    /// auxiliary engine run or Quick Dictation holds the models (F470): starting it atop an auxiliary
    /// run is what F140 forbids, and during dictation `executeEngine` would refuse it with
    /// `EngineAdmissionError.dictationActive`, which fails the meeting instead of leaving it queued.
    /// And while a Whisper or Qwen install runs (F582), whose script moves and deletes the very
    /// runtime the job would execute; the install's epilogue pumps.
    private func pumpTranscriptionQueue() {
        // The restore check is an additional refusal beside `libraryRestoreBlockedReason`, which
        // should already have kept the queue empty (F583): if that reason is ever wrong somewhere,
        // the job waits for `endLibraryRestore()` instead of running into a hold that refuses its
        // every write.
        guard !isRunningAuxiliaryEngine, !isDictationActive(), !store.isRestoringLibrary,
              !isInstallingRecognitionRuntime else { return }
        // F1028: and while Shrink is replacing the recording of the meeting next in line, which would otherwise hand the
        // engine the file Shrink is about to delete. Shrink's end pumps the queue (`shrinkOne`).
        if let shrinking = shrinkRunningID, transcription.pending.first == shrinking { return }
        guard let next = transcription.startNext() else { return }
        // A pending id never has a live task (tasks exist only for the active job and are cleared
        // before finishActive), so this holds by construction — asserted rather than guarded, so a
        // future regression can never strand the active slot with no task.
        assert(transcriptionTasks[next] == nil, "pending transcription unexpectedly had a task")
        let task = Task {
            await performTranscription(id: next)
            transcriptionTasks[next] = nil
            transcriptionSettings.remove(next)
            transcription.finishActive()
            pumpTranscriptionQueue()
            if !hasActiveTranscription, !isRunningAuxiliaryEngine {
                warmIdleDictationRecognition()
            }
        }
        transcriptionTasks[next] = task
    }

    func cancelTranscription(id: UUID) {
        // A waiting job is just dropped; an active job is cancelled and its task completion frees
        // the slot and starts the next one.
        if transcription.isPending(id) {
            transcription.remove(id)
            transcriptionSettings.remove(id)
            return
        }
        if transcription.activeID == id {
            transcriptionTasks[id]?.cancel()
        }
    }


    /// Deletes a whole selection in a single index write, then stops every job that belongs to a
    /// meeting that is gone: its transcription, its summary, and a second opinion, segment re-run or
    /// speaker analysis running on it (F512). Their results could never be shown, and each holds a
    /// slot while it runs — the summary slot, or the engine every queued transcription waits behind.
    ///
    /// Whether a meeting is gone is asked of the store once it has answered, not assumed from the
    /// request (F666). This used to stop the jobs of every requested id before the store was asked,
    /// so a delete that did not happen — a folder that could not be removed (F146), a library
    /// refusing edits (read-only, F187; a restore in progress; or a conflict offer outstanding), a
    /// save that failed or lost to another running copy (F451, F642) — still threw away the running
    /// job of a meeting that was still listed, and where the library took the write, a cancelled
    /// transcription was saved onto it as "cancelled".
    ///
    /// Gone is an id `store.delete` returns, or one asked for that a writable library no longer lists
    /// (`isNoLongerListed`; a read-only one lists nothing for certain, F732). The
    /// second is what a lost race can leave: the store re-reads the library, and when the other copy
    /// had deleted the same meeting it is gone from this one too, along with its detail view, which
    /// holds every Cancel for its jobs. Not gone is a row the conflict offer can bring back
    /// (`conflictOffer.delta`, or `unsavedNew`, which either answer saves). A row whose folder could
    /// not be removed, when the save putting it back then lost a race (F642), is usually listed again
    /// at once since F667; only if that save loses too is it unlisted and held by the offer.
    ///
    /// Stopping after the delete changes nothing for the ids that did go: each cancel only signals its
    /// task, whose epilogue runs later either way, and a queued job is dropped in this same turn.
    ///
    /// Returns the meetings that are gone, so the delete dialog deselects only those and a refused
    /// delete leaves its meeting open (F714). A stale requested id that was already unlisted is gone
    /// too, and deselecting it is right.
    @discardableResult
    func deleteMeetings(ids: [UUID]) -> Set<UUID> {
        let removed = store.delete(ids: ids)
        let gone = Set(removed).union(ids.filter(isNoLongerListed))
        stopJobs(ofMeetingsGone: gone)
        // F1000 round 2: a deleted meeting's held proposals go with it.
        for id in gone { heldProposals.removeValue(forKey: id) }
        return gone
    }

    /// Stops the jobs of meetings a conflict re-read no longer lists (F713). Any mutator's lost race
    /// re-reads the library — a rename, a tag, a pin, a result's save, the debounced flush — and when
    /// the other copy had deleted a meeting whose job is running, the meeting left the list with its
    /// detail view, which holds every Cancel, and the job held the engine or the summary slot until it
    /// ended on its own with a result nothing could save. Called by the store after every re-read
    /// (`MeetingStore.afterConflictReread`); the same rule as `deleteMeetings`' own.
    func stopJobsOfMeetingsNoLongerListed() {
        var running = Set(transcription.pending)
        if let active = transcription.activeID { running.insert(active) }
        running.formUnion(summarizationTasks.keys)
        let auxiliary: [UUID?] = [
            secondOpinionRunningID, segmentReTranscriptionRunningID, diarizationRunningID,
            glossaryCorrectionRun?.meetingID,
        ]
        running.formUnion(auxiliary.compactMap { $0 })
        stopJobs(ofMeetingsGone: running.filter(isNoLongerListed))
        // F1000 round 2: and a meeting the re-read no longer lists loses its held proposals.
        for id in heldProposals.keys where isNoLongerListed(id) { heldProposals.removeValue(forKey: id) }
    }

    /// Whether a meeting has left the library, as far as its jobs are concerned (F666, F713): not
    /// listed, and not a row the conflict offer can bring back (`conflictOffer.delta`, or `unsavedNew`,
    /// which either answer saves). Never while the library is read-only: an index that did not load
    /// lists nothing for certain, so an unlisted meeting there is not a deleted one, and its job is
    /// left to finish (F187) — a deferral the next writable load resolves, where stopping it could not
    /// be undone.
    private func isNoLongerListed(_ id: UUID) -> Bool {
        guard !store.isDegraded, store.meeting(id: id) == nil else { return false }
        let offer = store.conflictOffer
        return !((offer?.delta ?? []) + (offer?.unsavedNew ?? [])).contains { $0.id == id }
    }

    /// Stops every job that belongs to one of `gone`: its transcription, its summary, and a second
    /// opinion, segment re-run, speaker analysis or Correct Toward Vocabulary pass running on it
    /// (F512, F715). Each cancel only signals its task, and a queued transcription is dropped.
    private func stopJobs(ofMeetingsGone gone: Set<UUID>) {
        for id in gone {
            cancelTranscription(id: id)
            cancelSummarization(id: id)
        }
        if let running = secondOpinionRunningID, gone.contains(running) { cancelSecondOpinion() }
        if let running = segmentReTranscriptionRunningID, gone.contains(running) { cancelSegmentReTranscription() }
        if let running = diarizationRunningID, gone.contains(running) { cancelSpeakerDiarization() }
        if let running = glossaryCorrectionRun?.meetingID, gone.contains(running) { cancelGlossaryCorrections() }
    }

    /// Why a stored Local engine cannot summarize on this Mac (F566), shown by Summarize and by the
    /// Summary section (F784). Choosing Claude sends the transcript to Anthropic, so it says so.
    nonisolated static let localSummariesUnsupportedMessage = "Local summaries require an Apple-silicon Mac. "
        + "To use Claude instead, choose it in Settings: the transcript is then sent to Anthropic."

    /// The line a meeting's Summary section shows while it has no summary and Summarize cannot
    /// work as things stand, or nil when it can (F784).
    var summaryUnavailableHint: String? {
        switch summarizationEngine {
        case .local:
            guard !isSummarizerInstalled else { return nil }
            // On a Mac that cannot run the local model, Settings has no install to point at, so the
            // section says why — the same sentence Summarize gives when pressed (F566). Until F784
            // the view gated its hint on Apple silicon and showed nothing at all here.
            return localSummariesSupported
                ? "Install the local summarization model in Settings to turn this transcript into a summary, key points, and action items — privately, on this Mac."
                : Self.localSummariesUnsupportedMessage
        case .claude:
            guard !hasClaudeAPIKey else { return nil }
            return "Add a Claude API key in Settings to turn this transcript into a summary, key points, and action items."
        }
    }

    /// - Parameter cloudUploadConfirmed: The product spec's "an explicit, confirmed Summarize
    ///   press" for the `.claude` engine (F499). Until now that confirmation lived only in
    ///   `ContentView`'s `confirmSummarize` alert — a `switch` inside one button closure — so
    ///   `AppModel.summarize` itself would upload to Claude whenever a key existed, with no
    ///   confirmation parameter of its own. Defaults to `false`, so any caller that does not
    ///   explicitly thread the user's confirmation through is refused for `.claude` rather than
    ///   silently uploading; it is never consulted for `.local`, which uploads nothing.
    func summarize(
        id: UUID, style: SummaryStyle = .balanced, template: MeetingTemplate = .general,
        cloudUploadConfirmed: Bool = false
    ) {
        guard summarizationTasks[id] == nil else { return }
        // Ahead of the per-engine preconditions, so a read-only library is reported as the real
        // blocker rather than a missing model or key — and, for Claude, before an API call is spent
        // on a summary the store would then refuse to save (F187).
        guard libraryAcceptsChanges("Summarization") else { return }
        let engine = summarizationEngine
        // Honest per-engine preconditions: local needs its model installed (offer to install rather
        // than fail, or on a Mac that cannot run it say so — F566); Claude needs a confirmed upload
        // and a saved key. Neither uploads anything for `.local` (F164).
        let apiKey: String
        switch engine {
        case .local:
            guard isSummarizerModelInstalled() else {
                // F566: on a Mac that cannot run the local summarizer, "install the model in
                // Settings" names a button Settings does not have there, so say why instead. Only
                // the wording depends on the architecture, not whether a summary starts: a check
                // ahead of this guard would make every test that stubs the model as installed
                // depend on the host's architecture through the init parameter's default.
                alertMessage = localSummariesSupported
                    ? ErrorPresentation.readable(SummarizerError.modelNotInstalled)
                    : Self.localSummariesUnsupportedMessage
                return
            }
            apiKey = ""
        case .claude:
            // F499: the gate itself, ahead of the (pre-existing, already-tested) key check — a
            // future caller (batch summarize, a menu command, auto-summarize) cannot upload a
            // transcript just by reaching this method with a key already saved.
            guard cloudUploadConfirmed else {
                alertMessage = "Summarizing with Claude sends the transcript to Anthropic and needs "
                    + "confirmation first. Nothing was sent."
                return
            }
            guard let key = claudeKeyStore.read() else {
                alertMessage = ErrorPresentation.readable(SummarizerError.missingAPIKey)
                return
            }
            apiKey = key
        }
        guard activeSummarizationID == nil else {
            alertMessage = "Another meeting is being summarized. Try again when it finishes."
            return
        }
        guard let meeting = store.meeting(id: id) else { return }

        activeSummarizationID = id
        let transcript = meeting.transcriptText
        let language = meeting.languageCode
        let task = Task {
            await performSummarization(
                id: id, engine: engine, apiKey: apiKey,
                transcript: transcript, language: language, style: style, template: template
            )
            summarizationTasks[id] = nil
            activeSummarizationID = nil
        }
        summarizationTasks[id] = task
    }

    /// Stops a meeting's summary (F512). Cancelling the task stops the local helper's process group
    /// or the Claude request; the meeting keeps whatever summary it had, nothing is said, and the
    /// task's own epilogue frees the slot for the next Summarize or Ask answer.
    func cancelSummarization(id: UUID) {
        summarizationTasks[id]?.cancel()
    }

    func performSummarization(
        id: UUID,
        engine: SummarizationEngine,
        apiKey: String,
        transcript: String,
        language: String?,
        style: SummaryStyle,
        template: MeetingTemplate = .general
    ) async {
        let summarizer = makeSummarizer(engine, apiKey)
        // F249: a summarization model never reads the `MM:SS  ` prefix that
        // `TranscriptFormatter.timestamped` puts on every line for the transcript VIEW, but it pays
        // for them — measured with the local model's own tokenizer at 7,278 of 30,784 prompt tokens
        // (23.6%) on the largest meeting in this library, and 6,004 of 14,014 (42.8%) on another.
        // That is prefill time on the local engine and input-token cost on the Claude engine, spent
        // on digits the summary cannot use. Stripping happens here because `performSummarization` is
        // the one choke point every caller passes through on the way to `makeSummarizer`, so a new
        // entry point cannot skip it.
        //
        // Only when timed segments actually back the text. Without them a leading clock-like token
        // ("3:00 PM", or a standup moved to "12:30") is prose the user typed, not a line prefix —
        // the same rule `TranscriptExporter.render` already applies for `.plainText` (F42). This
        // read is deliberately separate from the F177 one below, which stays after the await so its
        // evidence resolution keeps reading the segments as they are when it runs.
        let promptSegments = store.meeting(id: id)?.segments ?? []
        let prompt = promptSegments.isEmpty
            ? transcript
            : TranscriptFormatter.stripTimestamps(transcript)
        do {
            let summary = try await summarizer.summarize(
                transcript: prompt, language: language, style: style, template: template
            )
            // F177: link each action item to its best supporting transcript segment (quote + timestamp)
            // locally, from the stored segments — no extra model call, nothing leaves this Mac.
            //
            // F455: from the transcript as the user left it. A hand edit never touches the stored
            // segments, so resolving against them quoted a line the user had deleted, or the
            // mis-hearing they had corrected, under a summary written from the edited text.
            //
            // F919: Ask's passages, which are those same lines whenever there are segments, and a
            // segment-less transcript's sentences (untimed) when there are none (F839) — where
            // `effectiveSegments` read nothing, so no item had a quote.
            let segments = store.meeting(id: id).map {
                EditedTranscript.searchablePassages(transcriptText: $0.transcriptText, segments: $0.segments)
            } ?? []
            var resolved = summary
            resolved.actionItems = ActionItemEvidence.resolved(summary.actionItems, segments: segments)
            // A result (F662): saved even while a conflict banner is up, and into the offered copy.
            store.update(id: id, as: .result) { meeting in
                // F307: `$0.summary = resolved` replaced the whole struct, and `ActionItem` holds
                // three fields the model never produces and the user does — `done`, `owner`, `due`,
                // the last two documented "Optional, user-entered". So re-summarizing to try a
                // different style or template, which is the reason those controls exist, cleared
                // every tick and every owner. Nothing warned and nothing failed.
                //
                // The previous items are read HERE rather than before the await: this runs after a
                // model call that takes seconds, and the user can tick something off while it does.
                // Reading them earlier would merge against a stale list and lose exactly the edit
                // they just made.
                var merged = resolved
                merged.actionItems = ActionItemMerge.carryingUserEdits(
                    from: meeting.summary?.actionItems ?? [], onto: resolved.actionItems
                )
                meeting.summary = merged
                // F838: of the text this summary was written from, which a later edit can leave.
                meeting.summaryTranscriptDigest = MeetingRecord.transcriptDigest(transcript)
                // "Original language only" advisory for summaries (F467 Part 2), the same
                // structural net F32's `languageWarning` is for transcripts. Always recomputed
                // against THIS summary, never left over from a previous one — a re-summarize that
                // now agrees with the transcript must clear a warning an earlier attempt set.
                meeting.summaryLanguageWarning = LanguageConsistency.summaryMismatchWarning(
                    transcript: transcript, summary: merged
                )
            }
        } catch is CancellationError {
            // The user cancelled (or the app is tearing down); leave the meeting unchanged, no alert.
        } catch where Task.isCancelled {
            // The same, reported another way (F512): URLSession fails a cancelled request with
            // `URLError(.cancelled)`, which `ClaudeSummarizer` wraps as `requestFailed`.
        } catch {
            alertMessage = ErrorPresentation.readable(error)
        }
    }

    /// Edits one action item on a meeting's summary — its done state, owner, or due — and persists the
    /// change to the index (F177). An out-of-range index or a meeting without a summary is a safe no-op.
    /// Changes one action item. With `text`, the item the change was made for is the one with that text (F1056): an
    /// item has no identity of its own, and a re-summarize while a card held typing moved or replaced the items, so a
    /// write by position landed on whatever item then sat in the card's slot. The item at `index` when its text still
    /// matches, else the first item with that text, else none — an item the re-summarize dropped takes nothing.
    func updateActionItem(at index: Int, expecting text: String? = nil, for id: UUID, _ mutation: @escaping (inout ActionItem) -> Void) {
        store.update(id: id) { record in
            guard let items = record.summary?.actionItems else { return }
            let target: Int?
            if let text {
                target = items.indices.contains(index) && items[index].text == text
                    ? index : items.firstIndex { $0.text == text }
            } else {
                target = items.indices.contains(index) ? index : nil
            }
            guard let target else { return }
            mutation(&record.summary!.actionItems[target])
        }
    }

    // MARK: - The summary's coverage note (F437)

    /// The check behind `unmentionedSummaryTerms(for:)`. Injectable so a test can see where it runs;
    /// defaults to the core's.
    var summaryCoverageCheck: @Sendable (SummaryCoverageInput) -> [String] = { input in
        SummaryCoverage.unmentioned(in: input.summary, transcript: input.transcript, terms: input.terms)
    }

    /// The vocabulary terms a meeting's transcript mentions and its summary does not (F245), for the
    /// note under the summary — worked out on a background thread (F437).
    ///
    /// It searches the whole transcript once per vocabulary term, so it cannot run where a render
    /// reaches it. It used to run in the view body: every Notes keystroke, every keystroke in the
    /// transcript's Edit view and every progress update the model published froze the window —
    /// about 1.3 s for 105 terms over an hour's transcript, measured at -O before the core was made
    /// to prepare the transcript once (47 ms after). The view now asks from `.task(id:)` keyed on
    /// the input, so this runs once per change of the summary, the transcript or the vocabulary,
    /// and none of the searching happens on the main thread.
    func unmentionedSummaryTerms(for input: SummaryCoverageInput) async -> [String] {
        let check = summaryCoverageCheck
        return await Task.detached(priority: .userInitiated) { check(input) }.value
    }

    // MARK: - Correct Toward Vocabulary (F82, F536)

    /// A Correct Toward Vocabulary pass in progress, and how far through the transcript it is.
    struct GlossaryCorrectionRun: Equatable {
        let meetingID: UUID
        var fractionDone: Double
    }

    /// Non-nil while a pass runs; the meeting's status line shows its progress and a Cancel button.
    @Published private(set) var glossaryCorrectionRun: GlossaryCorrectionRun?
    private var glossaryCorrectionCancellation: GlossaryPassCancellation?

    /// What one pass is given.
    struct GlossaryCorrectionInput: Sendable {
        let vocabulary: [String]
        let segments: [TranscriptSegment]
        let evidence: CJKWordEvidence
    }

    /// The pass itself, injectable in the F47 shape; the core's by default. Runs on a background
    /// queue: it takes whether to stop and where to report progress, and returns nil if stopped.
    var glossaryCorrectionPass: @Sendable (
        GlossaryCorrectionInput, _ isCancelled: @escaping @Sendable () -> Bool,
        _ progress: @escaping @Sendable (Double) -> Void
    ) -> [GlossaryCorrection]? = { input, isCancelled, progress in
        GlossaryCorrector.corrections(
            vocabulary: input.vocabulary, segments: input.segments, evidence: input.evidence,
            isCancelled: isCancelled, progress: progress
        )
    }

    /// Proposed spelling corrections toward the user's vocabulary for a meeting's transcript (F82).
    /// Read-only — computes over the stored segments; the user reviews before any apply.
    ///
    /// Off the main actor, with progress and Cancel (F536). It ran synchronously from the Improve
    /// menu, with the app not responding throughout — about 136 s at the 5,000-term cap by the round-2
    /// sweep's measurement.
    /// Returns nil when cancelled, or when a pass is already running.
    func proposeGlossaryCorrections(for id: UUID) async -> [GlossaryCorrection]? {
        guard glossaryCorrectionRun == nil, let meeting = store.meeting(id: id) else { return nil }
        // F874: the menu greys this for an edited transcript; refused here too, so no other caller
        // can propose against lines that no longer describe the text.
        guard !store.isTranscriptEdited(meeting) else {
            alertMessage = Self.improveToolRefusedForEdits
            return nil
        }
        // Local matching, not a prompt: it must see EVERY stored term, so it stays on the full list (F187).
        let input = GlossaryCorrectionInput(
            vocabulary: store.vocabulary, segments: meeting.segments, evidence: cjkWordEvidence
        )
        let cancellation = GlossaryPassCancellation()
        glossaryCorrectionCancellation = cancellation
        glossaryCorrectionRun = GlossaryCorrectionRun(meetingID: id, fractionDone: 0)
        defer {
            glossaryCorrectionRun = nil
            glossaryCorrectionCancellation = nil
        }
        let pass = glossaryCorrectionPass
        // A GCD queue rather than a detached task: the pass fans out with `concurrentPerform` and
        // blocks its calling thread until done, which must not be a cooperative-pool thread.
        let proposals: [GlossaryCorrection]? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = pass(input, { cancellation.isCancelled }, { fraction in
                    Task { @MainActor [weak self] in self?.noteGlossaryProgress(fraction, for: id) }
                })
                continuation.resume(returning: result)
            }
        }
        guard !cancellation.isCancelled else { return nil }
        // The pass worked on a copy, and the window stayed usable while it ran. A proposal is a line
        // number and a phrase, so if a line was removed or edited meanwhile, a proposal for one line
        // would be applied to another (the review of F536 watched a ticked proposal rewrite the line
        // the user had left unticked). Offer nothing rather than something aimed at the old lines.
        guard store.meeting(id: id)?.segments == input.segments else {
            alertMessage = Self.transcriptChangedDuringCorrectionMessage
            return nil
        }
        // And each row carries its line, so a change after this point skips it at Apply (F971).
        return proposals.map { GlossaryCorrector.proposing($0, on: input.segments) }
    }

    static let transcriptChangedDuringCorrectionMessage =
        "The transcript changed while it was being checked against your vocabulary, so nothing is proposed. Choose Correct Toward Vocabulary again."

    /// What Apply says when it skipped reviewed corrections because their lines changed after they
    /// were proposed (F971), in the shape of `transcriptChangedDuringCorrectionMessage`.
    static func correctionsOnChangedLinesMessage(_ count: Int) -> String {
        count == 1
            ? "1 correction was not applied because its line changed after it was proposed. Run the correction again to review it against the line as it is now."
            : "\(count) corrections were not applied because their lines changed after they were proposed. Run the correction again to review them against the lines as they are now."
    }

    /// Stops the running Correct Toward Vocabulary pass; its proposals are discarded.
    func cancelGlossaryCorrections() {
        glossaryCorrectionCancellation?.cancel()
    }

    private func noteGlossaryProgress(_ fraction: Double, for id: UUID) {
        guard var run = glossaryCorrectionRun, run.meetingID == id, fraction > run.fractionDone else { return }
        run.fractionDone = fraction
        glossaryCorrectionRun = run
    }

    // MARK: - Apply Replacement Rules (F179, F920)

    /// What one rules pass is given (F920).
    struct ReplacementRuleInput: Sendable {
        let rules: [ReplacementRule]
        let segments: [TranscriptSegment]
        let evidence: CJKWordEvidence
    }

    /// The pass itself, injectable in the F47 shape; the core's by default. Runs in a detached task
    /// (F920) — it was built synchronously on the main actor from the Improve menu, and F858 doubled
    /// its work: two searches per rule per line and every genuine occurrence (a debug build measured
    /// 500 rules over 1,500 lines at 2.95 s before F858 and 5.91 s after — the Wave 5 review's T-cost).
    var replacementRulePass: @Sendable (ReplacementRuleInput) -> [GlossaryCorrection] = { input in
        ReplacementRuleMatcher.corrections(rules: input.rules, segments: input.segments, evidence: input.evidence)
    }

    /// The meeting whose rules pass is running (F920), or nil; the meeting's status line names it
    /// and the menu item is disabled meanwhile.
    @Published private(set) var replacementRuleRunID: UUID?

    /// Proposed corrections from the user's exact `heard → preferred` replacement rules (F179).
    /// Read-only — computes over the stored segments; the proposals flow through the same F82 review
    /// sheet + `applyGlossaryCorrections` apply path, and the recording is never opened. Each row
    /// carries its line as proposed (F971), as the other two tools' rows do.
    ///
    /// Off the main actor (F920). Nil when a pass is already running, or when the transcript changed
    /// while this one ran — then `alertMessage` says so, as Correct Toward Vocabulary's does (F536):
    /// a row is a line number and a phrase, so proposals made over the old lines are offered nowhere.
    func replacementRuleCorrections(for id: UUID) async -> [GlossaryCorrection]? {
        guard replacementRuleRunID == nil, let meeting = store.meeting(id: id) else { return nil }
        // F874: as Correct Toward Vocabulary refuses.
        guard !store.isTranscriptEdited(meeting) else {
            alertMessage = Self.improveToolRefusedForEdits
            return nil
        }
        let input = ReplacementRuleInput(rules: store.replacementRules, segments: meeting.segments, evidence: cjkWordEvidence)
        replacementRuleRunID = id
        defer { replacementRuleRunID = nil }
        let pass = replacementRulePass
        let rows = await Task.detached(priority: .userInitiated) { pass(input) }.value
        guard store.meeting(id: id)?.segments == input.segments else {
            alertMessage = Self.transcriptChangedDuringRulesMessage
            return nil
        }
        return GlossaryCorrector.proposing(rows, on: input.segments)
    }

    static let transcriptChangedDuringRulesMessage =
        "The transcript changed while it was being checked against your replacement rules, so nothing is proposed. Choose Apply Replacement Rules again."

    // MARK: - Finished passes, held for their meeting (F1000)

    /// A finished pass's proposals, waiting for their meeting's view to open them as a review sheet.
    struct HeldProposals: Equatable {
        let id = UUID()
        let proposals: [GlossaryCorrection]
        let source: ProposalReview.Source
    }

    /// Proposals per meeting that no review sheet has opened yet (F1000). A pass runs in the
    /// background and the meeting view is keyed by meeting, so a pass that finished after the user
    /// switched meetings used to present its sheet into a view that no longer existed: the proposals
    /// were dropped, and nothing said so. The model holds them instead, and the view takes them.
    @Published private(set) var heldProposals: [UUID: HeldProposals] = [:]

    /// How many windows show each meeting's view now.
    private var shownMeetingDetails: [UUID: Int] = [:]

    func meetingDetailAppeared(_ id: UUID) {
        shownMeetingDetails[id, default: 0] += 1
    }

    func meetingDetailDisappeared(_ id: UUID) {
        guard let count = shownMeetingDetails[id] else { return }
        shownMeetingDetails[id] = count > 1 ? count - 1 : nil
    }

    /// Holds a finished pass's `proposals` for meeting `id`, for its view to open (`takeHeldProposals`).
    /// When no window shows that meeting, says that the pass finished and where its proposals wait.
    /// A later pass for the same meeting replaces an unopened one: it was made over the same lines,
    /// or newer ones.
    func holdProposals(_ proposals: [GlossaryCorrection], source: ProposalReview.Source, for id: UUID) {
        heldProposals[id] = HeldProposals(proposals: proposals, source: source)
        guard (shownMeetingDetails[id] ?? 0) == 0 else { return }
        alertMessage = Self.proposalsHeldMessage(
            count: proposals.count, source: source, title: store.meeting(id: id)?.title ?? "the meeting"
        )
    }

    /// The proposals held for meeting `id`, removed so one sheet opens them, or nil. Nil, and
    /// dropped, when the meeting is gone — and when any of its rows' lines changed since the pass
    /// (an edit in another window, Remove Lines…, Transcribe Again): the sheet would ask for a
    /// review of text that no longer exists, so the user is told to run the pass again (F1000,
    /// round 2; `apply` would also skip such rows, F971).
    func takeHeldProposals(for id: UUID) -> HeldProposals? {
        guard let held = heldProposals.removeValue(forKey: id), let meeting = store.meeting(id: id) else { return nil }
        guard GlossaryCorrector.rowsOnChangedLines(held.proposals, in: meeting.segments).isEmpty else {
            alertMessage = Self.heldProposalsOnChangedLinesMessage(source: held.source)
            return nil
        }
        return held
    }

    static func heldProposalsOnChangedLinesMessage(source: ProposalReview.Source) -> String {
        let tool = toolName(source)
        return "The transcript changed after \(tool) finished, so its proposals were not shown. Choose \(tool) again."
    }

    private static func toolName(_ source: ProposalReview.Source) -> String {
        switch source {
        case .vocabulary: "Correct Toward Vocabulary"
        case .replacementRules: "Apply Replacement Rules"
        case .localModel: "Correct with Local AI"
        }
    }

    static func proposalsHeldMessage(count: Int, source: ProposalReview.Source, title: String) -> String {
        let tool = toolName(source)
        let rows = count == 1 ? "1 proposal" : "\(count) proposals"
        return "\(tool) finished for \u{201C}\(title)\u{201D} after you left it. Open that meeting to review its \(rows)."
    }

    /// Apply Replacement Rules from the Improve menu (F179, F920, F1000): the pass, then its
    /// proposals held for the meeting's review sheet — or a message when no rule matched.
    func reviewReplacementRules(for id: UUID) async {
        guard let proposals = await replacementRuleCorrections(for: id) else { return }
        if proposals.isEmpty {
            alertMessage = "None of your replacement rules matched this transcript."
        } else {
            holdProposals(proposals, source: .replacementRules, for: id)
        }
    }

    /// Correct Toward Vocabulary from the Improve menu (F82, F536, F1000), in the same shape.
    func reviewGlossaryCorrections(for id: UUID) async {
        guard let proposals = await proposeGlossaryCorrections(for: id) else { return }
        if proposals.isEmpty {
            alertMessage = "No transcript spans look close to a vocabulary term."
        } else {
            holdProposals(proposals, source: .vocabulary, for: id)
        }
    }

    /// The sentences a review sheet's rows are about (F817), one per row: its line's words around
    /// the place applying it would change, found with the same evidence `applyGlossaryCorrections`
    /// applies with — so a sound-alike Chinese row, which can be another word or another person's
    /// name, can be checked from the row. Nil for a row whose meeting or line is gone, or that
    /// changes nothing.
    ///
    /// One call when the sheet opens, worked out off the main actor (F952). The sheet used to ask per
    /// row in each row's body, so every redraw — every tick — ran a Chinese row's NLTokenizer pass
    /// and a scan of the whole vocabulary on the main actor: 0.249 s per pass over 50 rows at the
    /// 5,000-term cap (the Wave 5 review of F817, R7).
    func proposalContexts(_ proposals: [GlossaryCorrection], in id: UUID) async -> [ProposalContext?] {
        guard let segments = store.meeting(id: id)?.segments else { return proposals.map { _ in nil } }
        let evidence = cjkWordEvidence
        return await Task.detached(priority: .userInitiated) {
            GlossaryCorrector.contexts(of: proposals, in: segments, evidence: evidence)
        }.value
    }

    /// Which of a review sheet's rows change one place (F966): `GlossaryCorrector.alternatives` with
    /// the evidence `applyGlossaryCorrections` applies with, off the main actor, as `proposalContexts`.
    func proposalAlternatives(_ proposals: [GlossaryCorrection], in id: UUID) async -> [Int: Int] {
        guard let segments = store.meeting(id: id)?.segments else { return [:] }
        let evidence = cjkWordEvidence
        return await Task.detached(priority: .userInitiated) {
            GlossaryCorrector.alternatives(of: proposals, in: segments, evidence: evidence)
        }.value
    }

    /// The longer words each review row's Chinese change would sit inside (F816), for the sheet's
    /// Keep Together buttons: `GlossaryCorrector.longerWords` with the app's evidence, off the main actor.
    func proposalLongerWords(_ proposals: [GlossaryCorrection], in id: UUID) async -> [[String]] {
        guard let segments = store.meeting(id: id)?.segments else { return proposals.map { _ in [] } }
        let evidence = cjkWordEvidence
        return await Task.detached(priority: .userInitiated) {
            GlossaryCorrector.longerWords(of: proposals, in: segments, evidence: evidence)
        }.value
    }

    /// What Keep Together did (F816): the word is in the vocabulary, or the reason it is not, for the
    /// sheet to show under the row.
    enum KeepTogetherOutcome: Equatable {
        case kept
        case refused(String)
    }

    /// Keep Together (F816): adds `word` to the vocabulary, so no rule rewrites inside it again — in
    /// later passes and in dictation, which both take the vocabulary as known terms (F594, F821).
    ///
    /// A refusal carries its sentence (round 2, the review's finding 3). The list at its 5,000-term
    /// limit used to come back as a bare false, which the sheet showed as a greyed button with no
    /// reason; and the store's own sentence for a refused save is drawn at the top of the library
    /// window, which the sheet covers. So the sheet is handed the reason itself.
    @discardableResult
    func keepTogether(_ word: String) -> KeepTogetherOutcome {
        let result = store.addVocabulary([word])
        if !result.wasRefused, result.added > 0 || result.alreadySaved > 0 { return .kept }
        if let limit = result.limitSentence { return .refused(limit) }
        return .refused(store.storageErrorMessage ?? "\(word) could not be added to your vocabulary, so nothing was changed.")
    }

    /// Where a Chinese word begins and ends, for every matcher that must not rewrite part of one
    /// (F594). Injectable in the F47 shape so a test can pin the segmentation; defaults to
    /// `NLTokenizer`'s, which `WhisperCore` cannot import.
    var cjkWordSegmenter: CJKWordEvidence.Segmenter = NaturalLanguageWordSegmenter.wordRanges

    /// The segmenter plus the user's vocabulary: a CJK phrase inside a longer vocabulary term is part
    /// of that term, which is the only way to see a phrasal compound (会议纪要) the segmenter splits.
    /// The same evidence for proposing and for applying, so the two cannot disagree (F444).
    var cjkWordEvidence: CJKWordEvidence {
        CJKWordEvidence(segmenter: cjkWordSegmenter, knownTerms: store.vocabulary)
    }

    // MARK: - Ask Meetings: the keyword pass (F180, F538)

    /// How many results an Ask shows. `nonisolated` because the Ask methods take it as a default
    /// argument, and a default argument is evaluated outside the main actor — the release build's
    /// warnings-as-errors refuses a main-actor constant there, where the debug build only warns.
    nonisolated static let askResultLimit = 10

    /// How deep the keyword list is ranked when search by meaning will fuse with it (F316's 20).
    /// `nonisolated` for the same reason as `askResultLimit`.
    nonisolated static let askFusionDepth = 20

    /// Cited cross-meeting retrieval (F180): rank transcript segments across the completed meetings in
    /// `scope` against `query`, returning citations (meeting + timestamp + snippet). Local-only,
    /// transcript-only — the tested `MeetingScopeResolver` + `MeetingRetrieval` do the work. Off the
    /// main actor (F538); empty when the calling task is cancelled first.
    func askMeetings(query: String, scope: MeetingScope, limit: Int = AppModel.askResultLimit) async -> [CitedResult] {
        guard limit > 0 else { return [] }
        return await askKeywordPass(query: query, scope: scope, depth: limit)?.top(limit) ?? []
    }

    /// One Ask's keyword half (F538), kept so search by meaning fuses with it instead of ranking the
    /// query again, and embeds the meetings exactly as they were searched.
    struct AskKeywordPass: Sendable {
        let query: String
        /// The in-scope meetings, each as Ask searches it.
        let corpus: [MeetingTermIndex]
        /// The keyword ranking, as deep as the pass was asked for.
        let ranked: [CitedResult]

        func top(_ limit: Int) -> [CitedResult] {
            limit > 0 ? Array(ranked.prefix(limit)) : []
        }
    }

    /// Splits one meeting up for keyword search. Injectable so a test can count how often a meeting
    /// is split up, and see where.
    var askTermIndexBuilder: @Sendable (SearchableMeeting) -> MeetingTermIndex = { MeetingTermIndex($0) }

    /// Ranks the keyword pass. Injectable so a test can see where it runs, as `summaryCoverageCheck`
    /// is (F437).
    var askKeywordRanker: @Sendable (_ query: String, _ corpus: [MeetingTermIndex], _ limit: Int) -> [CitedResult] = {
        MeetingRetrieval.rank(query: $0, in: $1, limit: $2)
    }

    /// Each meeting's keyword index, kept until its text changes (F538).
    private let askTermIndexCache = AskTermIndexCache(tokenLimit: AppModel.askTermIndexTokenLimit)

    /// About 8 million tokens. Synthetic libraries measured 13–17 bytes resident per token held
    /// (146–149 MB for 11.2 million, 18 MB for 1.1 million), so this is roughly 105–135 MB, reached
    /// at about 700 meetings of 700 segments. This user's library is ~8,800 segments — about 140,000
    /// tokens at the synthetic library's 16 a segment, under 2% of it. Past the bound a meeting is
    /// still searched, just split up again on each query, in the background.
    static let askTermIndexTokenLimit = 8_000_000

    /// The keyword half of an Ask (F538): the in-scope meetings split up — from the cache, or built
    /// and cached now — then ranked, all off the main actor. Nil when the calling task is cancelled
    /// first; a newer search has replaced it.
    ///
    /// It ran on the main actor, splitting up every segment of every in-scope meeting on every query:
    /// 0.6–0.7 s a rank at 70,000 segments and 6.5–11.9 s at 700,000, measured at -O on synthetic
    /// libraries with the code this replaced, and the view ranked twice per Ask when search by
    /// meaning was installed. Ranking meetings already split up measured 1–9 ms and 6–52 ms on the
    /// same libraries; splitting them up, once per version of the text, 0.8–1.4 s and 7.0 s.
    func askKeywordPass(
        query: String, scope: MeetingScope, depth: Int = AppModel.askFusionDepth
    ) async -> AskKeywordPass? {
        let sources = store.meetings.compactMap { meeting -> AskCorpusSource? in
            MeetingScopeResolver.inScope(
                tags: meeting.tags ?? [], isCompleted: meeting.status == .completed, scope: scope
            ) ? AskCorpusSource(meeting) : nil
        }
        // A deleted meeting's text does not outlive it here.
        askTermIndexCache.retainOnly(Set(store.meetings.map(\.id)))
        let cache = askTermIndexCache
        let build = askTermIndexBuilder
        let rank = askKeywordRanker
        let work = Task.detached(priority: .userInitiated) { () -> AskKeywordPass? in
            var corpus: [MeetingTermIndex] = []
            corpus.reserveCapacity(sources.count)
            for source in sources {
                if let cached = cache.index(for: source) {
                    corpus.append(cached)
                    continue
                }
                // Checked only before work not yet done: each meeting already split up was cached
                // as it finished, so a cancelled pass leaves the next one less to do.
                if Task.isCancelled { return nil }
                let index = build(source.searchable)
                cache.insert(index, for: source)
                corpus.append(index)
            }
            if Task.isCancelled { return nil }
            return AskKeywordPass(query: query, corpus: corpus, ranked: rank(query, corpus, depth))
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    // MARK: - Ask Meetings: search by meaning (F316)

    @Published private(set) var isAskEmbeddingInstalled = false
    @Published private(set) var isInstallingAskEmbeddings = false
    @Published private(set) var askEmbeddingInstallMessage: String?
    @Published private(set) var isIndexingForAsk = false

    /// Runs the embedder. Injectable so the search around it is tested without a model.
    var askEmbedder: @Sendable (_ texts: [String], _ kind: LocalEmbedder.Kind) async throws -> (dimension: Int, vectors: [Float]) = { texts, kind in
        guard let script = Bundle.main.url(forResource: "embed_local", withExtension: "py")
            ?? AppModel.developmentScriptURL("embed_local.py") else { throw LocalEmbedderError.notInstalled }
        return try await LocalEmbedder(helperScriptURL: script).embed(texts, kind: kind)
    }
    var isAskEmbeddingModelInstalled: @Sendable () -> Bool = { AskEmbeddingRuntime.isInstalled() }

    /// Downloads the search model (announced in the UI with its size) into the local-model runtime.
    func installAskEmbeddingModel() {
        // F440: !isInstallingAnyRuntime (which now includes this flag) rather than just the flag
        // itself — this installer and installSummarizer() both write into
        // Runtime/Summarizer/embedding-model, one wholesale-swapping the directory the other is
        // downloading into.
        guard !isInstallingAnyRuntime else { return }
        guard let script = Bundle.main.url(forResource: "setup-ask-embeddings", withExtension: "sh")
            ?? Self.developmentScriptURL("setup-ask-embeddings.sh") else {
            alertMessage = "The search-model installer is missing from this build."
            return
        }
        isInstallingAskEmbeddings = true
        askEmbeddingInstallMessage = nil
        // F520: through the shared runner and `launchInstall`, so its Cancel (and Quit) stop it.
        // It already ran under ProcessGroupRunner, whose cancel() nothing called; its stall timeout
        // and environment are unchanged, and it still keeps no log file.
        let job = InstallerJob(
            component: .askEmbeddings,
            scriptURL: script,
            arguments: [LocalWhisperRuntime.managedDirectory().path],
            environment: MediaDownloadClient.makeEnvironment(),
            logURL: nil,
            stallTimeout: 600
        )
        let wasInstalled = isAskEmbeddingInstalled
        launchInstall(.askEmbeddings) { [self] in
            let outcome = await performInstall(.askEmbeddings, wasInstalled: wasInstalled, isInstalled: { $0.isAskEmbeddingInstalled }) {
                try await AppModel.runInstallerScript(job)
            }
            isInstallingAskEmbeddings = false
            switch outcome {
            case .installed:
                askEmbeddingInstallMessage = nil
            case let .failed(error):
                askEmbeddingInstallMessage = ErrorPresentation.readable(error)
            case .cancelled:
                askEmbeddingInstallMessage = "The search model download was cancelled."
            }
        }
    }

    /// Keyword search fused with search by meaning (F316). Falls back to exactly `askMeetings` when
    /// the model is absent or anything about it fails: meaning is an addition, never a dependency.
    func askMeetingsByMeaning(
        query: String, scope: MeetingScope, limit: Int = AppModel.askResultLimit
    ) async -> [CitedResult] {
        // Guarded like the sibling rankers (F333): every `prefix` below traps on a negative count.
        guard limit > 0,
              let pass = await askKeywordPass(query: query, scope: scope, depth: max(Self.askFusionDepth, limit))
        else { return [] }
        return await askMeetingsByMeaning(pass, limit: limit)
    }

    /// Fuses search by meaning into a keyword pass already ranked (F538). The view shows the pass's
    /// own results at once and then hands it here, so each Ask is ranked by keyword once — it used
    /// to rank twice — and the meetings embedded are exactly the ones that were searched.
    func askMeetingsByMeaning(_ pass: AskKeywordPass, limit: Int = AppModel.askResultLimit) async -> [CitedResult] {
        guard limit > 0 else { return [] }
        guard isAskEmbeddingInstalled,
              !pass.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return pass.top(limit)
        }
        let searchable = pass.corpus.map(\.meeting).filter { !$0.segments.isEmpty }
        do {
            let indexed = try await askIndexes(for: searchable)
            let question = try await askEmbedder([pass.query], .query)
            // The scalar dot-product loop over every segment of every in-scope meeting, off the
            // main actor for the same reason as the read above (F331).
            let queryVector = question.vectors
            let ranked = max(Self.askFusionDepth, limit)
            let semantic = await Task.detached(priority: .userInitiated) {
                SemanticRanker.rank(query: queryVector, in: indexed, limit: ranked)
            }.value
            return RankFusion.fuse(lexical: pass.ranked, semantic: semantic, limit: limit)
        } catch {
            return pass.top(limit)
        }
    }

    /// Embedding indexes loaded or built in this session, by meeting id (F331).
    ///
    /// Checked before the disk read, and it is what makes a library that cannot persist usable:
    /// `askIndexes` only writes `if !store.isDegraded` and the recording folder exists, so on a
    /// degraded or read-only library — a configuration the feature explicitly advertises support
    /// for — every query re-embedded every in-scope meeting. `runSearch` fires on `.onAppear` and on
    /// every scope-chip and match-mode change, so that was a multi-second model run per tap.
    ///
    /// Validity is the fingerprint, not the id: an edited or re-transcribed meeting no longer
    /// matches and is rebuilt. That holds for a hand edit only because the fingerprint is over the
    /// texts Ask searches, which for an edited transcript are its lines (F455) — the editor never
    /// changes the segments, so a fingerprint of those would have kept the deleted text's vectors.
    /// Bounded, because a session can visit a whole library.
    private var askIndexCache: [UUID: SegmentEmbeddings] = [:]

    /// About 16 MB of vectors: ~10,400 rows at the search model's 384 dimensions. Past it the cache
    /// stops growing, and each query reads the rest of the library's vectors from beside the
    /// recordings, off the main actor.
    ///
    /// Kept as it is after measuring what crossing it costs (F840, `askIndexQueryCostAtScale`, debug
    /// build, stand-in embedder): 431 ms a query at 10,000 rows, all cached, and 879 ms at 20,000, of
    /// which the bound held 10,400 — the same ~44 µs a row read from disk as held in memory. The
    /// per-query time is not in the disk reads, so a bound sized to the library would spend memory
    /// (1 GB at the 700,000-segment library F538 extrapolated) without making a query faster. Those
    /// figures are a debug build's, whose unoptimised dot products dominate; in a release build the
    /// cost was the ranking's sort, and since F1048 a query ranks 20,000 rows in about 6 ms.
    private static let askIndexCacheVectorLimit = 4_000_000

    /// Passages per helper run when meetings are embedded for search by meaning (F538). Whole
    /// meetings are grouped up to about this many, and each group is saved before the next starts.
    ///
    /// The first index of a library was one run over every missing meeting, saved only when the
    /// whole run returned — about 9 minutes for 700,000 segments, extrapolating F316's 2,000
    /// passages in 1.5 s — and any newer search or scope tap cancelled it and kept nothing. Now a
    /// cancel loses at most the group in flight. Each extra run costs a helper start and model load,
    /// so smaller groups lose less and spend more on loads. Measured with the real model (F841,
    /// `realModelFirstIndexAtThreeGroupSizes`, 6,000 invented passages, this Mac): a run costs
    /// 0.42 s plus 0.625 ms a passage — 450 in 0.70 s, 1,950 in 1.64 s, 6,000 in 4.17 s — so a
    /// first index took 9.6 s in groups of 500, 5.5 s in groups of 2,000 and 4.2 s in one run. At
    /// 2,000 the loads are nearly a third of the time (4 × 0.42 s of 5.45 s) and a cancel loses under
    /// 2 s of work.
    /// Settable so a test can make every meeting its own run.
    var askEmbeddingChunkPassages = 2_000

    /// Writes one meeting's meaning index beside its recording. Injectable only so a test can try to
    /// land a save inside a delete of the same meeting (F849); defaults to `SegmentEmbeddings.write`.
    /// Called on the main actor — see the save in `askIndexes` for why.
    var askIndexSave: @Sendable (SegmentEmbeddings, URL) throws -> Void = { index, directory in
        try index.write(to: directory)
    }

    /// Passages embedded so far out of the passages the indexing job was asked for (F840).
    struct AskIndexingProgress: Equatable, Sendable {
        let done: Int
        let total: Int
    }

    /// The running indexing job's progress, or nil when nothing is indexing (F840).
    @Published private(set) var askIndexingProgress: AskIndexingProgress?

    /// How many searches have waited on a job another search started (F840); for tests.
    private(set) var askIndexJobJoins = 0

    /// The one job embedding meetings for search by meaning (F840), owned here rather than by the
    /// search that started it. Each search used to embed for itself, and the view cancels a search
    /// when a newer one starts — every Ask, scope tap and return to the tab — so a first index kept
    /// being thrown away and begun again from its last saved group, with two embedders running while
    /// the old one wound down. A search that arrives while this runs waits for it, then embeds only
    /// what it left; cancelling a search no longer cancels the job.
    private var askIndexJob: (id: UUID, task: Task<[UUID: SegmentEmbeddings], Error>)?

    /// Stops the indexing job (F840). The Ask view calls it when it goes away, as leaving Ask
    /// stopped indexing before the job existed: the model runs on the GPU the user's dictation uses
    /// (F890), so a long first index does not carry on behind another screen. Groups already saved
    /// are kept, and the next search resumes after them.
    func pauseAskIndexing() {
        askIndexJob?.task.cancel()
    }

    /// `meetings` in order, grouped into runs of about `passages` segments; a meeting larger than
    /// that is a run of its own, since its index is only ever saved whole.
    nonisolated static func askEmbeddingChunks(_ meetings: [SearchableMeeting], passages: Int) -> [[SearchableMeeting]] {
        var chunks: [[SearchableMeeting]] = []
        var current: [SearchableMeeting] = []
        var count = 0
        for meeting in meetings {
            if !current.isEmpty, count + meeting.segments.count > passages {
                chunks.append(current)
                current = []
                count = 0
            }
            current.append(meeting)
            count += meeting.segments.count
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Each meeting's index: taken from the session cache, else read from beside its recording when
    /// it matches the transcript, else built — a group of meetings per model run, each group saved
    /// as it finishes (F538).
    private func askIndexes(
        for meetings: [SearchableMeeting]
    ) async throws -> [(meeting: SearchableMeeting, index: SegmentEmbeddings)] {
        // Off the main actor (F331): this is a `Data(contentsOf:)` per meeting, a SHA-256 over every
        // meeting's full transcript text, and an `Array` copy of every vector block — all of which
        // ran on the MainActor, per query, because `AppModel` is `@MainActor`. The texts are
        // gathered there too (F538); only the folder, which the store owns, is looked up here.
        var ready: [UUID: SegmentEmbeddings] = [:]
        var unread = meetings
        while !unread.isEmpty {
            let requested = unread
            let directories = requested.map { store.recordingDirectoryURL(for: $0.id) }
            let cache = askIndexCache
            let found = await Task.detached(priority: .userInitiated) {
                let requests = zip(requested, directories).map { meeting, directory in
                    (id: meeting.id, texts: meeting.segments.map(\.text), directory: directory)
                }
                return Self.readAskIndexes(for: requests, cache: cache)
            }.value
            // By fingerprint, not by value: `SegmentEmbeddings` is `Equatable` over its whole `vectors`
            // array, so comparing entries would walk millions of floats per meeting per query — the cost
            // this cache exists to remove.
            for (id, index) in found where askIndexCache[id]?.fingerprint != index.fingerprint {
                cacheAskIndex(index, for: id)
            }
            ready.merge(found) { _, read in read }
            let missing = requested.filter { ready[$0.id] == nil }
            if missing.isEmpty { break }
            for (id, index) in try await embedForAsk(missing) { ready[id] = index }
            // Short only when this search found the job already paused (F1060): read again what that
            // job saved before it stopped, and index the rest.
            unread = missing.filter { ready[$0.id] == nil }
            if !unread.isEmpty { try Task.checkCancellation() }
        }
        return meetings.compactMap { meeting in ready[meeting.id].map { (meeting, $0) } }
    }

    /// Embeds `meetings` through the one indexing job (F840): joins the job already running, if any,
    /// then starts one for whatever is still missing. Returns every index it waited for — all of
    /// `meetings`, unless it found the job already paused, when it returns what it had once that job
    /// has stopped (F1060).
    private func embedForAsk(_ meetings: [SearchableMeeting]) async throws -> [UUID: SegmentEmbeddings] {
        var built: [UUID: SegmentEmbeddings] = [:]
        var remaining = meetings
        while !remaining.isEmpty {
            if let running = askIndexJob {
                askIndexJobJoins += 1
                // Paused before this search arrived (F1060): leaving Ask paused it, and a search back
                // on Ask before it had stopped joined it and took its cancellation for its own — no
                // meaning results, and nothing indexed. Nobody paused this search, so it waits for the
                // job to stop, not to run a second embedder beside it, and hands back to `askIndexes`,
                // which reads what the job saved and indexes the rest.
                if running.task.isCancelled {
                    _ = await running.task.result
                    return built
                }
                built.merge(try await running.task.value) { _, newer in newer }
                remaining.removeAll { built[$0.id] != nil }
                continue
            }
            // A search replaced while it waited does not start indexing of its own.
            try Task.checkCancellation()
            let jobID = UUID()
            let job = remaining
            let task = Task { () async throws -> [UUID: SegmentEmbeddings] in
                defer { self.endAskIndexJob(jobID) }
                return try await self.runAskIndexJob(job)
            }
            askIndexJob = (jobID, task)
            built.merge(try await task.value) { _, newer in newer }
            // A job returns an index for every meeting it was given, or throws.
            remaining.removeAll { built[$0.id] != nil }
        }
        return built
    }

    private func endAskIndexJob(_ id: UUID) {
        guard askIndexJob?.id == id else { return }
        askIndexJob = nil
        isIndexingForAsk = false
        askIndexingProgress = nil
    }

    /// The job's work: `meetings` a group per model run, each group saved as it finishes (F538),
    /// with passages done out of passages to do published after each group (F840).
    private func runAskIndexJob(_ meetings: [SearchableMeeting]) async throws -> [UUID: SegmentEmbeddings] {
        isIndexingForAsk = true
        let total = meetings.reduce(0) { $0 + $1.segments.count }
        var done = 0
        askIndexingProgress = AskIndexingProgress(done: 0, total: total)
        var made: [UUID: SegmentEmbeddings] = [:]
        for chunk in Self.askEmbeddingChunks(meetings, passages: askEmbeddingChunkPassages) {
            // Paused between groups (F840): the embedder stops itself when cancelled mid-run.
            try Task.checkCancellation()
            let texts = chunk.flatMap { $0.segments.map(\.text) }
            let embedded = try await askEmbedder(texts, .passage)
            // Checked rather than trusted: a short answer would trap in the slicing below.
            let (expected, overflow) = texts.count.multipliedReportingOverflow(by: embedded.dimension)
            guard embedded.dimension > 0, !overflow, embedded.vectors.count == expected else {
                throw LocalEmbedderError.unreadableOutput
            }
            var offset = 0
            var built: [(id: UUID, index: SegmentEmbeddings)] = []
            for meeting in chunk {
                let length = meeting.segments.count * embedded.dimension
                let index = SegmentEmbeddings(
                    modelID: AskEmbeddingRuntime.modelID,
                    fingerprint: SegmentEmbeddings.fingerprint(of: meeting.segments.map(\.text)),
                    dimension: embedded.dimension,
                    vectors: Array(embedded.vectors[offset..<(offset + length)])
                )
                offset += length
                made[meeting.id] = index
                cacheAskIndex(index, for: meeting.id)
                built.append((meeting.id, index))
            }
            // Saved before the next run starts, so a paused job keeps every group finished so far
            // (F538, F840) — and saved here, on the main actor, with no
            // suspension between a meeting's folder check and its save (F849). F538 wrote these
            // from a detached task, and `MeetingStore.delete` runs on the main actor: a save
            // landing while a delete was emptying the same folder put files back into it, the
            // folder's own removal then failed, and F146's rollback listed the meeting again
            // without its audio. Here a save runs wholly before a delete, which then removes the
            // index with the folder, or wholly after one, when the folder is gone and the check
            // skips it.
            //
            // One meeting at a time, with the main actor given back between them (F871). A save
            // costs about 0.3 ms a meeting plus its size (measured median, Apple M3 Pro: ~1 ms
            // for a 2,000-passage meeting, 6.5 ms for one of 20,000 lines), and a group is ~2,000
            // passages, so a group of 400 five-line meetings saved in one stretch: the main thread's
            // longest stall while indexing them measured 162–167 ms on this Mac (debug build, three
            // runs, `askIndexSaveStallAtScale`). The check is re-made after each yield: a delete can
            // run in it.
            for (position, entry) in built.enumerated() {
                if position > 0 { await Task.yield() }
                // A read-only library still searches by meaning; it just does not keep the index
                // on disk — the session cache above is what keeps it from re-embedding every query.
                let directory = store.recordingDirectoryURL(for: entry.id)
                guard !store.isDegraded, FileManager.default.fileExists(atPath: directory.path) else { continue }
                try? askIndexSave(entry.index, directory)
            }
            done += texts.count
            askIndexingProgress = AskIndexingProgress(done: done, total: total)
        }
        return made
    }

    /// Running total of `askIndexCache`'s vectors, so the bound costs O(1) rather than a walk of
    /// every cached index on every insert.
    private(set) var askIndexCacheVectorCount = 0

    private func cacheAskIndex(_ index: SegmentEmbeddings, for id: UUID) {
        let replacing = askIndexCache[id]?.vectors.count ?? 0
        let held = askIndexCacheVectorCount - replacing
        guard held + index.vectors.count <= Self.askIndexCacheVectorLimit else { return }
        askIndexCache[id] = index
        askIndexCacheVectorCount = held + index.vectors.count
    }

    /// The disk half of `askIndexes`, as a pure function over plain values so it can run off the
    /// main actor (F331). Returns what it has; the caller embeds the rest.
    private nonisolated static func readAskIndexes(
        for requests: [(id: UUID, texts: [String], directory: URL)],
        cache: [UUID: SegmentEmbeddings]
    ) -> [UUID: SegmentEmbeddings] {
        var ready: [UUID: SegmentEmbeddings] = [:]
        for request in requests {
            let fingerprint = SegmentEmbeddings.fingerprint(of: request.texts)
            if let cached = cache[request.id], cached.fingerprint == fingerprint,
               cached.modelID == AskEmbeddingRuntime.modelID, cached.count == request.texts.count {
                ready[request.id] = cached
                continue
            }
            if let index = SegmentEmbeddings.read(
                from: request.directory, modelID: AskEmbeddingRuntime.modelID, texts: request.texts
            ) {
                ready[request.id] = index
            }
        }
        return ready
    }

    // MARK: - Ask Meetings: a written answer (F182)

    /// How many of the top passages ground an answer. Five keeps the prompt small enough to answer
    /// in a few seconds and is as many citations as three sentences can carry.
    static let answerPassageLimit = 5

    /// The question a written answer may be asked for (F850): the one the passages on screen were
    /// found for, and only while the Ask field still says it (whitespace aside). Nil otherwise, and
    /// Write an Answer is disabled until Ask is pressed again.
    ///
    /// The view used to send the field's text, so typing new words without pressing Ask and then
    /// pressing Write an Answer answered the new words from passages ranked for the old ones. I chose
    /// disabling over silently answering the old question: an answer to words that are no longer in
    /// the field would be just as confusing to read.
    nonisolated static func answerableQuestion(retrievedFor: String?, typed: String) -> String? {
        guard let retrievedFor else { return nil }
        let asked = retrievedFor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asked.isEmpty, asked == typed.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return retrievedFor
    }

    /// Runs the on-device model. Injectable so the decision around it is tested without a model.
    var meetingAnswerRunner: @Sendable (_ question: String, _ passages: [CitedResult]) async throws -> String = {
        try await LocalSummarizer().answerText(question: $0, passages: $1)
    }

    @Published private(set) var isAnsweringMeetingsQuestion = false

    /// Whether Ask Meetings can offer a written answer right now: the local model is installed and
    /// nothing else that loads a model is running (one 5 GB model in memory at a time).
    var canWriteMeetingAnswer: Bool {
        isSummarizerInstalled && !isAnsweringMeetingsQuestion && !isSummarizing
            && !isProposingCorrections && !hasActiveTranscription && !isRunningAuxiliaryEngine
    }

    /// Writes an answer from the top passages, or says why there is none (F182).
    ///
    /// Read-only: nothing is saved, so a read-only library can still ask. A thrown error and a
    /// refusal both leave the user exactly where they were — looking at the passages.
    func writeMeetingAnswer(question: String, passages: [CitedResult]) async -> MeetingAnswerPolicy.Outcome? {
        guard canWriteMeetingAnswer, !passages.isEmpty else { return nil }
        isAnsweringMeetingsQuestion = true
        defer { isAnsweringMeetingsQuestion = false }
        let grounding = Array(passages.prefix(Self.answerPassageLimit))
        do {
            let raw = try await meetingAnswerRunner(question, grounding)
            return MeetingAnswerPolicy.evaluate(
                raw, question: question, passages: grounding, protectedTerms: store.vocabulary
            )
        } catch is CancellationError {
            return nil
        } catch {
            alertMessage = "The on-device model could not write an answer: \(ErrorPresentation.readable(error))"
            return nil
        }
    }

    /// Everything an Apply in the corrections review changed, so it can be undone exactly — and only
    /// while nothing else has changed the transcript since (F831, in F423's shape).
    struct TranscriptCorrectionApplication: Equatable {
        let meetingID: UUID
        let segmentsBefore: [TranscriptSegment]
        let textBefore: String
        let segmentsAfter: [TranscriptSegment]
        let textAfter: String
    }

    /// Applies the user-accepted corrections to a meeting's transcript, rebuilding the timestamped
    /// text from the corrected segments. Skipped when the transcript was hand-edited (segment-derived
    /// text no longer matches what's shown). The recording is never opened (F82).
    ///
    /// Returns what to hand `undoTranscriptCorrections` (F831), or nil when nothing changed — refused,
    /// nothing to apply, corrections that match no text, or a write the store declined. Until F831
    /// it returned nothing and no undo was registered for it, so one wrong tick from any of the three
    /// correction tools was permanent except by retyping it; the review sheet registers one now.
    ///
    /// A correction whose line changed after it was proposed is skipped, and the user is told how
    /// many (F971): Apply runs on the lines as they stand, and a line can change under an open review
    /// (a second window on the meeting, or the lines replaced), where a reviewed row could otherwise
    /// land on a word nobody reviewed. The rest of the corrections still apply.
    @discardableResult
    func applyGlossaryCorrections(_ corrections: [GlossaryCorrection], to id: UUID) -> TranscriptCorrectionApplication? {
        guard let meeting = store.meeting(id: id), !store.isTranscriptEdited(meeting), !corrections.isEmpty else { return nil }
        let skipped = GlossaryCorrector.rowsOnChangedLines(corrections, in: meeting.segments).count
        if skipped > 0 {
            alertMessage = Self.correctionsOnChangedLinesMessage(skipped)
        }
        let corrected = GlossaryCorrector.apply(corrections, to: meeting.segments, evidence: cjkWordEvidence)
        guard corrected != meeting.segments else { return nil }
        let text = TranscriptFormatter.timestamped(corrected)
        store.update(id: id) {
            $0.segments = corrected
            $0.transcriptText = text
        }
        guard let written = store.meeting(id: id), written.segments == corrected, written.transcriptText == text else {
            return nil
        }
        return TranscriptCorrectionApplication(
            meetingID: id,
            segmentsBefore: meeting.segments, textBefore: meeting.transcriptText,
            segmentsAfter: corrected, textAfter: text
        )
    }

    /// Puts an Apply back, but only if the transcript is exactly as the Apply left it (F831), the
    /// rule `undoTranscriptLineRemoval` follows: a later edit, removal, Replace, re-transcription or
    /// second Apply wins, because restoring the older lines over it would silently undo that too.
    @discardableResult
    func undoTranscriptCorrections(_ application: TranscriptCorrectionApplication) -> Bool {
        guard libraryReadOnlyFootnote == nil,
              let meeting = store.meeting(id: application.meetingID),
              meeting.status == .completed,
              meeting.segments == application.segmentsAfter,
              meeting.transcriptText == application.textAfter else { return false }
        store.update(id: application.meetingID) {
            $0.segments = application.segmentsBefore
            $0.transcriptText = application.textBefore
        }
        guard let restored = store.meeting(id: application.meetingID) else { return false }
        return restored.segments == application.segmentsBefore && restored.transcriptText == application.textBefore
    }

    // MARK: - Removing transcript lines (F422, F423, F424)

    /// Everything a line removal changed, so it can be undone exactly — and only while nothing else
    /// has changed the transcript since (F423).
    struct TranscriptLineRemoval: Equatable {
        let meetingID: UUID
        let segmentsBefore: [TranscriptSegment]
        let textBefore: String
        let repeatsRemovedBefore: Int?
        let confidenceBefore: Double?
        let segmentsAfter: [TranscriptSegment]
    }

    /// The one sentence for a transcript tool greyed out because the transcript was edited by hand —
    /// said by `lineRemovalBlockedReason` and beside the Read view's per-line menu items (F436).
    static let editedTranscriptReason =
        "Unavailable after manual edits — these tools work on the original transcription."

    /// Why lines cannot be removed from this meeting right now, or nil when they can. One rule for
    /// Delete Line, Remove Repeated Lines and Remove Lines Not in <language>, so a greyed-out control
    /// and a refused call always agree.
    ///
    /// A hand-edited transcript is refused for the reason every Improve tool gives: its text no
    /// longer derives from its lines, so rebuilding the text from fewer lines would overwrite the
    /// user's edits.
    func lineRemovalBlockedReason(for id: UUID) -> String? {
        if let readOnly = libraryReadOnlyFootnote { return readOnly }
        guard let meeting = store.meeting(id: id) else { return "This meeting no longer exists." }
        guard meeting.status == .completed else {
            return "Available once this meeting's transcription has finished."
        }
        if store.isTranscriptEdited(meeting) {
            return Self.editedTranscriptReason
        }
        if meeting.segments.isEmpty { return "This transcript has no separate lines to remove." }
        return nil
    }

    /// Removes the lines at `indices` and rebuilds the transcript text from the rest (F423). The
    /// recording is never opened. Returns what to hand `undoTranscriptLineRemoval`, or nil when
    /// nothing was removed — blocked, or no index in range.
    ///
    /// A deleted line is the user's choice, not a stuck decode's echo, so `repeatsRemoved` is left as
    /// it was.
    @discardableResult
    func removeTranscriptLines(at indices: IndexSet, from id: UUID) -> TranscriptLineRemoval? {
        guard lineRemovalBlockedReason(for: id) == nil, let meeting = store.meeting(id: id) else { return nil }
        let doomed = Set(indices.filter { meeting.segments.indices.contains($0) })
        guard !doomed.isEmpty else { return nil }
        let remaining = meeting.segments.enumerated()
            .filter { !doomed.contains($0.offset) }
            .map(\.element)
        return replaceSegments(of: meeting, with: remaining, repeatsRemoved: meeting.repeatsRemoved)
    }

    /// How many echoes Remove Repeated Lines would take out of this meeting (F422); zero when there
    /// are none or the transcript was hand-edited.
    func removableRepeatCount(for id: UUID) -> Int {
        guard let meeting = store.meeting(id: id), !store.isTranscriptEdited(meeting) else { return 0 }
        return TranscriptRepetitionCleanup.clean(meeting.segments).removedCount
    }

    /// Runs the transcription write's cleanup over a transcript made before it existed (F422), and
    /// adds what it removed to the meeting's count.
    @discardableResult
    func removeRepeatedLines(from id: UUID) -> TranscriptLineRemoval? {
        guard lineRemovalBlockedReason(for: id) == nil, let meeting = store.meeting(id: id) else { return nil }
        let cleaned = TranscriptRepetitionCleanup.clean(meeting.segments)
        guard cleaned.removedCount > 0 else { return nil }
        return replaceSegments(
            of: meeting,
            with: cleaned.segments,
            repeatsRemoved: Self.adding(cleaned.removedCount, to: meeting.repeatsRemoved)
        )
    }

    /// Adds to a stored `repeatsRemoved`, saturating: the stored count is decoded from disk, so it can
    /// be anything, and `+` traps on overflow.
    private static func adding(_ count: Int, to stored: Int?) -> Int {
        let (sum, overflowed) = (stored ?? 0).addingReportingOverflow(count)
        return overflowed ? Int.max : sum
    }

    /// Puts a removal back, but only if the transcript is exactly as the removal left it (F423).
    /// Anything that changed it since — another deletion, a re-transcription, a manual edit — wins,
    /// because restoring an older snapshot over it would silently undo that change too.
    @discardableResult
    func undoTranscriptLineRemoval(_ removal: TranscriptLineRemoval) -> Bool {
        guard libraryReadOnlyFootnote == nil,
              let meeting = store.meeting(id: removal.meetingID),
              meeting.status == .completed,
              meeting.segments == removal.segmentsAfter,
              !store.isTranscriptEdited(meeting) else { return false }
        store.update(id: removal.meetingID) {
            $0.segments = removal.segmentsBefore
            $0.transcriptText = removal.textBefore
            $0.repeatsRemoved = removal.repeatsRemovedBefore
            $0.confidence = removal.confidenceBefore
        }
        guard store.meeting(id: removal.meetingID)?.segments == removal.segmentsBefore else { return false }
        carrySpeakerAnalysis(of: removal.meetingID, from: removal.segmentsAfter, to: removal.segmentsBefore)
        return true
    }

    /// The meeting's language and the lines in the other one, for Remove Lines Not in <language>
    /// (F424). Nil when the meeting's language cannot be told. Picks only; nothing is removed until
    /// the user confirms the list and the view calls `removeTranscriptLines`.
    ///
    /// `language` is the script the filter separates on; `name` is what the sheet calls the meeting —
    /// "German" for a German meeting (F1099), whose script is `.english`.
    func linesOutsideMeetingLanguage(for id: UUID) -> (language: TranscriptLanguage, name: String, indices: [Int])? {
        guard let meeting = store.meeting(id: id),
              let language = TranscriptLanguageFilter.meetingLanguage(
                languageCode: meeting.languageCode, segments: meeting.segments
              ),
              let name = TranscriptLanguageFilter.meetingLanguageName(
                languageCode: meeting.languageCode, segments: meeting.segments
              ) else { return nil }
        return (language, name, TranscriptLanguageFilter.indices(notIn: language, segments: meeting.segments))
    }

    /// The single write behind every line removal: new lines, text rebuilt from them, and the header
    /// confidence re-derived the way `apply(result:)` derives it, so the header never describes lines
    /// that are gone. Nil when the store refused the write.
    private func replaceSegments(
        of meeting: MeetingRecord,
        with segments: [TranscriptSegment],
        repeatsRemoved: Int?
    ) -> TranscriptLineRemoval? {
        let removal = TranscriptLineRemoval(
            meetingID: meeting.id,
            segmentsBefore: meeting.segments,
            textBefore: meeting.transcriptText,
            repeatsRemovedBefore: meeting.repeatsRemoved,
            confidenceBefore: meeting.confidence,
            segmentsAfter: segments
        )
        let quality = TranscriptQuality.review(segments)
        store.update(id: meeting.id) {
            $0.segments = segments
            $0.transcriptText = TranscriptFormatter.timestamped(segments)
            $0.repeatsRemoved = repeatsRemoved
            $0.confidence = quality.isUnscored ? nil : quality.confidence
        }
        guard store.meeting(id: meeting.id)?.segments == segments else { return nil }
        carrySpeakerAnalysis(of: meeting.id, from: meeting.segments, to: segments)
        return removal
    }

    /// Keeps a meeting's speaker analysis current across a line removal or its undo (F426).
    ///
    /// Labels are drawn fresh from the analysis's turns and each line's own bounds, so when a change
    /// only removed or restored whole lines, every surviving label is exactly what it was — but the
    /// artifact's timing fingerprint cannot tell that from a re-transcription, and one Delete Line
    /// used to leave "these labels no longer line up" until a minutes-long re-analysis. So the
    /// fingerprint is carried to the new lines, and only when both hold:
    ///
    /// - the change is a pure removal or restoration (`onlyAddsOrRemovesLines`); and
    /// - the analysis matched the OLD lines. An analysis that was already stale stays stale — a
    ///   deletion must not quietly revive labels nobody re-checked.
    ///
    /// Anything that fails — no analysis, an unreadable one, a refused save — leaves the file as it
    /// was, so the labels read stale: the pre-F426 behaviour, and never a wrong label.
    private func carrySpeakerAnalysis(
        of meetingID: UUID,
        from old: [TranscriptSegment],
        to new: [TranscriptSegment]
    ) {
        guard TranscriptTimingFingerprint.onlyAddsOrRemovesLines(from: old, to: new),
              case let .ready(artifact) = DiarizationArtifactStore.load(
                meetingID: meetingID, in: store.rootDirectory
              ),
              artifact.transcriptTimingFingerprint == TranscriptTimingFingerprint.compute(old)
        else { return }
        // Written at this build's schema version (the initialiser's default): it is this build's
        // codec writing it, and a newer file would have loaded as `.unavailable`, never `.ready`.
        let carried = DiarizationArtifactV1(
            meetingID: artifact.meetingID,
            recording: artifact.recording,
            transcriptTimingFingerprint: TranscriptTimingFingerprint.compute(new),
            producer: artifact.producer,
            createdAt: artifact.createdAt,
            turns: artifact.turns,
            aliases: artifact.aliases
        )
        guard (try? DiarizationArtifactStore.save(carried, for: meetingID, in: store.rootDirectory)) != nil
        else { return }
        invalidateSpeakerOverlayCache()
    }

    /// Proposes on-device LLM corrections for a meeting's transcript, guided by the business vocabulary
    /// and an optional reference document (F165). Read-only: returns reviewable `GlossaryCorrection`s
    /// that flow through the same F82 review sheet + `applyGlossaryCorrections` apply path — nothing is
    /// applied here, and the recording is never opened. Skipped on a hand-edited transcript so proposals
    /// can't be computed against text that no longer matches the segments.
    func proposeLocalCorrections(for id: UUID, reference: String? = nil) async -> [GlossaryCorrection] {
        guard !isProposingCorrections else { return [] }
        guard isCorrectionModelInstalled() else {
            alertMessage = "Install or update the local model in Settings to use AI transcript correction."
            return []
        }
        guard let meeting = store.meeting(id: id) else { return [] }
        guard !store.isTranscriptEdited(meeting) else {
            alertMessage = "This transcript was hand-edited, so AI correction is unavailable — it would not match your edits."
            return []
        }
        // Feed the plain segment text (no timestamps) so a proposed `from` span matches a segment.
        let plainText = meeting.segments.map(\.text).joined(separator: "\n")
        // Goes into a model prompt, so it takes the capped view rather than the full stored list (F187).
        let vocabulary = store.promptVocabulary
        proposingCorrectionsID = id
        defer { proposingCorrectionsID = nil }
        do {
            let corrections = try await proposeTranscriptCorrections(plainText, vocabulary, reference)
            // The same hazard as Correct Toward Vocabulary's (F536): the model read a copy for
            // minutes while the window stayed usable, and a proposal is a line number and a phrase.
            guard store.meeting(id: id)?.segments == meeting.segments else {
                alertMessage = "The transcript changed while the local model was reading it, so nothing is proposed. Run the correction again."
                return []
            }
            // Each row carries its line as proposed, so Apply skips it if the line changes (F971).
            return GlossaryCorrector.proposing(TranscriptCorrection.glossaryCorrections(
                from: corrections, segments: meeting.segments, evidence: cjkWordEvidence
            ), on: meeting.segments)
        } catch is CancellationError {
            return []
        } catch {
            alertMessage = ErrorPresentation.readable(error)
            return []
        }
    }

    /// Whether the segments reconstruct the full text (by alphanumeric character count). Segments are
    /// derived from the text, so equal-or-greater coverage means no content is lost; a shortfall means
    /// the alignment was partial and the segment-derived text would drop content (F144).
    private static func segmentsCoverText(_ segments: [TranscriptSegment], _ fullText: String) -> Bool {
        func alphanumericCount(_ s: String) -> Int {
            s.unicodeScalars.reduce(0) { CharacterSet.alphanumerics.contains($1) ? $0 + 1 : $0 }
        }
        let full = alphanumericCount(fullText)
        guard full > 0 else { return true } // no text to lose
        return alphanumericCount(segments.map(\.text).joined()) >= full
    }

    /// Flush any pending debounced transcript/notes write immediately. Called from the app-lifecycle
    /// observers (termination, resign-active) so an edit made in the last debounce window is not lost on
    /// a normal quit — the editor's `.onDisappear` flush doesn't fire reliably on app termination (F138).
    func flushPendingWrites() {
        store.flushPendingEdits()
    }

    func recoverInterruptedTranscriptions() {
        // F507: this runs near the end of `performStartupRecovery`, after several awaits that can
        // take seconds (installer reclaim, notes backfill, detached orphan rebuilds) — long enough
        // for the user to press Transcribe on a meeting, or for Stop & Transcribe to queue one,
        // while this sweep is still to come. A restore into a healthy library also calls it (F610),
        // after its hold ends and so after the queue has been pumped. `.processing` means "left
        // over from a run this process never started" only for a meeting `transcription` does not
        // itself know about;
        // `transcription.contains` is true for the one job actually running (`beginTranscription`
        // sets `.processing` the moment it starts) and for anything still queued behind it, whose
        // stored status is left exactly as it was found until it becomes active. Either way, this
        // sweep relabelling it "interrupted" would contradict a transcription this process is
        // running or is about to run for it.
        for meeting in store.meetings where meeting.status == .processing && !transcription.contains(meeting.id) {
            // F515: a re-run interrupted by quitting still has the transcript it was replacing.
            let keepsTranscript = Self.holdsTranscript(meeting)
            store.update(id: meeting.id) {
                $0.status = keepsTranscript ? .completed : .recorded
                $0.errorMessage = keepsTranscript
                    ? nil
                    : "Local transcription was interrupted. Start it again; the recording is unchanged."
            }
        }
    }

    /// Whether a meeting still holds a transcript from an earlier run (F515). A re-run that does not
    /// finish — cancelled, failed, or cut off by quitting — leaves that transcript untouched, because
    /// only `apply(result:)` writes one; so the meeting goes back to `.completed`, not to a state
    /// that presents it as never transcribed.
    static func holdsTranscript(_ meeting: MeetingRecord) -> Bool {
        !meeting.segments.isEmpty
            || !meeting.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func performTranscription(id: UUID) async {
        // The meeting may have been deleted while queued; that is not an error.
        guard let meeting = store.meeting(id: id),
              let settings = transcriptionSettings.selection(for: id) else {
            return
        }
        // F469: the audio duration this run is actually about to transcribe, snapshotted before
        // anything else touches the meeting. `apply(result:)` compares this against the duration
        // still on the record when the result lands, so its own outcome doesn't depend on whatever
        // else did or didn't run concurrently.
        let audioDurationAtStart = meeting.duration
        // Every transcription write is a result (F662): saved even while a conflict banner is up.
        store.update(id: id, as: .result) {
            $0.status = .processing
            $0.errorMessage = nil
        }

        // F560: a Whisper Large pass over a multi-hour meeting can run for hours on CPU, so the Mac
        // must not idle-sleep partway through it.
        await withEngineActivityHeld(reason: "Transcribing a meeting") {
            do {
                let recordingURL = store.recordingURL(for: meeting)
                // F624: the log the helper kept when this run fails, in the meeting's own folder —
                // none when it has no folder of its own. Removed first, so a log there always belongs
                // to the meeting's latest run, which failed.
                let failureLog = transcriptionFailureLogLocation(for: meeting)
                if let failureLog { try? FileManager.default.removeItem(at: failureLog) }
                let result = try await executeEngine(settings, on: recordingURL, failureLogURL: failureLog) { progress in
                    await self.apply(progress: progress, to: id)
                }
                apply(result: result, to: id, requestedLanguage: settings.language, engine: settings.engine,
                      audioDurationAtStart: audioDurationAtStart)
            } catch is CancellationError {
                handleCancellation(id: id)
            } catch {
                handle(error: error, id: id)
            }
        }
    }

    private func apply(progress: LocalTranscriptionProgress, to id: UUID) {
        transcriptionProgress[id] = progress
        // Persist the .processing transition once. Later progress ticks only move the in-memory
        // progress bar (transcriptionProgress isn't stored), so re-running the meeting index's
        // backup-validate + two atomic writes on every tick is pure waste.
        //
        // The list is this write's memory, and a `.processing` the banner is holding (F885) has not
        // reached the list: while one is held, the store queues every later result for the meeting
        // behind it, so each tick here added one more closure to make the same transition — 200
        // ticks, 201 held — for as long as the banner waited (F935). The held one lands with the
        // answer, in order, so nothing is written while it waits.
        if store.heldResultCount(for: id) == 0, store.meeting(id: id)?.status != .processing {
            store.update(id: id, as: .result) { $0.status = .processing }
        }
    }

    /// Applies a completed transcription to the stored meeting. Exposed to `WhisperMeetTests` (not
    /// `private`) so the alignment-warning persistence hop is testable without a GUI (F30). The
    /// `requestedLanguage` is the engine snapshot's selected language, used for the
    /// "original language only" advisory (F32) and recorded on the meeting so a per-segment re-run
    /// pins only what this run pinned (F471). It defaults to `.automatic`, which never flags — and the
    /// default is RECORDED as the request, so a caller that omits it claims the run was automatic.
    /// Every engine run must pass what it actually asked for; the one production caller,
    /// `performTranscription`, passes its queue snapshot. (Second Opinion never calls this — it
    /// writes nothing but a Replace — so it has no request to record.)
    func apply(
        result: TranscriptionResult, to id: UUID,
        requestedLanguage: WhisperLanguage = .automatic,
        engine: MeetingTranscriptionEngine? = nil,
        audioDurationAtStart: TimeInterval? = nil
    ) {
        // Only use segment-derived (timestamped) text when the segments actually reconstruct the full
        // text; otherwise a partially-aligned result would drop content. Fall back to the complete
        // text and drop the incomplete segments so text and segments stay consistent (F144).
        let covers = !result.segments.isEmpty && Self.segmentsCoverText(result.segments, result.text)
        // F422: a stuck decode's echoes are removed here, the one write every engine's result passes
        // through, and counted so the detail view can say so. The coverage check above runs first,
        // on the raw result, because the cleanup removes text that check would count as lost.
        let cleaned = covers ? TranscriptRepetitionCleanup.clean(result.segments) : nil
        let effectiveSegments = cleaned?.segments ?? []
        let cleanedText = effectiveSegments.isEmpty ? TranscriptRepetitionCleanup.cleanText(result.text) : nil
        let repeatsRemoved = (cleaned?.removedCount ?? 0) + (cleanedText?.removedCount ?? 0)
        store.update(id: id, as: .result) {
            $0.status = .completed
            $0.transcriptText = effectiveSegments.isEmpty
                ? (cleanedText?.text ?? result.text)
                : TranscriptFormatter.timestamped(effectiveSegments)
            // Replaced, never added to: a new transcript's echoes are the only ones it has.
            $0.repeatsRemoved = repeatsRemoved > 0 ? repeatsRemoved : nil
            $0.languageCode = result.languageCode
            // The language this run was asked for, kept apart from the one it came back in (F471):
            // a per-segment re-run pins only when this was a pin. Written on every apply, not only
            // for a pin — "automatic" on the record is what tells "ran under Automatic" from
            // "transcribed before this was recorded" (nil) — and the one production caller,
            // `performTranscription`, always has a queued selection to give.
            $0.requestedLanguage = requestedLanguage.rawValue
            // Revive the header confidence label from the quality review; nil (no claim) when the
            // transcript carries no scorable segments (F56).
            let quality = TranscriptQuality.review(effectiveSegments)
            $0.confidence = quality.isUnscored ? nil : quality.confidence
            $0.segments = effectiveSegments
            $0.errorMessage = nil
            // F273: `recoverySource` is deliberately NOT cleared here. Provenance is true of the
            // recording whatever happens to its transcript, and clearing `errorMessage` — which
            // used to be the only place it lived — is the whole defect that ticket reports.
            //
            // `staleTranscriptWarning` IS cleared, and the two point opposite ways on purpose.
            // F267 sets it when a rebuild leaves an old transcript describing audio that no longer
            // exists; a fresh transcript describes the audio that is actually there, so keeping the
            // notice would be a false claim in the other direction. My own F267 comment promised
            // this and nothing did it until now.
            //
            // F469: "a transcription just finished" is not the fact the warning describes — whether
            // THIS transcript's audio is still the audio on disk is. `requestSourceRebuild`/
            // `performSourceRebuild` already refuse to run against a meeting whose transcription is
            // active or queued, so a rebuild racing in here should be unreachable; this checks the
            // fact itself rather than trusting that gate alone (the F279 shape — an additional
            // refusal beside the one that should already prevent it). `$0.duration` here is the
            // meeting's CURRENT duration (this closure never touches it), so comparing it against
            // what this run actually saw at its own start is exact, not a guess about timing.
            if audioDurationAtStart == nil || abs($0.duration - audioDurationAtStart!) < 0.05 {
                $0.staleTranscriptWarning = nil
            }
            // Carry the alignment warning onto the meeting so the detail view can explain why a
            // Qwen transcript has no seekable timestamps, instead of dropping it silently (F30).
            $0.alignmentWarning = result.alignmentWarning
            // "Original language only" advisory: if the user pinned a language and the transcript's
            // dominant script disagrees, surface it rather than trusting the model blindly. Advisory
            // only — the transcript and recording are untouched (F32).
            $0.languageWarning = LanguageConsistency.mismatchWarning(
                requested: requestedLanguage,
                transcript: result.text
            )
            // Freshly produced text is already final; never rebuild it from segments later.
            $0.transcriptNormalized = true
            // Record which engine produced this transcript so a later "second opinion" runs the genuine
            // other engine regardless of current Settings (F142).
            if let engine { $0.transcriptionEngine = engine }
        }
        transcriptionProgress[id] = nil
        postTranscriptionNotification(
            title: store.meeting(id: id)?.title ?? "Meeting",
            outcome: .completed,
            segmentCount: result.segments.count
        )
    }

    /// Local OS notification when a transcription finishes while the app is backgrounded. Reuses the
    /// dictation notification pattern; the body carries only the meeting title + outcome, never
    /// transcript content (F57). No-op when frontmost or on cancellation.
    private func postTranscriptionNotification(
        title: String,
        outcome: TranscriptionOutcome,
        segmentCount: Int
    ) {
        // `NSApp` is always set in the running app but nil in a headless test process; binding it
        // (rather than force-unwrapping) keeps production behaviour identical while letting
        // WhisperMeetTests drive `apply(result:)` without a GUI (a prerequisite for the F30 test).
        guard let app = NSApp else { return }
        guard TranscriptionNotification.shouldNotify(outcome: outcome, appIsActive: app.isActive),
              let content = TranscriptionNotification.content(
                title: title, outcome: outcome, segmentCount: segmentCount
              ) else { return }
        Self.deliverNotification(title: content.title, body: content.body)
    }

    private func handleCancellation(id: UUID) {
        // Judged on the copy being written, not the list's (F662): while a conflict banner is up a
        // result also runs on the offered copy, and the two can disagree on holding a transcript.
        store.update(id: id, as: .result) {
            let keepsTranscript = Self.holdsTranscript($0)
            $0.status = keepsTranscript ? .completed : .recorded
            $0.errorMessage = keepsTranscript
                ? nil
                : "Local transcription was cancelled. The recording is unchanged."
        }
        transcriptionProgress[id] = nil
    }

    /// The crash reports Export Diagnostics carries, with their digests (F389).
    ///
    /// Injected for the reason `crashReportsSince` is: a test points this at a fixture directory and
    /// never at the user's own `~/Library/Logs/DiagnosticReports`. This one reads the reports'
    /// contents, not only their names, which makes that rule matter more here, not less.
    var diagnosticsCrashReports: @Sendable () -> [CrashReportRecord] = {
        CrashReportInventory.reportsForDiagnostics(in: CrashReportInventory.defaultDirectory())
    }

    /// Privacy-safe diagnostics JSON built from the live library (F86 → delivers F70). The mapping and
    /// its exclusion guarantee (never transcript, summary, vocabulary, title, or paths) are unit-tested
    /// in `DiagnosticsExport`; this hop only supplies the live store, real recording byte sizes, and
    /// the crash reports from `diagnosticsCrashReports`.
    ///
    /// `crashReports` is what `saveDiagnostics` has already read off the main actor (F789); nil reads
    /// them here, on the caller's actor, which only a test should do.
    func diagnosticsJSON(crashReports: [CrashReportRecord]? = nil) -> String {
        let input = DiagnosticsExport.input(
            meetings: store.meetings,
            // Diagnostics report what is actually stored (a count, never the terms), so this is the
            // full list — the prompt-capped view would understate the library (F187).
            vocabulary: store.vocabulary,
            // F370: everything macOS has written for this app, not just what this launch noticed.
            // A user exporting diagnostics is answering "what went wrong", and the crash from two
            // launches ago is part of the answer.
            crashReports: crashReports ?? diagnosticsCrashReports(),
            recordingBytes: { meeting in
                let path = store.recordingURL(for: meeting).path
                let size = try? FileManager.default.attributesOfItem(atPath: path)[.size]
                return (size as? NSNumber)?.int64Value
            }
        )
        return DiagnosticsBundleBuilder.json(input)
    }

    /// Writes the diagnostics bundle to the place the user chose, and says so when it cannot (F513).
    ///
    /// Settings' "Export diagnostics…" used to write with `try?` and report nothing, so a save to an
    /// ejected volume, a full disk or a folder the app may not write closed the panel as if it had
    /// worked, and the user attached nothing — or an old file — to a support request. Atomic, so a
    /// failed write leaves no half-written bundle under that name; through `report(_:)` rather than
    /// `alertMessage`, because Settings can be open on its own with no library window to show an
    /// alert (F257). Nothing is said on success, as the transcript exporters say nothing.
    ///
    /// The crash reports are read off the main actor (F789). Since F389 that read opens up to five
    /// reports of up to 4 MB each and parses them, and inline here it stopped the whole app while it
    /// did. The rest — the index, one size per recording, the JSON and the write — stays here: it
    /// reads the store, which is main-actor state.
    func saveDiagnostics(to url: URL) async {
        let readCrashReports = diagnosticsCrashReports
        let crashReports = await Task.detached(priority: .userInitiated) { readCrashReports() }.value
        do {
            try Data(diagnosticsJSON(crashReports: crashReports).utf8).write(to: url, options: .atomic)
        } catch {
            let reason = ErrorPresentation.sentence(for: error, fallback: "That location could not be written to.")
            report("The diagnostics file was not saved. \(reason) Choose another location and export again.")
        }
    }

    /// Where a meeting's transcription keeps the log of its latest failed run (F624): one file,
    /// `TranscriptionFailureLog.fileName`, in the meeting's OWN recording folder
    /// (`MeetingStore.ownRecordingFolder`, the folder `delete` removes). One per meeting, so it is
    /// bounded without a retention rule, and it goes with the folder when the meeting is deleted. Nil
    /// for a record whose recording is not in a folder of its own (review of F624): it gets no log
    /// rather than one written into, removed from, or read out of another meeting's folder.
    func transcriptionFailureLogLocation(for meeting: MeetingRecord) -> URL? {
        store.ownRecordingFolder(of: meeting)?.appendingPathComponent(TranscriptionFailureLog.fileName)
    }

    /// The failed meeting's log, when its latest run left one (F624) — what the card's
    /// **Show Full Log** reveals. Nil for a meeting that has not failed: a log is removed when the next
    /// run starts, so one beside a meeting that is not failed is not about what is on screen.
    func transcriptionFailureLogURL(for meeting: MeetingRecord) -> URL? {
        guard meeting.status == .failed, let url = transcriptionFailureLogLocation(for: meeting) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Shows the failed meeting's full log in Finder (F624), from the card's **Show Full Log**.
    func revealTranscriptionFailureLog(for id: UUID) {
        guard let meeting = store.meeting(id: id), let url = transcriptionFailureLogURL(for: meeting) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Points at **Show Full Log** (F624). Said only where that button is, and only while the file is
    /// there: on the failed card beside it, and in the one-time alert. Never stored in `errorMessage`,
    /// where it would outlive a log the user removed (review of F624).
    static let transcriptionFailureLogNote = "The full log is saved beside the recording — choose Show Full Log to see it."

    private func handle(error: Error, id: UUID) {
        // Classify the failure so the message tells the user what to actually do (install / re-import /
        // retry) instead of a blind "Transcribe" retry (F68).
        let category = TranscriptionFailureClassifier.classify(error)
        var message = category.explanation
        // Keep the underlying detail (e.g. a subprocess message) for transient/subprocess failures.
        if category.action == .retry {
            // F511: `SubprocessLogSummary.summarize` already caps a raw subprocess log at its
            // throw site inside LocalWhisperClient/QwenASRClient — but `handle` is the one place
            // every transcription failure funnels through before it is persisted, and re-applying
            // the same cap here means a future engine or error path that forgets to summarize its
            // own log still cannot write an oversized errorMessage into meetings.json. Idempotent
            // on an already-capped detail (a short string is returned unchanged).
            let detail = SubprocessLogSummary.summarize(ErrorPresentation.readable(error))
            if !detail.isEmpty { message += " (\(detail))" }
            let recordingIsSafe = store.meeting(id: id).map {
                FileManager.default.fileExists(atPath: store.recordingURL(for: $0).path)
            } ?? false
            if recordingIsSafe { message += " The recording is safe on this Mac." }
        }
        // F515: a failed re-run keeps the transcript it would have replaced, so the meeting stays
        // completed and the alert says the old one is still there. The record is judged on the copy
        // being written (F662) — a banner's offered copy can hold a transcript the list's does not —
        // and the alert on the list's copy, which is the one on screen.
        let stored = message
        if store.meeting(id: id).map(Self.holdsTranscript) ?? false {
            message += " The previous transcript is unchanged."
        }
        store.update(id: id, as: .result) {
            let keepsTranscript = Self.holdsTranscript($0)
            $0.status = keepsTranscript ? .completed : .failed
            $0.errorMessage = keepsTranscript ? nil : stored
        }
        // F624: the summary is capped; the log the engine kept, when it left one, is a file the failed
        // card offers to show. Said in this alert only, not stored (the card says it beside the button
        // while the file is there), and only where the card is: a failed re-run stays completed.
        if let meeting = store.meeting(id: id), transcriptionFailureLogURL(for: meeting) != nil {
            message += " " + Self.transcriptionFailureLogNote
        }
        transcriptionProgress[id] = nil
        alertMessage = message
        postTranscriptionNotification(
            title: store.meeting(id: id)?.title ?? "Meeting",
            outcome: .failed,
            segmentCount: 0
        )
    }

    /// Runs the bundled `setup-speaker-diarization.sh` over the runtime directory, logging to
    /// `diarization-install.log` beside the other runtimes' logs (F219). Since F567 this is the same
    /// runner every installer uses, so a failure carries the script's own last line rather than a
    /// fixed speaker-analysis message. A clean exit is still not proof of an install —
    /// `installSpeakerDiarization` re-probes the disk.
    nonisolated static func spawnDiarizationInstaller(
        scriptURL: URL,
        runtimeDirectory: URL
    ) async throws {
        try await runInstallerScript(InstallerJob(
            component: .diarization,
            scriptURL: scriptURL,
            arguments: [runtimeDirectory.path],
            logURL: runtimeDirectory.deletingLastPathComponent().appendingPathComponent("diarization-install.log")
        ))
    }
}

// MARK: - Library integrity sweep (F83 — wires the tested F66 core to the running app)

extension AppModel {
    /// One meeting's read-only integrity result. Advisory only — the audio is never repaired.
    struct LibraryIntegrityResult: Sendable, Equatable {
        let meeting: MeetingRecord
        let findings: [IntegrityFinding]
    }

    /// Read-only sweep of the whole meeting library. Reachable from launch (`performStartupRecovery`)
    /// and Settings ("Verify Library"). Flags missing/truncated/inconsistent audio; never touches it.
    /// The footnote for controls disabled because the library is read-only, or nil when it is not
    /// (F194). The `.disabled` clauses and this string are read from one place so a control can
    /// never be greyed out without the menu saying why.
    var libraryReadOnlyFootnote: String? {
        store.isDegraded ? ReadOnlyLibraryNotice.menuFootnote : nil
    }

    /// Offers the retained index generations for review — the way out of a read-only library.
    ///
    /// `ReadOnlyLibraryNotice` tells the user to "resolve recovery" in four places; until F193 there
    /// was nothing in the app that could. Reads and reports only: listing generations is safe while
    /// degraded because it touches nothing.
    /// One meeting's pending "rebuild from source audio" offer, with the title so the confirmation
    /// can name what it is about to change (F267).
    struct SourceRebuildRequest: Equatable {
        let meetingID: UUID
        let meetingTitle: String
        let offer: SourceRebuild.Offer
    }

    /// Whether the meeting-detail view should show the rebuild action at all. A pure read.
    func canRebuildFromSourceTracks(id: UUID) -> Bool {
        sourceRebuildOffer(for: id) != nil
    }

    private func sourceRebuildOffer(for id: UUID) -> SourceRebuild.Offer? {
        guard let meeting = store.meeting(id: id), !meeting.recordingPath.isEmpty else { return nil }
        let directory = store.recordingURL(for: meeting).deletingLastPathComponent()
        return SourceRebuild.offer(in: directory, currentDuration: meeting.duration)
    }

    /// Offers a rebuild for review. Never rebuilds anything itself (F267, in F193's shape).
    func requestSourceRebuild(id: UUID) {
        guard !store.isDegraded else {
            // The F187 read-only promise covers this too: a library we could not fully read is not
            // one to start rewriting recordings in.
            alertMessage = ReadOnlyLibraryNotice.lead
            return
        }
        guard libraryIsNotBeingRestored("Rebuilding a recording") else { return }
        if let refusal = refusalWhileShrinking(id, "Rebuilding the audio") {
            alertMessage = refusal
            return
        }
        // F459: only one rebuild runs at a time — `sourceRebuildRunningID` is a single slot, filled
        // by whichever meeting's rebuild is in flight. Without this, a second press (on this
        // meeting, or requesting one for another while this one runs) could start a second
        // `Task.detached` — for the same meeting, writing the same fixed `meeting-recovered.wav`
        // concurrently; for a different one, clobbering this slot's own bookkeeping. Refused, not
        // queued: nothing about any recording changes, and Rebuild Audio can be requested again once
        // the running one finishes.
        guard sourceRebuildRunningID == nil else {
            alertMessage = "Wait for the source-tracks rebuild that is already running to finish before starting another."
            return
        }
        // F469: a transcription of THIS meeting — running now, or waiting in the queue — has
        // already opened (or will open) the current audio; the rebuild moves that audio aside and
        // writes a longer or shorter one, so the transcript that job produces would describe audio
        // that no longer exists. Deferred rather than run: the recording and its files are
        // untouched, and Rebuild Audio can be requested again once the transcription finishes or is
        // removed from the queue.
        guard !transcription.contains(id) else {
            alertMessage = "Wait for this meeting's transcription to finish, or remove it from the queue, before rebuilding its audio. The transcription has already opened (or is about to open) the current recording, and its result would describe audio this rebuild would replace."
            return
        }
        guard let meeting = store.meeting(id: id) else { return }
        guard let offer = sourceRebuildOffer(for: id) else {
            // Explained rather than silently absent — the user asked for something, and the two
            // reasons are different enough to be worth distinguishing.
            let directory = store.recordingURL(for: meeting).deletingLastPathComponent()
            alertMessage = FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("meeting.wav").path
            )
                ? "This meeting's recording finished normally, so there is nothing to rebuild. Replacing it with a rebuild of the raw tracks would leave the finished recording on disk with nothing pointing at it."
                : "The original microphone and system tracks for this meeting are no longer in its folder, so it cannot be rebuilt. The recording you have is unchanged."
            return
        }
        pendingSourceRebuild = SourceRebuildRequest(
            meetingID: id,
            meetingTitle: meeting.title,
            offer: offer
        )
    }

    /// Performs the reviewed rebuild. Does nothing at all unless `confirmed` is true (F267).
    ///
    /// The unconfirmed call is the seam the confirmation dialog hangs on, exactly as
    /// `recoverLibrary(from:confirmed:)` and `importFromURL(_:confirmedLongDuration:)` do — and it
    /// leaves the offer standing, because the user has not answered yet.
    ///
    /// **Synchronous, and the confirmation's button calls it directly (F434), the same shape as
    /// `performLibraryRestore`.** The rebuild reads both raw Float32 tracks in full and writes a new
    /// WAV — gigabytes, for a multi-hour meeting — and until F459 that ran right here on the main
    /// actor and beachballed the window for the whole rebuild, stalling the health tick and any
    /// capture restart handling for a meeting recording at the same time. Every guard is checked and
    /// the offer is captured synchronously, before any `await`, so SwiftUI's own dismissal (which
    /// clears `pendingSourceRebuild`) cannot race the work away; the heavy read/write then runs in
    /// `Task.detached`, and every store mutation stays on the main actor. The returned `Task` is that
    /// work, for a caller (a test) that needs to wait for it.
    @discardableResult
    func performSourceRebuild(confirmed: Bool) -> Task<Void, Never>? {
        guard confirmed, let request = pendingSourceRebuild else { return nil }
        pendingSourceRebuild = nil
        // Asked here too: the rebuild writes audio before its `store.update`, which a restore
        // in progress would refuse, leaving new audio the index does not describe (F506).
        guard libraryIsNotBeingRestored("Rebuilding a recording") else { return nil }
        // F459: re-checked here too, at confirmation time — the dialog can stay open long enough
        // for a rebuild requested (and confirmed) elsewhere to start first, and a confirmed second
        // one would collide with it exactly as a second `requestSourceRebuild` press would.
        guard sourceRebuildRunningID == nil else {
            alertMessage = "Wait for the source-tracks rebuild that is already running to finish before starting another."
            return nil
        }
        // F469: asked again rather than trusting the answer from when the offer was made — the
        // confirmation dialog can stay open for as long as the user takes to answer it, and a
        // transcription can start (or a queued one become active) in that window exactly as F506's
        // own restore re-check documents.
        guard !transcription.contains(request.meetingID) else {
            alertMessage = "Wait for this meeting's transcription to finish, or remove it from the queue, before rebuilding its audio. The transcription has already opened (or is about to open) the current recording, and its result would describe audio this rebuild would replace."
            return nil
        }
        // F870: the rebuild writes the new recording and moves the old one aside in this meeting's
        // folder, off the main actor, so the meeting is held until it finishes and a delete of it
        // meanwhile is refused rather than racing it. A delete runs synchronously on the main
        // actor, so none is under way here and `begin` does not fail; the guard is for its contract.
        // F1059: asked again, as F469 asks about a transcription — the dialog can outlast the start of a Shrink.
        if let refusal = refusalWhileShrinking(request.meetingID, "Rebuilding the audio") {
            alertMessage = refusal
            return nil
        }
        guard store.folderWriters.begin(request.meetingID) else {
            alertMessage = "This meeting is being deleted, so its audio was not rebuilt."
            return nil
        }
        sourceRebuildRunningID = request.meetingID
        return Task {
            await applySourceRebuild(request)
            store.folderWriters.end(request.meetingID)
            sourceRebuildRunningID = nil
        }
    }

    /// The rebuild's own work, off the main actor (F459): both raw Float32 tracks are read in full
    /// and a new WAV is written. Every store mutation stays on the main actor, exactly as
    /// `applyLibraryRestore` and the startup sweep's own detached `recoverInterruptedRecording` call
    /// already do.
    private func applySourceRebuild(_ request: SourceRebuildRequest) async {
        let rebuildCore = performSourceTracksRebuild
        let offer = request.offer
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try rebuildCore(offer)
            }.value
            guard let rebuilt = outcome else {
                alertMessage = "The source tracks for this meeting held no audio to rebuild. Nothing was changed."
                return
            }
            // A result (F662): the audio on disk is already the rebuilt one, so its record is saved
            // even while a conflict banner is up, and into the offered copy too — each copy compared
            // against its own previous duration, read before it is replaced.
            store.update(id: request.meetingID, as: .result) { meeting in
                let previousDuration = meeting.duration
                meeting.duration = rebuilt.duration
                meeting.recoveryWarning = Self.recoveryWarning(for: rebuilt)
                // A second rebuild is still a rebuild: re-declare it, so a meeting whose first
                // recovery predates F273 gains the provenance rather than staying silent (F273).
                meeting.recoverySource = rebuilt.source.rawValue
                // F281's rule in a new case. The transcript describes audio that has been
                // superseded; it is kept because blanking it is forbidden and would be the greater
                // harm, so the meeting says so instead. Only when there IS a transcript — and
                // `staleTranscriptNotice` answers nil when the audio did not actually move, since
                // a rebuild that reproduces the same thing has nothing to declare.
                if !meeting.transcriptText.isEmpty,
                   let notice = Self.staleTranscriptNotice(
                       previous: previousDuration,
                       rebuilt: rebuilt.duration,
                       previousAudioKept: offer.wouldSupersedeRecording
                   ) {
                    meeting.staleTranscriptWarning = notice
                }
            }
            var message = "The recording was rebuilt from its source tracks."
            if offer.wouldSupersedeRecording {
                message += " The previous version is kept in this meeting's folder."
            }
            if let warning = Self.recoveryWarning(for: rebuilt) { message += " \(warning)" }
            alertMessage = message
        } catch {
            // The offer is already gone, unlike F193's `pendingLibraryRecovery`: the user answered
            // the confirmation, and `SourceRebuild` has already put the previous recording back, so
            // trying again (via `requestSourceRebuild`) is safe.
            alertMessage = "The recording could not be rebuilt, and nothing was changed. The original microphone and system tracks are still in this meeting's folder. \(ErrorPresentation.readable(error))"
        }
    }

    /// What a rebuilt meeting says about the transcript it already had, or nil when the audio did
    /// not move (F267, F309).
    ///
    /// **The direction decides the advice.** A longer rebuild leaves the transcript covering only
    /// a prefix, and transcribing again is the repair. A shorter one is the opposite case: the
    /// transcript covers more than the recording now does, so it is the more complete artefact and
    /// transcribing again would destroy the better of the two. Until F309 one sentence served both
    /// — `abs()` admitted either direction and the wording admitted one — so the shorter case was
    /// told the reverse of the truth and advised to do the destructive thing.
    ///
    /// `previousAudioKept` is `Offer.wouldSupersedeRecording`: whether there was an earlier
    /// recording on disk for the rebuild to move aside. When there was not, nothing in the folder
    /// covers the transcript's tail, and saying the earlier audio "is kept" would be a new false
    /// sentence in the place an old one was just removed.
    static func staleTranscriptNotice(
        previous: TimeInterval, rebuilt: TimeInterval, previousAudioKept: Bool
    ) -> String? {
        guard abs(rebuilt - previous) > 0.05 else { return nil }
        let was = TranscriptFormatter.clock(previous)
        let now = TranscriptFormatter.clock(rebuilt)
        if rebuilt > previous {
            return "This transcript was made from an earlier, \(was) version of the audio, which has since been rebuilt to \(now). Its text and timestamps do not cover the whole recording — transcribe again to replace it."
        }
        let lead = "This transcript was made from an earlier, \(was) version of the audio. The recording has since been rebuilt from its source tracks and is now \(now), so the transcript covers more than the recording does. "
        return previousAudioKept
            ? lead + "The earlier audio is kept in this meeting's folder. Transcribing again would replace this transcript with a shorter one."
            : lead + "The earlier audio is no longer in this meeting's folder, so this transcript is the only record of what was said after \(now). Transcribing again would replace it with a shorter one."
    }

    /// The rebuild confirmation's body (F267).
    ///
    /// Here rather than in the view, and static, because the view that shows it is `private` and
    /// so unreachable from tests. This copy makes three promises the user is relying on — what
    /// changes, what is kept, and what it costs — and a promise nothing asserts is a promise that
    /// drifts. `severelyTruncatedRecoveryMessage` sits here for the same reason.
    static func rebuildConfirmationMessage(_ request: AppModel.SourceRebuildRequest) -> String {
        let current = TranscriptFormatter.clock(request.offer.currentDurationSeconds)
        let available = TranscriptFormatter.clock(request.offer.expectedDurationSeconds)
        var text = "\(request.meetingTitle) currently has \(current) of audio. "
            + "Its source tracks hold up to \(available). "
        if request.offer.wouldSupersedeRecording {
            text += "The current audio is kept in this meeting's folder rather than replaced, so "
                + "the folder will grow by about one more copy of the recording. "
        }
        text += "Your title, transcript, notes, tags and summary are not changed."
        return text
    }

    /// Dismisses a pending rebuild offer without rebuilding anything.
    func cancelSourceRebuild() {
        pendingSourceRebuild = nil
    }

    func requestLibraryRecovery() {
        guard libraryIsNotBeingRestored("Recovering the library") else { return }
        guard store.isDegraded else {
            // Rolling an older index over a healthy library is data loss dressed as a repair, so it
            // is refused rather than offered. Say so, rather than presenting an empty sheet.
            alertMessage = """
                The meeting library is readable, so there is nothing to recover. \
                Restoring an earlier copy would discard newer meetings.
                """
            return
        }
        do {
            let generations = try store.indexGenerations()
            guard !generations.isEmpty else {
                // F289: with no earlier copy to restore, offer the rebuild from the recording
                // folders themselves — F191 slice E4, which was tested and reachable from nothing.
                // Here rather than a button of its own, because the two routes are alternatives
                // chosen by what is on disk, and this is the branch where the other one is not.
                // The proposal is shown before anything is written; a proposal of nothing falls
                // through to the message below, so an empty recovery is never offered as one.
                let proposal = try FolderRebuild.propose(in: store.rootDirectory)
                if proposal.isWorthApplying {
                    pendingFolderRebuild = proposal
                    return
                }
                // F252's dead end, and the message now names what the user actually still has.
                //
                // "Your recordings are untouched — see the documentation" is true and leaves them
                // believing their transcripts are gone with the index. They are not: every
                // meeting's transcript and summary is mirrored as `notes.md` beside its audio,
                // which is the entire reason F198 exists. The app knew something reassuring and
                // was not saying it — the same omission F281 is about, one screen over.
                alertMessage = """
                    \(ReadOnlyLibraryNotice.lead) No earlier copy of the index was retained, so it \
                    cannot be restored from inside WhisperMeet. Nothing has been deleted: each \
                    meeting's audio is still in its own folder inside the library, and its \
                    transcript and summary are in a notes.md file beside that audio. See Recovery \
                    in the documentation for the manual steps.
                    """
                return
            }
            pendingLibraryRecovery = generations
        } catch {
            alertMessage = """
                \(ReadOnlyLibraryNotice.lead) The retained copies could not be listed. \
                Your recordings are untouched. \(ErrorPresentation.readable(error))
                """
        }
    }

    /// Restores one reviewed generation. Does nothing at all unless `confirmed` is true (F193).
    ///
    /// The unconfirmed call is not a no-op by accident — it is the seam the UI's confirmation dialog
    /// hangs on, in the same shape as `importFromURL(_:confirmedLongDuration:)`. Audio is never
    /// touched: this replaces an index, and the quarantined bytes of the damaged one stay on disk
    /// because the restore goes through the ordinary append-only write.
    func recoverLibrary(from generation: RetainedGeneration, confirmed: Bool) {
        guard confirmed else { return }
        // "User-reviewed" made structural rather than conventional (F193): only a generation this
        // model actually offered can be restored. Without this, a caller could restore one the user
        // never saw, which is the whole property the ticket asks for.
        guard pendingLibraryRecovery?.contains(generation) == true else { return }
        do {
            try store.restoreIndexGeneration(generation)
            pendingLibraryRecovery = nil
            if !store.isDegraded {
                // Resume the work `performStartupRecovery` skipped while the library was read-only
                // (F193). It sets `didPerformStartupRecovery` BEFORE its degraded early-return, so
                // without this reset the notes-sidecar backfill and — the one that matters — the
                // interrupted-recording rebuild never run in this session, and nothing tells the
                // user to relaunch. `orphanedRecordings()` also returns [] while degraded, so the
                // rebuild could not have run earlier even if it had been reached. Every step in
                // that method is idempotent, so re-running it is safe; the store has just cleared
                // `startupRecoveryMessages`, so it reports what the reload found, not the stale
                // read-only notice.
                didPerformStartupRecovery = false
                Task { await performStartupRecovery() }
            }
            if store.isDegraded {
                // The generation was written, but the index it left still does not load cleanly —
                // an empty generation beside finalized recordings reads as `.suspectEmpty`, say.
                // Since F464 no other store can hold the library read-only, so this is about the
                // index alone. Never report success in that case — the F187 honesty rule.
                // F540: what the library is now, not "could not fully read" — an empty generation is
                // the usual cause, and an empty index reads fine.
                alertMessage = ReadOnlyLibraryNotice.stillReadOnly(
                    afterWriting: "The meeting index was restored", store.health,
                    onDisk: store.indexOnDisk
                )
            }
        } catch {
            // `pendingLibraryRecovery` is deliberately left populated: a restore can fail for a
            // reason specific to one generation (unreadable bytes, a fingerprint mismatch), so the
            // user keeps the list and can try an older one without starting over.
            alertMessage = """
                The meeting index could not be restored. Nothing was changed and your recordings are \
                untouched. \(ErrorPresentation.readable(error))
                """
        }
    }

    /// Dismisses a pending recovery offer without restoring anything.
    func cancelLibraryRecovery() {
        pendingLibraryRecovery = nil
    }

    /// Settings → Meeting library → Keep the Version on Disk, offered only when the load found two
    /// versions of the library (F833). The other way out beside Recover Library…, which goes back to
    /// the last save WhisperMeet recorded; this keeps the index that is in place and moves the ledger
    /// that contradicts it aside. Decided 2026-10-07 by the user.
    ///
    /// No confirmation dialog, unlike Recover Library's list: no index is written — the one kept is
    /// the one already there — the other version stays in the history, and the ledger is kept beside
    /// the library under the name the alert gives.
    func keepLibraryVersionOnDisk() {
        guard libraryIsNotBeingRestored("Keeping the version on disk") else { return }
        guard store.health == .divergentGenerations else {
            alertMessage = "Only one version of the meeting library was found, so there is nothing to choose between."
            return
        }
        do {
            let keptAs = try store.keepIndexOnDisk()
            let record = keptAs.map { "was moved aside as \($0) in the library folder" }
                ?? "was already gone from the library folder"
            let kept = "WhisperMeet's record of the other version \(record), and the other version is still among the saved copies of the index."
            if store.isDegraded {
                alertMessage = ReadOnlyLibraryNotice.stillReadOnly(
                    afterWriting: "The version of the meeting library on disk was kept", store.health,
                    onDisk: store.indexOnDisk
                ) + " " + kept
            } else {
                alertMessage = "WhisperMeet kept the version of the meeting library that was on disk. \(kept)"
                // As `recoverLibrary` does: resume the work the launch skipped while read-only.
                didPerformStartupRecovery = false
                Task { await performStartupRecovery() }
            }
        } catch MeetingStoreError.keptVersionWouldStayReadOnly {
            // Refused, or undone, because the library would have stayed read-only (the lane review's
            // F833 follow-up). Its sentence says nothing changed and points to Recover Library….
            alertMessage = ErrorPresentation.readable(MeetingStoreError.keptVersionWouldStayReadOnly)
        } catch {
            alertMessage = """
                The version on disk could not be kept, and nothing was changed. Your recordings are \
                untouched. \(ErrorPresentation.readable(error))
                """
        }
    }

    // MARK: - Restore safety copies (F855)
    //
    // Each backup restore keeps the library it replaced in a hidden `.pre-restore-<epoch>` folder so
    // the restore can be undone by hand. F664 removes a deleted meeting's recording from them a week
    // after the delete, for the deletions it sees queued; deletions made before that left no record,
    // so their audio and notes.md stayed there out of sight. Decided 2026-10-07 by the user: Settings
    // ▸ Meeting library lists each one with its date and size and a Remove button; nothing removes
    // one automatically.

    /// Re-reads the safety copies from disk for Settings.
    func refreshRestoreSnapshots() {
        restoreSnapshots = store.restoreSnapshots()
    }

    /// Asks before removing one (the dialog hangs on `pendingRestoreSnapshotRemoval`). Refused, with
    /// the reason, while the library is read-only or a restore runs; the buttons are disabled then too.
    func requestRestoreSnapshotRemoval(_ snapshot: MeetingStore.RestoreSnapshot) {
        guard restoreSnapshotRemovalIsAllowed() else { return }
        // Before the dialog, which says the current recordings are not changed: a live meeting whose
        // recording is inside this copy would lose its audio with it (the lane review's MUST-FIX).
        if let meeting = store.meetingUsingRestoreSnapshot(named: snapshot.name) {
            alertMessage = ErrorPresentation.readable(MeetingStoreError.restoreSnapshotHoldsALiveRecording(
                snapshot: snapshot.name, meeting: meeting
            ))
            return
        }
        pendingRestoreSnapshotRemoval = snapshot
    }

    func cancelRestoreSnapshotRemoval() {
        pendingRestoreSnapshotRemoval = nil
    }

    /// Removes the safety copy the user confirmed. Does nothing unless `confirmed` is true, and only
    /// for a copy the list showed — F193's shape, so a caller cannot remove one the user never saw.
    func removeRestoreSnapshot(confirmed: Bool) {
        guard confirmed, let snapshot = pendingRestoreSnapshotRemoval else { return }
        pendingRestoreSnapshotRemoval = nil
        guard restoreSnapshots.contains(where: { $0.name == snapshot.name }) else { return }
        // Asked again: the library can have turned read-only, or a restore begun, since the dialog opened.
        guard restoreSnapshotRemovalIsAllowed() else { return }
        do {
            try store.removeRestoreSnapshot(named: snapshot.name)
        } catch let refusal as MeetingStoreError {
            // Refused before anything was removed — a live meeting's recording is inside it, or it is
            // not a safety copy at all — and its own sentence says so.
            alertMessage = ErrorPresentation.readable(refusal)
        } catch {
            // Part of it may be gone; what is left stays where it was and is listed again below.
            alertMessage = """
                The safety copy \(snapshot.name) could not be removed completely. What is left of it is \
                still in the library folder and still listed. \(ErrorPresentation.readable(error))
                """
        }
        refreshRestoreSnapshots()
    }

    private func restoreSnapshotRemovalIsAllowed() -> Bool {
        guard libraryIsNotBeingRestored("Removing a safety copy") else { return false }
        guard !store.isDegraded else {
            alertMessage = ReadOnlyLibraryNotice.restoreSnapshotRemovalUnavailable
            return false
        }
        return true
    }

    /// One row of the list: when the restore made it, and how much it holds.
    static func restoreSnapshotLabel(_ snapshot: MeetingStore.RestoreSnapshot) -> String {
        let size = ByteCountFormatter.string(fromByteCount: snapshot.byteCount, countStyle: .file)
        guard let date = snapshot.createdAt else { return "Safety copy · \(size)" }
        return "Restore of \(DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)) · \(size)"
    }

    /// The Remove confirmation's body: what goes, that it is permanent, and what it costs.
    static func restoreSnapshotRemovalMessage(_ snapshot: MeetingStore.RestoreSnapshot) -> String {
        let size = ByteCountFormatter.string(fromByteCount: snapshot.byteCount, countStyle: .file)
        let when = snapshot.createdAt
            .map { " on \(DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short))" } ?? ""
        return "This permanently deletes the safety copy a restore made\(when) (\(snapshot.name), \(size)): the library it replaced, including any recordings and notes it holds. That restore can then no longer be undone by hand. Your current library and recordings are not changed."
    }

    /// Under the list (F855): what these are and that nothing removes them on its own.
    static let restoreSnapshotsCaption = "Each restore keeps the library it replaced as a safety copy inside the library folder, so the restore can be undone by hand. Safety copies are never removed automatically, except that a meeting you delete is removed from them a week after the delete. Remove deletes one permanently."

    /// Applies the reviewed folder rebuild. Does nothing at all unless `confirmed` is true (F289).
    ///
    /// F193's shape exactly, for F193's reasons: the unconfirmed call is the seam the confirmation
    /// hangs on, and only a proposal this model produced and showed can be applied, so a caller
    /// cannot rebuild what the user never reviewed. Audio is never touched — this writes an index,
    /// through the append-only path, and the damaged one stays on disk.
    func rebuildLibraryFromFolders(confirmed: Bool) {
        guard confirmed, let proposal = pendingFolderRebuild else { return }
        do {
            try store.installRebuiltIndex(proposal.meetings)
            pendingFolderRebuild = nil
            if !store.isDegraded {
                // As `recoverLibrary` does: resume the work startup skipped while read-only.
                didPerformStartupRecovery = false
                Task { await performStartupRecovery() }
            } else {
                // The rebuilt index was written but still does not load cleanly (since F464 no
                // other store can hold the library read-only). Never report success in that case —
                // the F187 honesty rule.
                alertMessage = ReadOnlyLibraryNotice.stillReadOnly(
                    afterWriting: "The meeting index was rebuilt from the recording folders", store.health,
                    onDisk: store.indexOnDisk
                )
            }
        } catch {
            // The offer stays up, as F193 leaves `pendingLibraryRecovery` populated: the failure
            // may be specific to this attempt, and nothing was changed.
            alertMessage = """
                The meeting index could not be rebuilt. Nothing was changed and your recordings are \
                untouched. \(ErrorPresentation.readable(error))
                """
        }
    }

    /// Dismisses a pending folder rebuild without writing anything.
    func cancelFolderRebuild() {
        pendingFolderRebuild = nil
    }

    /// The rebuild confirmation's body (F289). Static and here, as `rebuildConfirmationMessage` is,
    /// because the view is private and a promise nothing asserts is a promise that drifts. It
    /// leads with what the rebuild cannot bring back — F193's constraint — so the user commits
    /// knowing it rather than discovering it afterwards.
    static func folderRebuildMessage(_ proposal: FolderRebuild.Proposal) -> String {
        var text = "No earlier copy of the index was kept, but \(proposal.meetings.count) meeting"
            + (proposal.meetings.count == 1 ? "" : "s")
            + " can be rebuilt from the recording folders. "
        if proposal.deferredToRecovery > 0 {
            text += "\(proposal.deferredToRecovery) interrupted recording"
                + (proposal.deferredToRecovery == 1 ? " is" : "s are")
                + " left for the usual recovery afterwards. "
        }
        text += "Your recordings are never changed by this, and the damaged index is kept so the rebuild can be undone.\n\n"
        text += proposal.cannotRestore.joined(separator: "\n")
        return text
    }

    /// `includingUncheckedSourceTracks` (F638) decides whether `.sourceTrackManifestMissing` is
    /// reported. Off by default, which is what the launch sweep gets: that sweep reports damage, and
    /// a missing description is neither damage nor anything the user can clear, so it would repeat
    /// in the startup notice on every launch. The Verify Library button asks for it, because a user
    /// who asked what was checked should not be told "no problems" about tracks nothing looked at.
    func verifyLibraryIntegrity(includingUncheckedSourceTracks: Bool = false) -> [LibraryIntegrityResult] {
        var results: [LibraryIntegrityResult] = []
        for meeting in store.meetings {
            guard let descriptor = integrityDescriptor(for: meeting) else { continue }
            var findings = checkMeetingIntegrity(descriptor)
            if !includingUncheckedSourceTracks {
                findings.removeAll { $0 == .sourceTrackManifestMissing }
            }
            if !findings.isEmpty {
                results.append(LibraryIntegrityResult(meeting: meeting, findings: findings))
            }
        }
        return results
    }

    /// Runs the sweep and surfaces any findings through the shared alert. The thin action behind the
    /// Settings "Verify Library" button (F83). Read-only — it reports, never repairs.
    func verifyLibrary() {
        // The check reads the very index whose health is in question (F194). On a library that
        // failed to decode it finds no meetings, therefore no problems, and would report a clean
        // result — the most reassuring possible answer at the least reassuring possible moment.
        guard !store.isDegraded else {
            alertMessage = ReadOnlyLibraryNotice.integrityCheckDeclined(for: store.health, onDisk: store.indexOnDisk)
            return
        }
        let results = verifyLibraryIntegrity(includingUncheckedSourceTracks: true)
        let messages = Self.integrityMessages(results)
        if messages.isEmpty {
            alertMessage = "Library check complete — no audio problems were found."
        } else {
            // One result per meeting, one message per finding: the header counts recordings, so it
            // counts results, not lines (F505). And it counts a recording as having problems only
            // for a finding that is one (F638): the unchecked-tracks note says what the check could
            // not look at, so a recording that carries it is counted as not fully checked instead —
            // and a library whose only entries are notes is not told it has problems. A recording
            // can be in both counts. Every line, problem or note, stays in the body.
            func recordings(_ count: Int) -> String { "\(count) recording" + (count == 1 ? "" : "s") }
            let withProblems = results.filter { $0.findings.contains { $0.isProblem } }.count
            let notFullyChecked = results.filter { $0.findings.contains { !$0.isProblem } }.count
            var header: String
            if withProblems == 0 {
                header = "Library check found no audio problems, but \(recordings(notFullyChecked)) could not be fully checked."
            } else {
                header = "Library check found problems with \(recordings(withProblems))"
                if notFullyChecked > 0 {
                    header += ", and \(recordings(notFullyChecked)) could not be fully checked"
                }
                header += "."
            }
            header += " The recordings were not changed."
            alertMessage = ([header] + messages).joined(separator: "\n\n")
        }
    }

    /// Builds a read-only integrity descriptor for a meeting from its on-disk files. Returns nil for
    /// a meeting with no recording (nothing to check).
    /// The same read-only descriptor Verify Library builds, for Shrink's damage refusal (F795).
    func integrityDescriptorForShrink(_ meeting: MeetingRecord) -> MeetingIntegrityDescriptor? {
        integrityDescriptor(for: meeting)
    }

    private func integrityDescriptor(for meeting: MeetingRecord) -> MeetingIntegrityDescriptor? {
        guard !meeting.recordingPath.isEmpty else { return nil }
        let recordingURL = store.recordingURL(for: meeting)
        let directory = recordingURL.deletingLastPathComponent()
        let sourceTracks = Self.sourceTracks(in: directory)
        // F638: derived from the folder rather than recorded at Stop, so it also covers a manifest
        // that was written and later lost or damaged. An import has no raw tracks, so it never
        // qualifies; a capture whose manifest decodes has `sourceTracks` and is checked instead.
        let rawTracksWithoutManifest = sourceTracks.isEmpty
            && ["system-audio.f32", "microphone-audio.f32"].contains {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }
        return MeetingIntegrityDescriptor(
            recordingURL: recordingURL,
            sourceTracks: sourceTracks,
            indexDurationSeconds: meeting.duration > 0 ? meeting.duration : nil,
            rawTracksWithoutManifest: rawTracksWithoutManifest
        )
    }

    /// Maps integrity results into user-facing advisory lines. Presentation only.
    static func integrityMessages(_ results: [LibraryIntegrityResult]) -> [String] {
        results.flatMap { result in
            result.findings.map { describe($0, title: result.meeting.title, alongside: result.findings) }
        }
    }

    /// Decodes `source-tracks.json` (or the recovery variant) into descriptor source tracks. A
    /// missing or unreadable manifest yields no track checks — an imported meeting may have none.
    static func sourceTracks(in directory: URL) -> [MeetingIntegrityDescriptor.SourceTrack] {
        struct Manifest: Decodable {
            struct Track: Decodable {
                let file: String
                let frameCount: Int64
            }
            let systemAudio: Track
            let microphoneAudio: Track
        }
        for name in ["source-tracks.json", "source-tracks.recovered.json"] {
            let url = directory.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url),
                  let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { continue }
            return [
                .init(
                    name: "system",
                    url: directory.appendingPathComponent(manifest.systemAudio.file),
                    expectedFrameCount: manifest.systemAudio.frameCount
                ),
                .init(
                    name: "microphone",
                    url: directory.appendingPathComponent(manifest.microphoneAudio.file),
                    expectedFrameCount: manifest.microphoneAudio.frameCount
                ),
            ]
        }
        return []
    }

    /// `alongside` is every finding for the same recording, for the one sentence that depends on
    /// another: a link whose original is gone is offered no copy, so its line names none (F704 round 2).
    private static func describe(_ finding: IntegrityFinding, title: String, alongside: [IntegrityFinding] = []) -> String {
        switch finding {
        case .recordingMissing:
            return "“\(title)”: the recording file is missing from disk. The meeting entry was kept; its audio could not be found."
        case .recordingEmpty:
            return "“\(title)”: the recording file is empty."
        case .wavHeaderUnreadable:
            return "“\(title)”: the recording’s audio header could not be read."
        case let .wavTruncated(declaredBytes, actualBytes):
            return "“\(title)”: the recording looks truncated — its header expects \(declaredBytes) bytes but only \(actualBytes) are present."
        case let .sourceTrackFrameMismatch(track, expectedFrames, actualFrames):
            return "“\(title)”: the \(track) source track is shorter than recorded (\(actualFrames) of \(expectedFrames) frames)."
        case let .durationInconsistent(headerSeconds, indexSeconds):
            return "“\(title)”: the recording’s length (\(String(format: "%.1f", headerSeconds))s) doesn’t match its saved duration (\(String(format: "%.1f", indexSeconds))s)."
        case .recordingIsAlias:
            // F944: an import of a Finder alias before F705 copied the alias itself, not the recording
            // it points to. Nothing is resolved or rebuilt here — the user decides whether to import
            // the original again — and deleting the entry removes only the alias's bytes.
            return "“\(title)”: the recording file is a Finder alias — a pointer to a file somewhere else — not audio. It was imported from an alias by an earlier version of WhisperMeet, so this meeting has no audio of its own. If the original recording still exists, import it again; this entry can then be deleted."
        case .recordingIsSymbolicLink:
            // F704: an import of a link before F494 kept the link. Named with what to do, and where —
            // unless the original is gone, when the meeting page offers nothing (round 2).
            if alongside.contains(.recordingMissing) {
                return "“\(title)”: the recording file is a link to a file somewhere else, and that file is no longer there. It was imported from a link by an earlier version of WhisperMeet, so this meeting has no audio of its own. If you still have the original recording, import it again; this entry can then be deleted."
            }
            return "“\(title)”: the recording file is a link to a file somewhere else, not a copy. It was imported from a link by an earlier version of WhisperMeet, so it plays only while the original stays where it is, and backups leave it out. Open the meeting and choose Copy Linked Recording Into Library to keep a copy of its own."
        case .sourceTrackManifestMissing:
            // "Missing or unreadable", not "failed to write": the folder alone cannot say why.
            return "“\(title)”: its separate microphone and system tracks were not checked, because the file describing them (source-tracks.json) is missing or unreadable."
        }
    }
}

// MARK: - Interrupted Qwen-install reclaim (F33 — wires the tested setup-qwen-asr.sh recovery to launch)

extension AppModel {
    /// Reclaim an interrupted Qwen install on launch — but only when orphaned install artifacts
    /// actually exist under the runtime parent, so a clean launch (or a Mac that never installed Qwen)
    /// spawns nothing. A force-quit mid-install can strand the previous ~4 GB runtime in a
    /// `.Qwen3ASR-backup-*` dir while `Qwen3ASR/` is gone and Qwen reports "not installed"; the tested
    /// recovery-only reclaim restores it (or clears an incomplete one) without a manual reinstall
    /// (F33). Returns whether the reclaim was run. The reclaim itself is the injected
    /// `runQwenInstallRecovery` seam, so this hop is headless-testable without spawning a process.
    ///
    /// `runtimeDirectory` defaults to this model's library's `Runtime/Qwen3ASR` (F655) — the managed
    /// runtime in the app; a default argument cannot read an instance, hence the optional.
    @discardableResult
    func reclaimInterruptedQwenInstall(runtimeDirectory: URL? = nil) async -> Bool {
        let runtimeDirectory = runtimeDirectory ?? self.runtimeDirectory(for: .qwen)
        let parent = runtimeDirectory.deletingLastPathComponent()
        guard Self.hasOrphanedQwenInstallArtifacts(in: parent) else { return false }
        _ = await runQwenInstallRecovery(runtimeDirectory)
        return true
    }

    /// True when the runtime parent holds installer-owned orphan artifacts — a leftover backup or an
    /// abandoned staging directory from an interrupted Qwen install. Only the installer's hidden
    /// `.Qwen3ASR-backup-*` / `.Qwen3ASR-install-*` names match, so this never fires on a clean runtime
    /// (the live `Qwen3ASR/`, `venv/`, and helper carry none of these prefixes).
    nonisolated static func hasOrphanedQwenInstallArtifacts(in parent: URL) -> Bool {
        hasOrphanedInstallArtifacts(in: parent, for: .qwen)
    }

    /// Spawns the bundled `setup-qwen-asr.sh` in recovery-only mode over the runtime directory and
    /// returns its exit status. Runs off the main actor. Returns a non-zero sentinel if the bundled
    /// script is missing or the process cannot start.
    nonisolated static func spawnQwenInstallRecovery(runtimeDirectory: URL) async -> Int32 {
        await spawnInstallRecovery(runtimeDirectory: runtimeDirectory, for: .qwen)
    }
}

// MARK: - Interrupted local-summarizer install reclaim (F167 — completes the F33/F219 set)

extension AppModel {
    /// Reclaim an interrupted local-summarizer install on launch, only when orphaned artifacts
    /// actually exist — so a clean launch, or a Mac that never installed the summarizer, spawns
    /// nothing. Returns whether the reclaim ran.
    ///
    /// The installer's own reclaim is unchanged and already tested; this wires it to launch, which
    /// is the whole of F167. Before it, a force-quit mid-install left the previous model in a
    /// `.Summarizer-backup-*` directory and the feature reporting "not installed" until the user
    /// happened to open the installer again — which someone whose summaries had stopped working has
    /// no particular reason to do.
    ///
    /// `runtimeDirectory` defaults to this model's library's `Runtime/Summarizer` (F655).
    @discardableResult
    func reclaimInterruptedSummarizerInstall(runtimeDirectory: URL? = nil) async -> Bool {
        let runtimeDirectory = runtimeDirectory ?? self.runtimeDirectory(for: .summarizer)
        let parent = runtimeDirectory.deletingLastPathComponent()
        guard Self.hasOrphanedSummarizerInstallArtifacts(in: parent) else { return false }
        _ = await runSummarizerInstallRecovery(runtimeDirectory)
        return true
    }

    /// True when the runtime parent holds installer-owned orphan artifacts.
    ///
    /// Only the installer's hidden `.Summarizer-backup-*` / `.Summarizer-install-*` names match, so
    /// this never fires on a clean runtime — the live `Summarizer/` carries neither prefix. An
    /// unlistable parent reports false: a Mac that never installed the summarizer has no parent
    /// directory at all, and that is the common case rather than an error.
    nonisolated static func hasOrphanedSummarizerInstallArtifacts(in parent: URL) -> Bool {
        hasOrphanedInstallArtifacts(in: parent, for: .summarizer)
    }

    /// Spawns the bundled `setup-local-summarizer.sh` in recovery-only mode and returns its exit
    /// status. Runs off the main actor; returns a non-zero sentinel if the script is missing or the
    /// process cannot start.
    nonisolated static func spawnSummarizerInstallRecovery(runtimeDirectory: URL) async -> Int32 {
        await spawnInstallRecovery(runtimeDirectory: runtimeDirectory, for: .summarizer)
    }
}

// MARK: - Interrupted speaker-analysis install reclaim (F219 — mirrors the F33 Qwen wiring)

extension AppModel {
    /// Reclaim an interrupted speaker-analysis install on launch — but only when installer-owned
    /// orphans actually exist under the runtime parent, so a clean launch (or a Mac that never
    /// installed speaker analysis) spawns nothing. A force-quit mid-install can strand the previous
    /// runtime in a `.Diarization-backup-*` dir while `Diarization/` is gone and the app reports "not
    /// installed"; the installer's recovery-only branch restores it (or clears an incomplete one)
    /// without a manual reinstall. Returns whether the reclaim was run. The reclaim itself is the
    /// injected `runDiarizationInstallRecovery` seam, so this hop is headless-testable without
    /// spawning a process.
    ///
    /// `runtimeDirectory` defaults to `diarizationRuntimeDirectory` (a default argument cannot read
    /// an instance property, hence the optional).
    @discardableResult
    func reclaimInterruptedDiarizationInstall(runtimeDirectory: URL? = nil) async -> Bool {
        let directory = runtimeDirectory ?? diarizationRuntimeDirectory
        let parent = directory.deletingLastPathComponent()
        guard Self.hasOrphanedDiarizationInstallArtifacts(in: parent) else { return false }
        _ = await runDiarizationInstallRecovery(directory)
        return true
    }

    /// True when the runtime parent holds installer-owned orphan artifacts — a leftover backup or an
    /// abandoned staging directory from an interrupted speaker-analysis install. Only the installer's
    /// hidden `.Diarization-backup-*` / `.Diarization-install-*` names match, so this never fires on a
    /// clean runtime (the live `Diarization/` and its sibling runtimes carry none of these prefixes),
    /// nor on the `.Diarization-install.lock` file, whose staleness `shlock` already settles.
    nonisolated static func hasOrphanedDiarizationInstallArtifacts(in parent: URL) -> Bool {
        hasOrphanedInstallArtifacts(in: parent, for: .diarization)
    }

    /// Spawns the bundled `setup-speaker-diarization.sh` in recovery-only mode over the runtime
    /// directory and returns its exit status. Runs off the main actor. Returns a non-zero sentinel if
    /// the bundled script is missing or the process cannot start.
    nonisolated static func spawnDiarizationInstallRecovery(runtimeDirectory: URL) async -> Int32 {
        await spawnInstallRecovery(runtimeDirectory: runtimeDirectory, for: .diarization)
    }
}
