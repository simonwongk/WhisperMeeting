import Foundation
import Testing
@testable import WhisperCore

// F1108 — saving a copy of a linked video into a folder the caller names, for `WhisperMeet --mcp`'s
// `download_media`. The argument vector is checked as F183's are. The client is then run against a
// fake yt-dlp that writes a file where the vector says to, and records its path as
// `--print-to-file after_move:filepath` would.

private func endsWithSeparatedURL(_ args: [String], _ url: String) -> Bool {
    args.count >= 2 && args[args.count - 2] == "--" && args[args.count - 1] == url
}

private func value(after flag: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
    return args[index + 1]
}

@Test("A saved video is an MP4 that prefers H.264 at the highest resolution, with AAC, URL after -- (F1108)")
func saveCopyVideoArguments() {
    let url = "https://youtu.be/abc"
    let args = MediaDownloadArguments.saveCopy(
        url: url, intoDirectory: "/Users/me/Movies", kind: .video, recordPathTo: "/tmp/x/path.txt")
    #expect(args.first == "--ignore-config")
    #expect(args.contains("--no-playlist"))
    #expect(args.contains("--newline"))
    // `res` second: `codec:h264:m4a` ranks the sound before the resolution, so YouTube's 360p
    // H.264-with-sound file beat 1080p H.264 video plus sound (measured with yt-dlp 2026.12.12).
    #expect(value(after: "-S", in: args) == "vcodec:h264,res,acodec:aac")
    #expect(value(after: "--merge-output-format", in: args) == "mp4")
    #expect(value(after: "-o", in: args) == "/Users/me/Movies/%(title).150B [%(id)s].%(ext)s")
    #expect(value(after: "--print-to-file", in: args) == "after_move:filepath")
    #expect(value(after: "after_move:filepath", in: args) == "/tmp/x/path.txt")
    #expect(!args.contains("--extract-audio"))
    #expect(endsWithSeparatedURL(args, url))
}

@Test("A saved audio-only copy is extracted to M4A, with no merge (F1108)")
func saveCopyAudioArguments() {
    let url = "https://youtu.be/abc"
    let args = MediaDownloadArguments.saveCopy(
        url: url, intoDirectory: "/Users/me/Music/", kind: .audio, recordPathTo: "/tmp/x/path.txt")
    #expect(value(after: "-f", in: args) == "bestaudio[ext=m4a]/bestaudio/best")
    #expect(args.contains("--extract-audio"))
    #expect(value(after: "--audio-format", in: args) == "m4a")
    #expect(!args.contains("--merge-output-format"))
    #expect(!args.contains("-S"))
    #expect(value(after: "-o", in: args) == "/Users/me/Music/%(title).150B [%(id)s].%(ext)s")
    #expect(endsWithSeparatedURL(args, url))
}

@Test("A % in the folder or the record file is escaped, so yt-dlp does not read it as a template field (F1108)")
func saveCopyEscapesPercent() {
    let args = MediaDownloadArguments.saveCopy(
        url: "https://youtu.be/abc", intoDirectory: "/Users/me/50% done", kind: .video,
        recordPathTo: "/tmp/a%b/path.txt")
    #expect(value(after: "-o", in: args) == "/Users/me/50%% done/%(title).150B [%(id)s].%(ext)s")
    #expect(value(after: "after_move:filepath", in: args) == "/tmp/a%%b/path.txt")
}

// MARK: - The client, against a fake yt-dlp

private func temporaryFolder(_ name: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("SaveCopyTests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// A yt-dlp that saves a file where `-o` says, named from a fixed title, and appends its path to
/// the `--print-to-file` file — or, by `mode`, records nothing, or fails as yt-dlp does.
private func fakeDownloader(in folder: URL, mode: String) throws -> URL {
    let script = folder.appendingPathComponent("yt-dlp")
    try Data("""
    #!/usr/bin/python3
    import os, sys
    args = sys.argv[1:]
    mode = \(mode.debugDescription)
    if mode == "fail":
        sys.stderr.write("ERROR: [youtube] abc: Video unavailable. This video has been removed by the uploader\\n")
        sys.exit(1)
    template = args[args.index("-o") + 1].replace("%%", "%")
    record = args[args.index("after_move:filepath") + 1].replace("%%", "%")
    folder = os.path.dirname(template)
    extension = "m4a" if "--extract-audio" in args else "mp4"
    path = os.path.join(folder, "Fake clip [abc]." + extension)
    print("[download] 100% of 1.00MiB", flush=True)
    open(path, "wb").write(b"media")
    if mode != "silent":
        open(record, "a").write(path + "\\n")
    """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return script
}

@Test("saveCopy creates the folder and returns the path yt-dlp recorded (F1108)")
func saveCopyReturnsTheRecordedPath() async throws {
    let root = try temporaryFolder("ok")
    defer { try? FileManager.default.removeItem(at: root) }
    let client = MediaDownloadClient(executableURL: try fakeDownloader(in: root, mode: "ok"))
    let target = root.appendingPathComponent("New 50% folder", isDirectory: true)

    let video = try await client.saveCopy(url: "https://youtu.be/abc", into: target, kind: .video)
    #expect(video.lastPathComponent == "Fake clip [abc].mp4")
    #expect(video.deletingLastPathComponent().resolvingSymlinksInPath() == target.resolvingSymlinksInPath())
    #expect(FileManager.default.fileExists(atPath: video.path))

    let audio = try await client.saveCopy(url: "https://youtu.be/abc", into: target, kind: .audio)
    #expect(audio.lastPathComponent == "Fake clip [abc].m4a")
}

@Test("saveCopy fails as missing output when yt-dlp records no path (F1108)")
func saveCopyWithoutARecordedPathFails() async throws {
    let root = try temporaryFolder("silent")
    defer { try? FileManager.default.removeItem(at: root) }
    let client = MediaDownloadClient(executableURL: try fakeDownloader(in: root, mode: "silent"))
    await #expect(throws: MediaDownloadError.missingOutput) {
        _ = try await client.saveCopy(url: "https://youtu.be/abc", into: root, kind: .video)
    }
}

@Test("saveCopy passes yt-dlp's failure on as the classified explanation (F1108)")
func saveCopyClassifiesFailure() async throws {
    let root = try temporaryFolder("fail")
    defer { try? FileManager.default.removeItem(at: root) }
    let client = MediaDownloadClient(executableURL: try fakeDownloader(in: root, mode: "fail"))
    let expected = MediaDownloadError.failed(MediaDownloadFailureClassifier.classify(
        stderr: "ERROR: [youtube] abc: Video unavailable. This video has been removed by the uploader\n"))
    await #expect(throws: expected) {
        _ = try await client.saveCopy(url: "https://youtu.be/abc", into: root, kind: .video)
    }
}
