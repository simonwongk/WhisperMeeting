import Foundation

/// What `download_media` (F1108) saves: the video itself, or only its sound.
public enum SavedMediaKind: String, Sendable {
    case video, audio
}

/// The `yt-dlp` argument vectors, built purely so they are unit-tested without running anything — the
/// `LocalWhisperClient.commandArguments` precedent (F183). Three invariants are load-bearing and each is
/// asserted by a test:
///
/// - **`--` precedes the URL** in every vector (defense in depth against flag injection from a pasted
///   string, alongside `MediaSourceURL`'s leading-`-` rejection).
/// - **`--no-playlist`** in every vector, so a URL that names both a video and a playlist fetches the
///   video. It does nothing for a URL that names only a playlist or channel; the probe refuses those
///   (`MediaDownloadClient.parseProbe`, F495), because v1 imports a single item.
/// - **Audio is forced to 16 kHz mono 16-bit WAV named `recording`** — required so the interrupted-
///   recovery basename match and per-segment re-run (canonical RIFF/WAVE) keep working (Traps 1–2), and
///   so a Qwen-only user isn't handed an Opus/WebM file AudioToolbox can't decode.
///
/// NOTE: the core flags here are stable yt-dlp API; the exact ffmpeg post-processor recipe should be
/// confirmed against an installed `yt-dlp` before release (there is none in this environment) — recorded
/// as a gap on the ticket, not guessed silently.
public enum MediaDownloadArguments {
    /// The output basename the rest of the app requires (Trap 2). yt-dlp fills the real extension.
    public static let outputBasename = "recording"
    /// The caption fetch's output basename; yt-dlp writes each track as `captions.<lang>.vtt`.
    public static let captionsBasename = "captions"

    /// Probe metadata (title/duration/uploader/filesize/live) without downloading — this is what makes
    /// the storage guard and the duration warning possible before an unbounded fetch.
    ///
    /// `--ignore-config` is on every vector: without it a user's `yt-dlp.conf` is merged in silently, so
    /// what actually runs is not the contract these arguments are tested against (it could re-enable
    /// playlists, change the output template, or add post-processors).
    public static func probe(url: String) -> [String] {
        [
            "--ignore-config",
            "--dump-single-json",
            "--no-playlist",
            "--no-warnings",
            // Report sizes for the format that will actually be fetched. Without this the probe measures
            // the default (video+audio) selection, so the storage guard reserves far more than the
            // audio-only download needs and can refuse an import that would comfortably fit.
            "-f", "bestaudio/best",
            "--",
            url,
        ]
    }

    /// Download just the audio, transcoded to 16 kHz mono 16-bit WAV, straight into the meeting folder.
    public static func download(url: String, intoDirectory directory: String) -> [String] {
        let template = directory.hasSuffix("/")
            ? "\(directory)\(outputBasename).%(ext)s"
            : "\(directory)/\(outputBasename).%(ext)s"
        return [
            "--ignore-config",
            "--no-playlist",
            "--newline",                       // one progress line at a time, for the progress parser
            "-f", "bestaudio/best",
            "--extract-audio",
            "--audio-format", "wav",
            // Force 16 kHz mono 16-bit at the ffmpeg post-processing step, and suppress the metadata
            // ffmpeg would otherwise write. `-map_metadata -1 -fflags +bitexact` keep ffmpeg's WAV muxer
            // from emitting a LIST/INFO chunk (its encoder tag) between `fmt ` and `data`. When this was
            // written, this app's WAV readers — MeetingIntegrityChecker, the interrupted-recording
            // duration probe, and the per-segment clip slicer — all read the data-chunk size at the fixed
            // offset 40, so a LIST chunk made every link import read as damaged, a crash-recovered import
            // ~1 ms long, and segment re-runs slice metadata bytes as PCM. All three now walk the chunks
            // (F224, F435, F471); the flags stay as defence in depth, and the 16-bit mono part is still
            // what the per-segment re-run requires.
            "--postprocessor-args",
            "ExtractAudio+ffmpeg:" + extractionFFmpegArguments.joined(separator: " "),
            "-o", template,
            "--",
            url,
        ]
    }

    /// A saved copy's file name: the title cut to 150 bytes, so a long title in a 3-byte script still
    /// fits macOS's 255-byte name, then the site's id, so two videos with one title stay apart. `B`
    /// truncates in bytes (yt-dlp README, OUTPUT TEMPLATE: "`B` = **B**ytes"); yt-dlp itself replaces
    /// what a file name cannot hold, such as `/`.
    public static let savedCopyFilename = "%(title).150B [%(id)s].%(ext)s"

    /// Save the video itself, or only its sound, into a folder someone chose (F1108, `download_media`),
    /// and append the saved file's final path to `pathFile`.
    ///
    /// - **Video** sorts formats with `-S vcodec:h264,res,acodec:aac`: H.264 or an older codec first,
    ///   then the highest resolution, then AAC sound or older, merged into MP4. Without it, yt-dlp
    ///   2026.12.12 chose AV1 with Opus for a YouTube clip, which QuickTime does not play. The order of
    ///   the fields is the point: the shorter `codec:h264:m4a` ranks the sound before the resolution,
    ///   so given YouTube's 360p H.264 file that carries its own sound it picked that over 1080p H.264
    ///   plus separate sound (measured with yt-dlp's own sorter on a 1080p video's real format list).
    ///   `aac` rather than `m4a` as the sound's limit, because a format labelled plain `aac` ranks above
    ///   `mp4a` in yt-dlp's order, so the `m4a` limit put it below MP3. The cost is resolution where a
    ///   site offers more only in newer codecs: YouTube's H.264 stops at 1080p.
    /// - **Audio** takes the best M4A, or the best sound there is converted to M4A.
    /// - **`--print-to-file after_move:filepath`** reports the name after merging and conversion, which
    ///   the template alone cannot say ("Use `--print after_move:filepath` to get the name after all
    ///   post-processing is complete"). It is the file form because `--print` implies `--quiet`,
    ///   silencing the progress lines `ProcessGroupRunner`'s stall watch relies on, and implies
    ///   `--simulate` for any earlier stage; `--print-to-file` implies neither (yt-dlp 2026.12.12,
    ///   `yt_dlp/__init__.py:755-761`, where only `forceprint` sets `quiet` and `print_only`).
    /// - **`%` is doubled** in both paths, because yt-dlp reads them as output templates, where a lone
    ///   `%(` starts a field. A `$` cannot be escaped: yt-dlp passes both paths through
    ///   `os.path.expandvars` (`YoutubeDL._outtmpl_expandpath`), which has no escape on macOS, so the
    ///   caller refuses a folder that contains one.
    ///
    /// `--ignore-config`, `--no-playlist` and the `--` before the URL hold as for every vector here.
    public static func saveCopy(
        url: String, intoDirectory directory: String, kind: SavedMediaKind, recordPathTo pathFile: String
    ) -> [String] {
        let folder = templateLiteral(directory.hasSuffix("/") ? String(directory.dropLast()) : directory)
        let format: [String]
        switch kind {
        case .video:
            format = ["-S", "vcodec:h264,res,acodec:aac", "--merge-output-format", "mp4"]
        case .audio:
            format = ["-f", "bestaudio[ext=m4a]/bestaudio/best", "--extract-audio", "--audio-format", "m4a"]
        }
        return ["--ignore-config", "--no-playlist", "--newline"]
            + format
            + ["-o", "\(folder)/\(savedCopyFilename)"]
            + ["--print-to-file", "after_move:filepath", templateLiteral(pathFile)]
            + ["--", url]
    }

    /// A path as an output template reads it: every `%` doubled, so none starts a field.
    static func templateLiteral(_ path: String) -> String {
        path.replacingOccurrences(of: "%", with: "%%")
    }

    /// The ffmpeg options the import's audio extraction is given (`--postprocessor-args` above), as
    /// one list so recovery's own extraction (F453) cannot drift from the import's.
    public static let extractionFFmpegArguments = [
        "-ar", "16000", "-ac", "1", "-sample_fmt", "s16", "-map_metadata", "-1", "-fflags", "+bitexact",
    ]

    /// ffmpeg's arguments to finish an extraction yt-dlp was interrupted in (F453): what yt-dlp's
    /// `FFmpegExtractAudioPP` runs for `--audio-format wav` (yt-dlp 2026.08.19,
    /// `postprocessor/ffmpeg.py`: `-y -loglevel repeat+info -i file:<in> -vn -movflags +faststart
    /// <ExtractAudio args> file:<out>`), with three deliberate differences: `-nostdin`, because nothing
    /// feeds this process; `-f wav`, so the muxer does not depend on the output's name; and no
    /// `-movflags`, a MOV/MP4 muxer option the WAV muxer does not use. Both paths carry `file:` as
    /// yt-dlp does, so a name with a `:` or a leading `-` is never read as a protocol or an option.
    public static func finishExtraction(input: String, output: String) -> [String] {
        ["-nostdin", "-y", "-loglevel", "repeat+info", "-i", "file:\(input)", "-vn"]
            + extractionFFmpegArguments
            + ["-f", "wav", "file:\(output)"]
    }

    /// ffmpeg's arguments to decode a download Shrink cannot read with AVFoundation — a WebM/Opus one — into a
    /// 16 kHz 16-bit WAV that keeps its channels as they are, so Shrink can check them against its copy before
    /// it deletes the download (F1004). `repeat+info`, as `finishExtraction`, so the progress lines keep
    /// `ProcessGroupRunner`'s stall watch fed through a long decode; no `-ac`, so nothing is downmixed; and
    /// `-map 0:a`, every audio stream, so a download holding more than one fails (the WAV muxer takes one:
    /// "wav muxer does not support more than one stream of type audio", ffmpeg 8.1.2) instead of having one
    /// stream checked and the rest deleted unchecked. `file:` on both paths, as `finishExtraction`.
    public static func decodeForChannelCheck(input: String, output: String) -> [String] {
        ["-nostdin", "-y", "-loglevel", "repeat+info", "-i", "file:\(input)", "-vn", "-map", "0:a",
         "-c:a", "pcm_s16le", "-ar", "16000", "-f", "wav", "file:\(output)"]
    }

    /// `ffprobe` printing only the container's duration in seconds, one bare number, or `N/A` (F962):
    /// `-v warning` so the warning ffprobe prints when it estimates a duration from the bitrate
    /// reaches the output beside the number (an answer with anything beside it measures nothing),
    /// `-show_entries format=duration` for that one field, and `-of default=noprint_wrappers=1:nokey=1`
    /// for the value alone. The input is named `file:` as `finishExtraction` names its own, so a path
    /// is never read as a URL scheme.
    public static func probeDuration(input: String) -> [String] {
        ["-v", "warning", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", "file:\(input)"]
    }

    /// Best-effort caption fetch, pinned to `subLangs` (the video's own language from the probe) so an
    /// auto-**translated** track can never be adopted into the transcript (original-language invariant).
    public static func captions(url: String, intoDirectory directory: String, subLangs: String) -> [String] {
        let template = directory.hasSuffix("/")
            ? "\(directory)\(captionsBasename).%(ext)s"
            : "\(directory)/\(captionsBasename).%(ext)s"
        return [
            "--ignore-config",
            "--no-playlist",
            "--skip-download",
            "--write-subs",
            "--write-auto-subs",
            "--sub-format", "vtt",
            // `--sub-langs` is a pattern, not a literal code (it supports regex and an `all` keyword), and
            // the value comes from the site's own metadata — so it is sanitized before it gets here, or
            // a hostile `language` field could re-open the auto-translated-caption hole this pin closes.
            "--sub-langs", sanitizedSubLangs(subLangs),
            "-o", template,
            "--",
            url,
        ]
    }

    /// Keeps only a value shaped like a BCP 47 tag — a 2–3 letter language, then `-` subtags of 2–8
    /// ASCII letters or digits — and never `all`, yt-dlp's alias for every track, manual and automatic
    /// (F495). Nothing in that shape is regex syntax or yt-dlp's leading-`-` discard. Anything else
    /// becomes `none`, which matches no track, so no captions are fetched — the safe direction, since
    /// captions are an optional reference.
    static func sanitizedSubLangs(_ raw: String) -> String {
        let tag = #"\A[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*\z"#
        guard raw.count <= 20, raw.lowercased() != "all",
              raw.range(of: tag, options: .regularExpression) != nil else { return "none" }
        return raw
    }
}
