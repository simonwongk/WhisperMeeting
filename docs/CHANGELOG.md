# Changelog

Improvement work on WhisperMeet. The earlier autonomous rounds followed design → implementation (TDD
for pure logic) → `swift test` + `swift build` → adversarial multi-agent review → confirmed fixes →
build and deploy. Later maintenance cycles record their own verification and deployment status
explicitly. The test suite has grown steadily from 28 across rounds — see each cycle's own recorded
count below for the figure at that point. Non-negotiable invariants (local-only except Claude summaries;
recording is the source of truth; speaker labels only as explicit local anonymous analysis, never an
identity claim; original language only) are preserved. Entries written before 2026-09-13 were made
while the invariant read "no diarization"; see `PRODUCT_SPEC.md` for the amended boundary.

## Fix — an agent's transcription came back without its words, 2026-12-19 (F1114)

After Claude Desktop was restarted with `download_media`, the Claude Code session inside it downloaded a test video and
transcribed it, but got back only `{"engine":"qwen3-asr","language":"en","segmentCount":3,…}`. `transcribe_audio` sent
the transcript as text, next to a structured part that only described it. That client shows only the structured part
when there is one, and the MCP spec allows this, because it expects the text to be that same JSON. `transcribe_audio`
now sends only the text, with its header line naming the engine, language and length, so every client shows the
transcript, and it is still sent once, which matters for a client's output cap. `local_models_status` adds its report
lines to its structured part, so "needs FFmpeg" is not reduced to `false`. `summarize_text` and `download_media`
already carried everything in both parts.

## Feature — agents can download a video into a folder they choose, 2026-12-18 (F1108)

Claude Desktop, connected to `WhisperMeet --mcp`, told the user it had no way to download a video. The user asked for the
app's downloader to be offered too, with video and a folder of their choosing. `download_media` takes a link and an optional
folder (absolute or `~/`, created if missing, `~/Downloads` by default) and saves one video as an MP4. It asks yt-dlp for
H.264 with AAC, because yt-dlp's own first choice for a YouTube clip was AV1 with Opus, which QuickTime does not play.
`audio_only` saves just the sound as M4A. The tool returns the saved path, which `transcribe_audio` accepts. It refuses
playlists, channels and live streams, any folder inside WhisperMeet's data folder (also when reached through `..` or a
symbolic link), and a Mac without the downloader or FFmpeg, saying how to install them. It does not wait behind a model
job. Verified through a real stdio session against the release build on a 19-second YouTube clip. The video came back
as H.264 with AAC, which AVFoundation reports playable, in 4.7 s; the M4A came back in 3.9 s. Qwen3-ASR then transcribed
the saved MP4. An
independent review found two problems, both fixed. The first format choice ranked sound before resolution, so it would
have saved YouTube at 360p whenever a 360p file with its own sound was offered; it now keeps 1080p, checked with yt-dlp's
own sorter. yt-dlp also expands `$NAME` in a folder path, so such a folder is refused, and the saved file's location is
checked after every download. Filed:
yt-dlp warns that it has no JavaScript runtime for YouTube (F1109), no progress is reported during a long download
(F1110), and a cancelled download may leave partial files in the folder (F1111).

## Feature — other AI agents can use the on-device models, 2026-12-15 (F1101)

The user asked whether other AI agents could call WhisperMeet's local models; none could. `WhisperMeet --mcp` is now a
Model Context Protocol server on stdio, registered once with
`claude mcp add whispermeet -- /Applications/WhisperMeet.app/Contents/MacOS/WhisperMeet --mcp`
(or the same with `codex mcp add`). It offers four tools: `transcribe_audio` (Whisper Large, Whisper Turbo or Qwen3-ASR on
a file the agent names), `summarize_text`, `ask_local_model` (Gemma 3 4B, kept loaded for five minutes after its last
answer) and `local_models_status`. It reads only what the agent hands it, never the library, refuses a model that is not on
disk rather than downloading it, and runs one job at a time in each agent's copy of the server. Verified with a real stdio
session against the installed Qwen3-ASR and Gemma models, and Claude Code 2.1.337 connected to it and listed the tools.
Not yet run against a real Whisper model, because neither checkpoint is fully downloaded on this Mac (F1102). An
independent review before merge found ten problems, among them a request split at a Unicode line separator and a cancel
that did not stop the language model; all are fixed or filed. The newer stateless protocol revision (F1103), progress and
output size for long transcriptions (F1104) and cancelling during the mixing step (F1105) are filed.

## Maintenance cycle — one ticket at a time: 67 closed, 2026-10-21 to 2026-10-22

One session (whisper-1f) worked the board after Wave 8 one ticket at a time, each test-first, gated in its own worktree, pushed and
watched to a green CI run before it was closed. The user answered three questions in chat, each recorded on its ticket: first-name
corrections start unticked (F1064); mixing Shrink stayed off until its check was rebuilt and reviewed (F998); then it was turned on
(F1071). A second session (whisper-code-review) then reviewed the F1071–F1076 closures and filed eleven tickets: five were shown
by the code to be invalid or duplicates, one it closed itself, and five were fixed (F1078, F1080, F1085–F1087). The full trail is in
the ticket log under each ID.

**What changed for the user**
- **Shrink of recordings with several audio tracks or more than two channels is on (F998, F1071–F1076).** OBS files, multi-microphone
  recordings and the like now shrink. The check that every track is in the copy was rebuilt: the mixer keeps its own read, the copy is
  fitted against exactly that, and a second read of the recording, lined up with it, must agree channel by channel. False refusals of
  good copies went from 3 in 60 to none in 150, and a 30-minute ffmpeg-made file that the first version refused in every run now passes.
  Three independent reviews found what is fixed above; the known gaps the user accepted are named on F1071. Originals go to the Trash
  (F1040). When the copy cannot be checked, the alert now says why instead of calling the recording unreadable (F1078), and the
  comparison of the two reads is about 18 times faster on 16 channels (F1080). Not fixed: a resumed, interrupted Shrink of such a
  file often keeps its leftover and needs another try (F1075, wontfix).
- **Shrink, otherwise (F1040, F1058, F1059, F1062, F1074).** Shrink moves the original to the Trash instead of deleting it. A download
  decode longer than measured is no longer trusted. Second Opinion and other per-meeting jobs wait for a Shrink of that meeting. An
  Opus MP4 import shrinks. Scratch an interrupted Shrink left is cleared by the next.
- **Vocabulary and corrections (F1064, F1039, F1052, F1030, F1057).** A correction that would turn one first name into another arrives
  unticked; short common words and numerals are no longer proposed toward short terms; names restored from the full vocabulary are
  protected from the refiner; a BOM-less Chinese import can no longer come out as UTF-16 garbage. Keep Together stays as it is (F1057,
  wontfix).
- **Ask (F392, F1065, F1060, F841, F1048).** Answers only meaning finds are no longer buried by keywords: an English question over Mandarin
  speech finds its passage; search by meaning is about 15 times faster at 20,000 rows; leaving and returning to Ask mid-indexing no longer
  falls back to keyword search.
- **Saving and quitting (F1034, F1054, F1036, F1055, F1056, F1041).** The quit question also counts a dictation whose history save was
  refused, and a meeting save lost to another copy; a cleared title field no longer beats a rename from another window; action items
  keep their typed text across a re-summarize; an index holding `-1e400` no longer crashes the app at every launch.
- **Recording and dictation (F1050, F1049, F1061, F1067, F693, F924, F925, F926, F1051).** Drift steering survives a Mac sleep; a
  recording's time is its start, in the zone it was recorded in; a model download is not stopped for the time the Mac slept; choosing ⌘
  or ⌃ alone as the trigger asks first; the menu bar's failed-dictation line is cut at a word.
- **Installer (F824, F825).** A Repair resumes the 1.6 GB dictation-model download instead of starting over; `hf-xet` is pinned.

**Verification.** Every ticket closed with its failing-before test, its gate and its CI run in the log. Two pushes went red: on
`38c8c86b` F901's slow-download test changed its estimate too rarely for a slow runner (fixed by F1070), and on `e45d69ab` F1072's
test did not compile on the runner's Swift 6.1, though it did on the developer's newer compiler (fixed by `88ff1e43`); the next run
was green each time. CI's known issues are F957's deliberate timeout test (two on the runner, one locally).

## Maintenance cycle — Wave 8: 123 tickets closed, 2026-10-16 to 2026-10-18

Ten lanes, each worked test-first in its own worktree and reviewed by a second agent; Shrink (which deletes audio) had two reviews
in its first round and one in each later round. Most lanes went through two or three rounds. The full trail is in the ticket log
under each ID. The user answered over twenty questions in chat; each answer is recorded on its ticket. Four lanes did not run (test
hygiene, scripts and installers, docs, the dictation trigger): the user asked to pause after the current batch.

**What changed for the user**
- **Shrink (F1004–F1009, F1013, F1028, F1037, F799, F803).** A download macOS cannot read is decoded with ffmpeg and checked before
  anything is deleted; Shrink removes only the exact file it measured; an Opus MP4 no longer crashes it; a transcription asked for
  during a Shrink waits for it; a "channels cancel" refusal is remembered for the session. Shrinking mixed recordings stays off
  (F998), and 5.1 recordings stay refused (F999, the user's choice).
- **Dictation (F768, F847, F692, F1016, F1015, F1029, F988, F853 and others).** "Wang老师" becomes 王老师 when the name is in the
  vocabulary, capitalised surnames included; a Chinese script setting starts on Simplified on this Mac; a clipboard that does not
  answer no longer freezes the app; a dictation cut short is pasted and the pill says the end may be missing; the vocabulary
  switch works with Qwen.
- **Library saves and recovery (F580, F578, F620, F670, F611, F699, F990, F704, F753 and others).** Forget History also clears the
  backup copy at once; quitting asks only when its save was refused; conflict copies are never deleted automatically; the
  restore message says correctly what comes back; a recording imported as a link can be copied into the library.
- **Meetings (F609, F907, F713–F715).** A delete sets the folder aside atomically first; the weekly history clean-up at 1,000
  meetings went from 18.7 s to 4.2 s at launch.
- **Transcription (F624, F660, F869, F901, F903, F996).** A failed run keeps its full log; a stalled first model download stops
  with a reason; Second Opinion shows lines the engines split differently but agree on as agreeing.
- **Vocabulary and rules (F994, F995, F1002, F1003, F816, F818, F966, F1000).** Names and numbers are better protected; a row
  beside the right spelling arrives unticked; long reviews are checked page by page; a Keep Together button protects compounds.
- **Ask, exports and windows (F740, F786, F838, F840, F383, F802, F987 and others).** Captions of a link import can be compared
  read-only; notes.md dates use the recorded zone; a summary says when its transcript changed; error alerts never show a bare
  case number.
- **Recording (F556, F930, F982, F984).** A drifting device clock is steered by single frames instead of 10 ms of silence.

**How it was checked.** The suite went from 3367 to 3742 tests; the full gate passed on `5362bef`. Reviews sent work back in
almost every lane; the deletion and privacy findings were all fixed before the push. 48 tickets, F1015–F1062, were filed during the wave.

**What is not claimed.**
- Nothing was clicked through on screen; the optional recordings are in `NEEDS_HUMAN.md`.
- F1013's macOS 15 behaviour was confirmed by the push's CI log (F1044, run 39107384409). CI's test time is now 679 s of its 900 s watchdog (F1063).
- Not yet installed.

## Maintenance cycle — Wave 7: 58 tickets closed, 2026-10-13 to 2026-10-16

Eight lanes, each worked test-first in its own worktree and reviewed by a second agent. Shrink's audit of mixed copies was reviewed
twice, and its stereo rule four times over four rounds. The full trail is in the ticket log under each ID. The user answered in chat on
2026-10-15 that Shrink should refuse any stereo recording whose channels cancel when mixed. They gave that answer after an earlier
answer had rested on a bound I had stated wrongly and then corrected.

**What changed for the user**
- **Stereo Shrink (F1001).** Shrink keeps full size any two-channel recording whose channels cancel when mixed into one. It also keeps any
  recording whose channel layout the compression is measured to leave a channel out of, in WAV, CAF and AIFF alike. It says why.
  Before this, a mid/side recording could lose its side voice. Some recordings with nothing to lose are now kept too (spaced microphones,
  Haas widening). One ordinary test file in 59 is newly refused. What is still not caught is listed in the letter (F1009).
- **Shrink of mixed recordings (F980, F978, F953, F979).** It stays off. Its audit turned away about a third of good copies of tracks that
  share sound, so turning it on is F998. Averaging a track's channels was measured to change no word at −10 to −20 dB (F979).
- **Reasons for greyed controls (F800, F832, F843).** Shrink's refusal is written under its button. Transcribe Again and the alignment
  notice say why they are greyed. A restore refused for a queued transcription names that meeting.
- **The recording window (F959, F960, F969, F970).** The health panel leads with the worst warning. A track whose audio is not saved no
  longer reads "Silent". A changed write-failure advice is announced again. A failed Stop no longer carries its title into the next
  recording.
- **Library saves and recovery (F905, F908, F912, F933–F936).** A missing vocabulary or rules file with a readable backup is called
  missing, not damaged. An unsaved finished recording beside an empty index no longer opens the library read-only. A long link-import
  conversion at launch is finished in the background instead of asking for a second download.
- **Link imports and leftovers (F943, F944, F961, F962, F965, F975, F976).** Only one link import runs at a time across windows. Quit stops
  recovery's ffmpeg. Finder-locked and alias imports from older builds are handled or named. A WebM import recovered before Wave 6 can
  be shrunk. Leftover temp files are swept, including on volumes without file locking.
- **Rules and vocabulary (F914–F916, F920, F921, F967, F968, F972).** Apply Replacement Rules handles every occurrence in one pass, off
  the main thread. Vocabulary proposals land where they were scored, keep possessives, handle extra words, and cost less. Chinese
  sound-alike proposals no longer rename other real words or people, and can now propose near-homophones such as 预选 → 预算.
- **Tests and docs (F710–F788, F806, F879, F882, F883, F886, F896, F937, F957, F958, F963, F977).** Tests wait against deadlines and
  never read the real Application Support. Stale doc comments and README and RECOVERY.md sentences were corrected. This changelog
  gained Wave 3 and Wave 4 entries. The F974 report was measured and closed invalid, because the mixing cost is linear.

**How it was checked.** The suite went from 3211 to 3367 tests. The first push (`00d3156`) failed CI: the suite took 623.9 s on the runner and tripped the 600 s hang watchdog, and one Shrink test assumed every macOS reads the same files. The fix gave the watchdog 900 s (F1012), cut a test's repeated reference scans from 31 s to 3 s (F1011, the app's own pass had not slowed), and made the Shrink test ask what this host can read. The full gate then passed on `b003618`, and CI passed there with the tests taking 519 s. Reviews sent work back in stereo
Shrink (a wrongly stated bound, then a round that deleted files the first round kept), library recovery (F936), link-import leftovers (F976,
F962), Chinese corrections (F916) and a doc comment (F896). All were fixed before the push. 33 new tickets were filed (F982–F1014).

**What is not claimed.**
- Nothing was clicked through on screen. The sitting is F1010 in `NEEDS_HUMAN.md`.
- The dictation lane (F922, F923, F925, F926, F901, F903, F853) did not run this wave. Those tickets stay open.
- Shrinking a three-hour stereo recording may take minutes with no progress shown (F1008).
- On macOS 15, Shrink keeps three kinds of stereo file it cannot read there (F1013). Nothing is lost.

## Maintenance cycle — Wave 6: 28 tickets closed, 2026-10-12

Five lanes, each test-first in its own worktree and reviewed by a second agent; Shrink (the step that deletes audio) was reviewed twice. The
full trail is in the ticket log under each ID. The user's answers in chat on 2026-10-12 decided F942 (mix all tracks; keep refusing Shrink for
now), F932 (name the track), the disk case (keep "stop"), and that dictation timings and mixed-transcript notes stay off screen.

**What changed for the user**
- **Recording (F928, F929, F931, F932).** Start is held while a failed Stop rebuilds the meeting; quitting waits for a save but gives up after 30 s
  without progress (time asleep not counted); a microphone whose audio cannot be saved says so, naming the track without "stop" when the rest is
  still recording.
- **Link imports (F893–F895, F945–F948).** Quit stops yt-dlp and ffmpeg; each window's sheet stops only its own import; the sheet says "Fetching
  captions…"; recovery keeps a half-written WAV unless the download is measured complete, works on volumes without file locking, and measures
  VBR MP3s correctly; a recovered WebM import can be shrunk.
- **Shrink and mixing (F941, F942, F949, F955).** Link imports shrink again. A recording with several tracks or more than two channels is mixed
  into one for transcription, so both sides of a call are heard. Shrink keeps refusing those recordings until its check of a mixed copy is proven
  (F980): the second review showed two ways a mixed copy could pass while missing a track. Shrink's delete step and an interrupted Shrink's
  resume now remove only what was measured.
- **Dictation (F878, F892, F897, F898, F900).** A stop during the helper's start is immediate; each dictation keeps its timings for diagnosis
  (not shown); the model download's leftovers and lock are handled; a partial Intel checkpoint is not "ready".
- **Text tools (F938–F940, F950–F952, F971).** "Mr. Bill" and "U.S." no longer start sentences for replacement rules; decomposed accents are
  part of a word; long vocabulary terms are corrected whole; a correction whose line changed after review is skipped and said; the review sheet
  is faster.

**How it was checked.** The suite went from 3055 to 3211 tests; the full gate passed on `206c33a`. Reviews found MUST-FIXes in Shrink/mixing
(twice), link-import recovery and a correction-placement hole, all fixed before the push. 23 new tickets were filed (F959–F981), most low;
F978/F980 (mixed-copy audit), F971 (fixed in the wave) and F959 are medium.

**What is not claimed.**
- Nothing was clicked through on screen; the sitting is F981 in `NEEDS_HUMAN.md`.
- 5.1/quad recordings still cannot be shrunk (F953, with F980).
- Installed to `/Applications` on 2026-10-12, after the user quit the open app.

## Maintenance cycle — Wave 5: 55 tickets closed, 2026-10-08 to 2026-10-12

A batch of eleven lanes, each worked test-first in its own worktree, each reviewed by a second agent that reverted
fixes and watched their tests fail; every MUST-FIX a review found was fixed and re-checked before the batch was gated.
The full trail is in the ticket log under each ID.

**What changed for the user**
- **Long recordings (F533, the user's choice).** Whisper transcribes a recording over 45 minutes in pieces of at most
  45 minutes, cut at quiet moments, then joins the times; no process builds the spectrogram of the whole file, so a
  three-hour meeting no longer needs ~15 GB. A review found the app itself holding ~115 MB per audio-hour while cutting;
  fixed (F910).
- **Saving the library (F526, partly; F864).** At 1,000 meetings an edit costs about 0.45 s instead of 2 s, and the first
  edit after launch about 0.5 s instead of 6.4 s; the bytes on disk are unchanged. Moving saves off the main thread was
  not done (F907). A brand-new library's first save can no longer overwrite another copy's.
- **The dictation model's first download (F826, F828–F830, F859, F860).** A bad network reply keeps the partial download
  instead of discarding it; the files are pinned and hash-checked; two downloads cannot run at once; the app shows a
  percentage. A verified model file is never deleted because the server reports a different size (review MUST-FIX).
- **Link imports (F453, F911, F479, F791).** Stop during a link import leaves nothing behind. An import interrupted
  mid-conversion is finished at the next launch instead of being listed as unreadable with advice to delete the only
  complete copy. A read-only library no longer raises an alert on every meeting opened. Error reports hide more of a
  file path.
- **Transcript tools (F858, F819, F820, F817 partly, F743, F755, F839, F850).** A lower-case replacement rule also fixes the
  word at the start of a sentence (the user is asked whether to go further, F913). Correct Toward Vocabulary keeps
  punctuation where it was and stops proposing changes to correct multi-word terms; Chinese sound-alikes are proposed
  unticked. Subtitle export shows "<", ">" and "&" correctly. Ask searches meetings without timestamps and answers the
  question its passages were found for.
- **Dictation trigger key (F683, F684, F686, F687, F691).** Choosing a key stops when the app goes to the background, and
  pressing your current F-key re-chooses it; a failed dictation's reason stays in the menu-bar menu.
- **Imports, the watched folder and Shrink (F705, F706, F707, F709, F711, F716, F801, F804).** Finder aliases and locked
  files import correctly; Shrink refuses any recording with several tracks or more than two channels rather than
  deleting all but the first (the user is asked about mixing, F942).
- **Quitting while a recording saves, and two copies of the app (F808, F809, F810, F812, F734, F744, F888; F863, F865,
  F881, F884, F885, F887, F844, F909).**

**How it was checked.** The suite went from 2785 (Wave 4) to 3055 tests, including the dictation-speed session's F890/F891
commits pushed with this batch. The first full gate failed one test that waited a fixed second across a 1.1 s pill (F956,
fixed; the rest of that pattern is F957); the second passed on `38ccae6`. CI then failed to compile one test on the runner's
Swift 6.1 (an `ArraySlice + PrefixSequence` the local 6.3 accepted), fixed in `1f946a2`; CI run 38194480077 is green on it.
55 tickets closed: 52 fixed, F526 and F817 partly (follow-ups F907, F916), F736 won't-fix. 65 new tickets were filed along the
way (F893–F957), most low.

**What is not claimed.**
- Nothing on screen was clicked through; the sitting is in `NEEDS_HUMAN.md` (F904).
- The memory saving on a real 45-minute piece is unmeasured (F902).
- Installed to `/Applications` on 2026-10-12 (after the user quit the open app). The letter's four questions were answered the same
  day: F913 and F899 closed, F942 (mix all tracks) and F932 (the one-track warning's wording) are open work.

## Maintenance cycle — Wave 4: 33 tickets closed, 2026-10-07 to 2026-10-08

Six lanes, each worked test-first in its own worktree and reviewed by a second agent; three reviews found a MUST-FIX (a
safety copy's Remove that could reach a live meeting's audio, a storage notice cleared twice per OK, an F-key tap that let
go of its lock before it was detached), each fixed before the push. The full trail is in the ticket log under each ID. The
user's answers in chat on 2026-10-07 decided F821, F664 and F833 (Wave 3's questions), F855 (list the safety copies), F846
(ship the speech detector inside the app) and F823 (refuse a dictation press during the first download).

**What changed for the user**
- **History and restore safety copies (F649, F677, F664, F833, F855).** The saved history's protected copy keeps holding
  after a deleted meeting is shredded from it or its ledger is lost, unreadable or set aside. A deleted meeting's audio
  leaves the restore safety copies when its week ends. "Two versions of the meeting library were found" has a **Keep the
  Version on Disk** button. Settings ▸ Meeting library lists each safety copy with its date and size, and **Remove…**
  deletes one only after asking.
- **Two copies of the app on one library (F662, F667, F663, F669).** A recording, transcript or summary finished while the
  conflict banner is up is saved, not dropped, and a stopped recording appears in the list at once. A vocabulary or rule
  change that loses to the other copy is made again to that copy's list. The history notice survives an OK on another
  message.
- **Transcripts, Ask and delete (F837, F849, F831, F658, F873, F870, F867).** An emptied transcript counts as edited.
  Applied corrections can be undone (Edit ▸ Undo). Second Opinion no longer offers a Replace that runs into a neighbouring
  line. A meeting transcribed before 2026-09-17 and never edited shows its quality flags again instead of reading as
  hand-edited. Delete refuses, and says why, a meeting whose folder Shrink, Rebuild Audio or the notes backfill is still
  writing; the search-index save can no longer land inside a delete.
- **Dictation (F821, F823, F689, F851, F846).** Replacement rules apply to Quick Dictation before pasting, leaving email
  addresses, links and host names alone. The first model download is shown, and a press during it is refused with the
  reason. A speech detector shipped in the app keeps a silent press in a noisy room from pasting anything with Whisper
  Turbo.
- **Recording (F659, F703, F462, F856, F875, F876, F877).** A microphone with three or more channels, or one that delivers
  interleaved channels, records sound instead of silence or nothing; one such format crashed the capture (F856). The at-risk
  warning fires when only one track stops saving. The free-space reading refreshes during a recording, off the capture
  queue. Four more corrupt-but-decodable values no longer crash the app.
- **Tests (F646, F647, F441, F442, F866).** The tests no longer touch the user's Keychain, Preferences or crash reports, and
  four tests that could not fail now can.

**How it was checked.** The suite went from 2616 (Wave 3) to 2785 tests; the integrated gate passed, and CI run 37809974203
is green on `2c392fe` (898 s). All 33 closed `fixed`. New tickets F854–F889 were filed along the way; F889 is the letter.

**What is not claimed.**
- Nothing was clicked through on screen; the sitting is F889 in `NEEDS_HUMAN.md`. Its multi-input hardware check (F857) was
  closed on 2026-10-12: the user has no such device.
- The 139,668 preference files earlier test runs left in `~/Library/Preferences` (counted by F442) were not removed in this
  wave; with the user's consent they were deleted during Wave 5 (140,764 files, five belonging to another app kept).
- Lanes planned for this wave but not run here — link-import recovery (F453, F479, F791, F438), the save path (F526) and
  long recordings (F533) — went to Wave 5.
- Installed to `/Applications` on 2026-10-08.

## Maintenance cycle — Wave 3: 81 tickets closed, 2026-09-28 to 2026-10-07

Fourteen lanes (A–M and O), each worked test-first in its own worktree and reviewed by a second agent, interrupted by two
usage limits, a network outage and a week's gap, while another session landed the low-severity sweep and Shrink entries
below. On 2026-10-07 the user asked for one full gate at a time on this Mac, so lanes ran only targeted tests under a shared
lock and the integrator ran one gate at the end. Three fixes follow planner's picks the user accepted unchanged ("go with
every recommendation"): F527, F547 and F565; F586 follows the user's own choice of 2026-09-28. The full trail is in the
ticket log under each ID.

**What changed for the user**
- **The library's saved history (F517, F553, F527, F604, F648, F650, F688).** A wipe like 2026-08-14's stays recoverable
  past 64 later saves; a library past about 570 meetings keeps its hour, day and week versions; saves after a restore are
  kept and ordered first; a history folder that cannot be kept or listed is said once per session instead of failing
  silently.
- **Deleting from history, and two copies (F603, F552, F642, F457, F571, F665, F668, F680).** A deleted meeting's text
  leaves every kept version on time, even after a launch with the clock behind; Forget History is refused on a read-only
  library, whose history is the way back; a rename, delete, tag or pin that loses to another copy now offers the conflict
  choice.
- **Backups (F532, F557, F559, F651, F652, F694, F695).** Backups after the first work on exFAT/FAT drives, whose free space
  is now read; a damaged backup manifest is reported as damaged; a busy lock is told apart from a failure; a file that
  changes during a backup can no longer be recorded as verified.
- **Quitting, the menu bar and windows (F529, F672, F673, F543, F528, F674, F564, F675, F565, F640, F641).** Quitting during
  a recording asks first, and quitting while Stop is saving waits; Stop & Quit leaves the meeting ready to transcribe
  instead of transcribing under the quit. The menu bar shows a recording with no window open, and an at-risk warning reaches
  you when no library window is in front. A rename in one window is no longer reverted by another. The screen-recording row
  has **Allow…**. The crash notice no longer says "nothing was lost" beside a folder it could not recover.
- **Model installs (F545, F567, F520, F582, F654, F655, F643).** Installs can be cancelled, Quit stops them, an interrupted
  one is reclaimed at launch, and a failure says what the installer said. A repair no longer strips a working dictation or
  link import. A transcription requested during an install waits and then starts.
- **Dictation trigger key and accessibility (F521, F523, F547, F537, F633, F636, F653).** Choosing a key: Escape cancels,
  and a modifier held for a click is not taken. Granting Accessibility later re-arms the key. An F-key trigger is no longer
  also typed into the app in front. The outcome is announced to VoiceOver; review sheets take Return and Escape.
- **Dictation paste and privacy (F585, F600, F601, F586, F656, F657).** A dictation into a password field is never put on
  the clipboard unless you press **Copy**; Terminal's Secure Keyboard Entry no longer stops every paste; a paste the app
  cannot confirm says so honestly.
- **The dictation model and refinement (F522, F827, F627, F626, F599, F637, F630).** The first model download resumes after
  an interruption and a failed one is reported; the download library is pinned and an existing cache is re-verified. A
  silent press no longer pastes "Thank you." (a −60 dBFS floor before any model). A refinement that translates embedded
  words away is caught, and the same input refines the same way whatever the prompt cache held.
- **Vocabulary, rules and Second Opinion (F594, F525, F536, F572, F542, F573, F574, F605, F581, F661).** A Chinese rule no
  longer rewrites the inside of a longer word; adds past the 5,000-term cap are refused, never evicting stored terms;
  Correct Toward Vocabulary at 5,000 terms and 700 segments went from 78.9 s to 1.2 s (English, measured in a harness).
  Second Opinion offers the other engine's whole reading, runs in the meeting's language, and no longer marks a refused or
  unsaved Replace as "Replaced".
- **Ask, exports and messages (F455, F538, F842, F539, F602, F540).** Ask and action-item quotes follow hand edits; keyword
  ranking no longer splits every meeting into words again for each question. SRT/VTT exports keep each line's own timing.
  Link-import errors show inside the sheet; a queued Transcribe Again can be seen and removed; each read-only state is
  described as what it is.
- **Tests and tooling (F639, F645, F644, F413, F848).** Waits counted in yields and wall-clock upper bounds were removed,
  and the WhisperCore purity guard now sees decorated imports.

**How it was checked.** 81 tickets closed: 80 fixed, F601 partly (its terminal readings are F682). 42 were closed on CI run
36958299690, green on `d9135d8` (2026-10-02), which carried their commits; the integrated gate passed 2616 tests on
`90aedec`, and CI run 37640080777 is green on `2c2976b` (743 s) for the other 39. New tickets F807–F853 were filed along the
way.

**What is not claimed.**
- Nothing was clicked through on screen; the sitting (F807), one silent dictation press on the user's own microphone (F845),
  an optional F-key test (F685) and the terminal readings (F682) are in the letter "F807 · F845 · F685 — Wave 3" in
  `NEEDS_HUMAN.md`. Its four questions were answered on 2026-10-07 and became Wave 4's F821, F664 and F833; both quit
  choices stayed as they are (F529, F673).
- The save-path rewrite (F526) and long recordings (F533) were planned but not done here.
- Installed to `/Applications` on 2026-10-07.

## Feature — meeting storage, and Shrink, 2026-10-02 (F795, F796)

The user asked to see how much space each meeting takes and to make meetings as small as possible. A finished
one-hour meeting takes about 1.73 GB, 80% of it two raw capture tracks.

**What shipped**
- Each meeting's page shows its size on disk. **Settings → Meeting library → Show Storage…** lists every meeting,
  largest first, with the library total.
- **Shrink…**, on the page or in that list (one meeting, or a selection), replaces a meeting's audio with one AAC file,
  16 kHz mono, about 15 MB an hour. It deletes the original WAV, the raw tracks and their manifest. The user chose the
  smallest size, manual only, and immediate deletion. Shrink is now the third deliberately destructive action, beside
  Cancel Recording and Delete Meeting (`docs/PRODUCT_SPEC.md`).
- **Nothing is deleted until the copy is proven and committed.** The compressed copy is decoded in full, matched to
  the original's length, and flushed to disk (`F_FULLFSYNC`). It is then saved into the index, or, for an import that
  was already AAC, swapped atomically into place. A failed save keeps every original, and also the verified copy:
  another copy of the app may already be using it.
- **It refuses rather than guesses.** It is greyed out with a reason for a damaged recording whose raw tracks could
  still repair it, and when a recording, import, transcription, speaker analysis, rebuild, backup or restore is
  running. An interrupted shrink is finished on the next press, without a second encode.
- **Fixed on the way (F796).** Qwen transcription of a stereo import used to drop the right channel entirely, because
  afconvert's `-c 1` discards channels and does not mix them. Measured with the real model, it now hears both.

**Measured, not assumed.** `Scripts/bench/shrink_accuracy.py` runs the installed Whisper `large` on all ten synthetic
clips (English, Mandarin, code-switched), original and shrunk. No clip's error rate changed at 32 kbps, nor at 24 kbps.
Qwen and speaker analysis gave the same results on shrunk audio.

**How it was checked.**
- Every step was written test-first. 48 new tests; the suite went from 2446 to 2494, and the gate passed on `1f57f26`.
- An independent review found that a save lost to another copy could delete the meeting's only audio. It also found
  that recovered meetings could never be shrunk, plus five more problems. All were fixed, each with a test that failed
  first. Six minor findings are tickets F799–F804.
- Installed to `/Applications` on 2026-10-02. Not pushed.

**What is not claimed.**
- The screens have not been clicked through (F805, in NEEDS_HUMAN, on a throwaway meeting).
- Re-running a single segment is unavailable on a shrunk meeting until F660.
- After a lost index, a shrunk meeting rebuilt from its folder shows 0:00 (F797).
- Ten 3-second clips cannot show a small loss on a real hour-long meeting.

## Maintenance cycle — a low-severity sweep: 60 tickets closed, 2026-09-29 to 2026-10-01

A sweep of the open low-severity tickets. Each was re-checked against the current code first: two
had already been fixed (F487) or rested on a withdrawn observation (F629) and were closed with that
evidence. Every change was written test-first, so the new test fails without the fix. Twelve of
the thirteen lanes had an independent reviewer, who reverted each fix and watched its test fail. The
thirteenth, test-only apart from one small change, was reviewed by the coordinator. Each wave was
integrated as a whole and passed `Scripts/quality-check.sh`. Tickets that edit the same
code as another session's in-progress work were left alone, with a dated triage note on each. The
full trail is in the ticket log, under each ticket's ID.

**Recording**
- A clipping warning now counts each input channel before the stereo mix, so one channel at full
  scale is no longer hidden by the downmix (F419).
- The low-storage warning has a floor at the 500 MB the start check already requires; before, a
  recording that started with little free space was warned only near 230 MB (F597, F615).
- A capture that is abandoned finishes its partial tracks on the capture queue, each track
  separately (F632). The once-a-second health check no longer waits on that queue, so it cannot
  stall the window during a capture restart (F401).

**Import**
- A file still being written is refused instead of imported as a truncated prefix. The check meant
  to catch it read a cached file size and could never fire (F698).
- Importing a symbolic link copies the recording it points to, not the link (F494).
- The watched folder retries a copy that failed because the disk filled or a share dropped, with a
  bound, and announces a retried file once (F554). The "still being written" message says what to do
  next (F551). A YouTube link to a video playing inside a playlist imports that video (F618).
- Deleting an interrupted link import removes its folder, so it does not come back at the next
  launch (F576). A delete that was refused, or that lost a race with another copy, no longer stops
  the meeting's transcription or summary (F666). The watched folder checks each file type once per
  look, not once per file (F671).

**Library and recovery**
- Verify Library's header counts recordings, not findings (F505), and it says when a capture's raw
  tracks could not be checked because their manifest is missing (F638).
- A restore into a healthy library relabels a meeting that was mid-transcription, so it is not stuck
  as "transcribing" (F610). The launch's notes.md backfill can no longer write an older copy over a
  newer edit (F496). Rebuild Audio works on folders recovered before F282 (F558).
- The recovery rehearsal can practise Recover Library, and a library opened with `WHISPERMEET_LIBRARY`
  keeps its own settings instead of sharing the real library's (F550).

**Privacy and diagnostics**
- Two summary captions no longer say a Claude summary stays on this Mac. The template tooltip
  depends on the engine, and the Intel caption says the transcript is sent to Anthropic (F555). The
  new Intel Summarize alert says the same (F566).
- A link import's provenance link opens only a re-checked http(s) address, labelled with the host it
  actually opens (F497).
- Export Diagnostics now carries each crash report's exception and crashed-thread symbols, from an
  allowlist of fields. Its free text is cut at the first path, and quoted names are removed, so no
  file name or meeting title reaches the bundle (F389). A failed save is reported instead of closing
  as if it worked (F513).

**Dictation and summaries**
- A device change that lands while a dictation is starting ends it with a stated reason, not a silent
  partial clip. The microphone's availability check runs inside the exception guard (F404, F403,
  F405). This start path still needs one real press on the new build (F731, in NEEDS_HUMAN).
- Debug builds of the app could abort the first time dictation refinement waited out its budget.
  One closure was compiled into two modules with different frame sizes. The default is now written
  inside WhisperCore, and a guard keeps the shape out (F718).
- On a Mac that cannot run the local summarizer, summaries default to Claude (not persisted)
  instead of telling the user to install a model that cannot be installed there (F566).
- A missing or corrupt local summary model is refused with a sentence, not a Python traceback
  (F598). The stall watchdog can stop a wedged model load again (F606). A Qwen dictation's reply is
  bounded by time rather than a token count that only fit on one Mac (F607).

**Everyday use**
- Dates agree on one time zone: `before:`/`after:` search, the refine report, and notes.md, which now
  writes each date with its UTC offset (F568). The repeated-lines notice is recomputed when a
  transcript becomes hand-edited (F575). Suggested Vocabulary drops a sentence-opening "Our" or "The"
  from a capitalised phrase (F623). A stop-list for generic capitalised words was measured and not
  adopted: it cost recall (F622).

**Bench, tests and tooling**
- The fidelity scorer, the diarization bench producers and `ami_prepare.py` (which now streams
  instead of loading whole files) report and refuse honestly (F697, F616, F418). The diarization
  runtime probe has been built and run (F410). The meeting engine can be measured per word (F628),
  and an opt-in refine-stage bench reproduces F589's table (F631).
- `verify-push.sh` stops at once on an authentication failure and rides out a network blip (F617).
- Tests that could hang now fail by name, and tests that could not fail now can. Five raw source
  readers strip comments, with a guard against a sixth. Several guards derive their lists instead
  of restating them (F681, F485,
  F484, F690, F635, F625, F399, F503, F634, F402, F412, F544, F382, F415).

**Two defects that only appeared across lanes.** F484's tests relied on a queue wait that F401
removed; a reviewer caught it by applying the other lane's change. F550 added the exact
public-default shape F718's guard forbids; the integrated gate caught it. Both were fixed before
landing.

**What is not claimed.** Nothing here was pushed, so no CI run covers it yet. No change was watched
in the running app. The real-microphone press is F731; the other on-screen checks are listed in each
ticket's log entry. On the first launch of the new build, every notes.md sidecar is rewritten once,
because their date format changed (F568).

## Library index writes are transactional (F190)

Saving the meeting index is now a transaction with a recorded lineage, so a crash, a full disk, or a
second copy of WhisperMeet can no longer silently discard a writer's changes.

- Every save commits a numbered **generation** and keeps past generations as independent copies
  beside the index. A save that would wipe the library no longer destroys what came before it, and a
  past generation can be restored — as a new save, so the restore is itself undoable.
- A save that loses a race to another writer is **refused and preserved**, never silently applied or
  discarded. Both versions stay on disk and the app says which is which.
- The library reports when it finds two genuinely different versions of the index rather than picking
  one, and it opens read-only until you choose. Adopting is the default bias everywhere else: a
  crash, an older build's write, or a hand-restore is never reported as a conflict.
- A single-writer lease tells you when another copy of the app has the library open. It is advisory
  only and never makes a library read-only.
- Everything added is advisory. Delete the new sidecar files and the library opens exactly as it did
  before, which is what keeps the documented hand-recovery procedures working.

Saving is also faster: the index is written once per save instead of twice, measured at 23.2 ms for a
2.6 MB library against 60.3 ms without the write memory.

**Privacy note.** Retained generations contain the text of deleted meetings until they age out —
about a week, with one indefinite exception. Audio is removed immediately. See
`docs/RECOVERY.md`; a command to clear them is tracked as F239.

## Speaker analysis — anonymous, local, and honest about what it doesn't know (F216–F221)

You can now ask a finished meeting **Analyze Speaker Turns**. A model on your Mac groups the audio
into anonymous voice clusters and labels parts of the transcript "Speaker 1", "Speaker 2". You can
rename a label for that one meeting. Nothing is sent anywhere, your recording and transcript are
never modified, and Copy, notes, search, summaries and all nine ordinary exports stay unlabeled —
including labels is a separate export you choose.

It is deliberately reluctant. A row gets a name only when one voice covers at least 80% of it and
beats the runner-up by 20 points with no overlap reported; otherwise it says Uncertain or shows
nothing. If the analysis can only tell one voice apart it shows no labels at all and says so, because
labelling a failed separation "Speaker 1" and letting you rename it to a person would put one
person's words under another's name.

**The runtime was chosen twice.** The first, sherpa-onnx, passed a synthetic benchmark at 90.8%
displayed-label precision — and then produced between 33 and 179 speaker clusters on a real
35-minute meeting, at every setting tried. The synthetic corpus had been actively misleading:
utterances from one text-to-speech voice are nearly identical, so a clustering threshold tuned on
them sits far below what real speech needs. That corpus is still used for correctness and is now
documented as unusable for calibration. FluidAudio replaced it: 4 clusters on the same meeting,
615 MB instead of 3.2 GB, 6 seconds instead of 79, bit-identical across runs. It is this project's
first third-party dependency, confined to the app target.

**What is not claimed:** no accuracy figure for real meetings. Measuring one needs ground-truth
annotation that does not exist, so the scorecard reports cluster counts, resource use and
determinism, and says plainly that a plausible speaker count is a sanity check rather than a quality
gate. Labels are inferred and can be wrong — voices that sound alike may be merged — and the
interface says so before you run it. See `DIARIZATION_SCORECARD.md`.

## Storage — saving the library stops getting slower as it grows (F211)

- **Every library edit re-decoded the whole index twice, on the main thread (F211).** Renaming a
  meeting, editing a transcript, adding a tag, finishing a transcription — each one saved the index,
  and each save proved both the primary and the backup readable by reading *and* fully decoding them.
  That is heavier than it sounds: 2.1 MB across only 17 meetings means thousands of small nested
  per-segment objects, and it grew with the library. The save now remembers the *identity* of bytes
  it has already decoded (device, inode, size, mtime, ctime) and skips only the decode while the file
  still matches — the bytes always come from disk. Measured on an index shaped like the real one:
  **63.7 ms → 24.3 ms at 17 meetings, and 400.7 ms → 150.8 ms at a hundred** (2.6–2.7×).
- **The safety rule is untouched.** An atomic replace changes the inode and an in-place rewrite
  changes ctime, so *any* write from outside this process misses the memory and takes the full
  read-and-decode path. Two tests pin it: after this process has written the file, a foreign
  corruption is still preserved before anything overwrites it, and a foreign *valid* generation still
  becomes the backup rather than this process's older bytes.

## Speed cycle — the decoders themselves (F212, F213)

- **Why dictation still felt slow after F206: the polish model could not finish in time (F212).**
  With the cold-refiner timeouts gone, the dictation log still showed the pattern by length —
  41–60 word dictations ended `rawTimeout` **17 times out of 18**, 21–40 words 11 of 18, and the
  user's median dictation is 26 words. The resident refiner is Qwen3-8B-4bit, and a warm, primed
  pass through the production helper measures ~30 ms per dictated word (40 words 1502 ms, 60 words
  2150 ms) against a 1.5 s ceiling. So for most dictations the user waited out the whole budget —
  up to five times the 320 ms recognition — and then got the raw text anyway.
- **The refiner now decodes several tokens per forward pass (F212).** A cleanup reply is mostly a
  verbatim copy of the dictated text, so the helper drafts the next few tokens from that text
  (following it through inserted punctuation and capitalised or removed words) and verifies the
  whole draft in one pass — prompt-lookup speculative decoding, no second model, no download. A
  pass over three tokens costs the same as one on this bandwidth-bound model (35 vs 37 ms), so the
  draft length adapts to how the last one fared. Same inputs, same model: **40 words 1508 → 804 ms,
  60 words 2152 → 998 ms, Mandarin 60 eff-words 2171 → 1249 ms**; all 14 bench cases inside budget
  where 6 timed out before, 13 of 14 replies byte-identical (the other gained a capital letter on a
  floating-point near-tie).
- **Meeting transcription decodes four chunks at once (F213).** The ASR pass was ~75 % of a
  meeting helper run, and ~80 % of that was one-token-at-a-time decoding at 59 tok/s; chunk size
  did not move it (18–20 s at 30/60/120/240 s). The decoder is memory-bandwidth bound, so the helper
  now splits at 60 s and decodes the full-length chunks four at a time (142 tok/s), running the
  short last chunk alone and unpadded because padding a short tail with silence measurably changed
  its transcript. On a 261 s ground-truth clip the helper went **27.5 → 16.7 s** end to end (ASR
  pass 20.0 → 10.7 s) at the same peak memory — and more accurately, English WER 2.5 → 1.9 % and
  Mandarin CER 9.2 → 4.9 %, because a 60 s chunk also keeps a language switch out of one chunk.
  Single-chunk recordings keep the library path byte for byte; any failure of the batched path falls
  back to the sequential one.
- **The machine itself is part of the story.** The Mac has 18 GB of unified memory and was sitting on
  10.3 GB of swap in use; the optional 8B polish model alone is 4.3 GB resident. A "warm" model whose
  pages have been swapped out is not warm, which is the likeliest reason a refine attempt can still
  miss its budget on the odd dictation. Less time spent decoding is also less time for that to bite.

## Speed cycle — the slowdown found and measured (F206, F207)

- **Root cause: refinement was attempted on a model that was not loaded (F206).** With *Refine with
  local AI* switched on, every dictation asked the optional 4B/8B polish model for a pass —
  including when that model was not resident. The attempt then had to cold-load 4.3 GB *inside* a
  1.2–2.5 s budget, which cannot be done: the budget expired, the raw transcript was delivered, and
  the whole wait bought nothing. The user's own dictation history shows the cost plainly: **40 of
  the last 100 dictations ended in `rawTimeout`**, steady at ~40 % every day. Refinement is now
  gated on the model actually being warm (`refineOn = refineEnabled && refinerIsWarm && …`), so a
  cold refiner yields fast raw text immediately and warms in the background for the next dictation
  instead of taxing this one. Measured on the installed models: recognition is **320 ms** and a
  primed refine pass is **540–770 ms**, meeting its budget on 4/4 samples.
- **Two contending local models no longer load on top of each other (F206).** The optional polish
  model can no longer cold-load beside recognition — including on rapid repeat dictations and after
  a timed-out refine, whose abandoned request keeps the helper busy until it really drains. Meeting
  transcription now releases *both* idle dictation helpers and waits for their child processes to
  exit before it claims unified memory, and it starts those two independent exits concurrently
  rather than paying two 5-second shutdown windows back to back. Measured contention while a
  refiner cold-loads beside recognition: **1.41 s → 1.97 s (1.39×)**.
- **A wedged helper can no longer hold dictation or a meeting hostage (F206).** The SIGKILL
  escalation for a helper that ignores SIGTERM is armed off the serialized IO queue (a parked
  `availableData` read could never have run it) and is delivered to the helper's **process group**.
  That matters because the helper spawns its own children — `mlx_whisper` shells out to `ffmpeg`
  for every clip — and a descendant that inherited the helper's stdout keeps that pipe open, so a
  pid-only kill left the read parked forever.
- **A failed microphone start no longer warms a model nobody will use (F206).** Prewarm deliberately
  arms no idle-eviction timer, so a model started for a dictation that never began stayed resident.
- **Dictation no longer forks `ffmpeg` to decode audio it already wrote correctly (F206).**
  `mlx_whisper.load_audio` forks a process per request to down-mix and resample; Quick Dictation's
  recorder already writes 16-bit PCM mono at 16 kHz, exactly the target format. Reading it directly
  is **27.6 ms → ~0 ms** per dictation with byte-identical samples, verified across all ten bench
  clips on both samples and transcripts. The fast path is not load-bearing: anything not already
  conforming falls through to the normal decoder.
- **The readiness prewarm no longer decodes silence six times (F206).** The prewarm exists to make
  the model and its Metal kernels resident; its transcript is discarded. It ran with Whisper's
  default six-temperature fallback ladder, which re-decodes whenever a result trips the
  compression-ratio / logprob thresholds — which pure digital silence always does. Interleaved A/B
  on the installed runtime, four launches per arm: **8.00 s → 2.38 s to ready, a 5.62 s (70 %)
  cut**, paid back on every cold start and every post-eviction reload. F202 overlaps that wait with
  the user's speech, but 8 s is longer than most dictations; 2.4 s mostly is not.
- **A meeting WAV is no longer resampled inside the ASR process (F206).** Decode-first was decided
  from the file extension alone, so a `.wav` always skipped it — but meetings are captured at 48 kHz
  and mlx-audio then decoded the whole recording, cast it to float64 and ran scipy `resample_poly`
  48k → 16k on the critical path, inside the model's own memory budget. Measured on a synthetic
  47-minute 48 kHz mono WAV: **2.83 s and 2.21 GB peak RSS → 0.06 s**, with `afconvert` doing the
  same conversion in 0.29 s. Only WAV is inspected (four header bytes); flac/mp3/ogg and any
  unreadable header keep today's behaviour rather than being transcoded on a guess.
- **A stale installed Qwen meeting helper now repairs itself (F207).** The runtime copy of
  `qwen_transcribe.py` predated F155 and picked the Chinese forced aligner for any chunk containing
  a single CJK character rather than when CJK is the majority script, so an English meeting
  mentioning one Chinese name could be aligned with the wrong model. It is now reconciled from the
  app bundle atomically at launch, deferred while a meeting pass owns it. Verified on the real
  runtime: `bd8bdc7d…` → `d4492440…`.
- **Latency is now measured against the real installed models, not stubs.**
  `RealModelDictationPerformanceTests` (opt-in via `WHISPERMEET_REAL_MODEL_PERF=1`) drives the
  installed helpers with production argv and reads only `Scripts/bench/clips`. It also pins two
  measurement traps: a driver that skips the F203 prompt-cache prime overstates refine cost by ~2×
  (1211 ms vs 656 ms), and model residency is *not* the cost (refine alone 680 ms vs 656 ms with the
  ASR model also resident, 0.97×).

## Speed cycle — dictation latency, measured and cut (F202, F203)

- **The post-eviction stall now overlaps your speech (F202).** After the 5-minute idle eviction, the
  next dictation used to pay the full Whisper subprocess spawn + model load — measured **11.4 s**
  cold-to-ready — entirely *after* the key was released, because the engine restarts lazily inside
  `transcribe()`. The transcription engine now prewarms on hotkey press-down (exactly like the F200
  refiner), so the reload runs while the user is still speaking; on a warm engine it is a queue
  no-op. Red-green wiring tests pin that a starting capture prewarms and a refused press does not.
- **Refinement got 35–50 % faster per request (F203).** `refine_server.py` keeps one persistent
  prompt cache and, per request, trims it to the common token prefix with the previous request and
  feeds only the suffix — the ~120-token fixed system prompt is prefilled once, not every time.
  `WarmRefineEngine` primes the cache at warm-up with the real base prompt (sent from Swift, the
  prompt's single source of truth), so the first dictation already hits it. Verified against the
  pinned `mlx_lm==0.30.5` installed source (`KVCache.offset` ground truth; `trim_prompt_cache`),
  with a cache-reset-on-error rule so a partially fed cache can never corrupt a later request.
  Real-model before → after on the same four requests: 1.13/1.08/0.98/1.25 s →
  **0.73/0.59/0.49/0.77 s**, byte-identical outputs, Mandarin staying Mandarin across the
  language-pin switch. Budgets are unchanged — they are ceilings; the actual waits just shrank.

## Feature cycle — dictation refinement by the local AI model, opt-in (F200)

- **Dictated text can now be polished before it lands (F200).** With *Refine with local AI* switched
  on in Quick Dictation settings, the transcript takes one light-touch pass through the installed
  on-device Summarizer model (Qwen3-8B/4B-4bit) before pasting: grammar, punctuation,
  capitalization, and filler words ("um", "uh") — never rephrasing, reordering, or translation. The
  overlay shows a **Polishing…** phase so the wait is legible, and the dictation history records the
  raw transcript beside the refined one with the attempt's outcome.
- **Speed is protected by a hard budget, measured, not guessed.** Refinement races a length-scaled
  budget (1.2 s + 30 ms/word, capped at 2.5 s — constants revised upward after real-model
  measurement showed a ~1.0–1.3 s floor); a miss, an engine error, or a guardrail rejection delivers
  the raw transcript exactly as before. Dictations over 60 words skip the model entirely, and a
  dictation arriving while an abandoned generation is still running skips rather than queues (the
  busy-skip rule also keeps the JSON-lines stream desync-proof without request ids). The model
  prewarms on hotkey press-down — loading while the user is still speaking — and is evicted with the
  Whisper model after 5 idle minutes.
- **Output is guarded, never trusted (the F165 ethos).** The model's reply is rejected in favor of
  the raw transcript when it is empty, drifts outside ~0.5–1.5× of the input length, changes the
  dominant script (translation tripwire, reusing the F32 heuristic), or arrives wrapped in
  quotes/fences (stripped, then re-checked). The resident `refine_server.py` lives in the Summarizer
  runtime, runs fully offline (`HF_HUB_OFFLINE=1`), and self-heals onto existing installs through
  the F25 helper-sync. Off by default: the documented "local-instant feel" is unchanged unless the
  user opts in. Verified by red-green unit tests (policy, guardrails, refiner races, wire types,
  two-direction log-schema fixtures), seven controller wiring tests, and a real-model latency run;
  the initial red test run caught a genuine race-design deadlock (task-group races can't abandon an
  engine call) that shipped fixed as a first-wins continuation.

## Feature cycle — import audio from a link, opt-in (F183)

- **Paste a link, get a local transcript (F183).** With *Import from a Link* switched on in Settings,
  an **Add from a Link…** button fetches just the audio of a single video into a new meeting, which the
  **existing** local pipeline transcribes unchanged. The meeting carries typed provenance (`MediaSource`)
  plus an auto-applied tag, and its detail view links back to the original page. The publisher's captions,
  when available, are parsed only into a reviewable reference — never the transcript.
- **It is off by default, on purpose.** Every other boundary-crossing capability here is opt-in: Qwen is
  an explicit opt-in, Claude summaries need a saved key plus a confirmed press. A toggle keeps the network
  path explicit rather than ambient. `docs/PRODUCT_SPEC.md` was deliberately **not** amended; the tension
  (the spec calls the Claude summary "the one optional cloud path") is recorded in the ticket instead,
  along with the fact that this fetch is inbound-only and uploads nothing. The link sheet and the README
  both state plainly that the request reaches the linked site and that the user is responsible for having
  the right to the content.
- **Two invariants are enforced at the boundary, not trusted.** Captions become a *write path* into the
  transcript the moment the comparison sheet's adopt action exists, so the subtitle parser **strips
  speaker labels** (`>>`, `JOHN:`, `[Speaker 1]`) before a segment is ever constructed — no diarization by
  import — and caption fetches **pin the sub-language** to the video's own, so an auto-translated track can
  never be adopted.
- **Two subprocess-lifecycle gaps closed** (both genuinely new work, not copies of an existing client): a
  `ProcessGroupRunner` spawns the downloader as its own process-group leader so cancelling kills yt-dlp
  **and the ffmpeg it spawns** — the orphan-grandchild gap `LocalSummarizer` had documented — and adds a
  **stall timeout**, because a network transfer stuck on a dead socket hangs forever where a slow local
  transcriber is still making progress.
- **Verification.** Red-green across the pure core (URL validation incl. a flag-injection guard, probe
  parsing, progress/failure classification, subtitle parsing) and the `AppModel.importFromURL` seam
  (provenance + auto tag + pinned caption language, failed download leaves no meeting or orphan directory,
  off-by-default refusal reaches no network, playlists/live refused before any download, long-video
  confirm-then-proceed). Suite **415 → 428**. Two findings came from testing rather than assumption: the
  process-group kill silently did nothing until the child's inherited signal **mask** was cleared
  (`POSIX_SPAWN_SETSIGMASK` — Swift-concurrency workers block signals), and the first green was false until
  the tests asserted that cancellation happened *promptly* rather than the tree merely running to
  completion. **Not verified here:** a real `yt-dlp` run — the binary is not installed in this environment,
  so the live download, the extractor contract, and the packaged-app resource lookup need a real run.
- **An adversarial review then confirmed 16 further defects, 15 of them fixed before ship.** Two were
  serious enough to have broken the feature outright, and each was reproduced rather than argued: the
  runner's output cap (a diagnostics tail-keeper) was truncating the probe's single-line JSON, so the
  import died before any download; and ffmpeg's WAV muxer writes a `LIST`/`INFO` chunk between `fmt ` and
  `data`, which would have made **every** link-imported meeting read as damaged forever, because this
  app's WAV readers take the data size from a fixed offset. Both fixes were verified the same way they
  were found — a 300 000-character payload driven through the runner, and real `ffmpeg` output inspected
  chunk by chunk (before: offset 40 held `26`, the LIST size; after: `96000`, exactly three seconds of
  16 kHz mono 16-bit). The rest: dropped output tails, unmapped stall errors, a stall timeout too tight
  for ffmpeg's silent post-processing pass, speaker labels surviving past the first line of a cue,
  `--ignore-config`, an unsanitized `--sub-langs` taken from site metadata, URLs carrying control
  characters, missing bot-check/ffmpeg-missing classifications, and a Cancel button that closed the sheet
  without stopping the download. The one finding left open — `source.json` is written but never read — is
  recorded on **F184**.

## Feature cycle — cited "Ask Meetings" (F180)

- **Ask a question across your meetings and jump to where it was said (F180).** A new **Ask Meetings**
  screen runs local keyword retrieval (BM25) over the transcript segments of a chosen set of completed
  meetings — scoped by tag, or all of them — and returns ranked, cited results. Each result shows the
  meeting, the timestamp, and the supporting snippet; clicking it opens that meeting and seeks the
  recording to the moment, reusing the transcript player. It is the "normal search first" half of the
  pattern proven by Fathom; an optional on-device AI **answer** synthesized from the cited passages, and
  a semantic embedding re-rank, are the deferred second half (F182). Everything runs on this Mac —
  nothing is uploaded, only completed transcripts are searched, and the recording is never opened.
- **Retrieval is CJK-safe.** The tokenizer emits Latin words plus CJK unigrams *and* overlapping
  bigrams, so both multi-character and single-character Chinese queries (a one-character word, a
  surname) match — Mandarin is a first-class supported language.
- **Verification.** Red→green on the pure WhisperCore core: `RetrievalTokenizer`, BM25 `MeetingRetrieval.rank`
  (IDF rare-term boost, OR partial matches, deterministic ties, unaligned-segment handling, single- and
  multi-character Chinese), and `MeetingScopeResolver`; plus an `AppModel.askMeetings` reachability test.
  Suite **367 → 388**. An adversarial multi-agent review of the diff found and fixed two defects before
  ship: single-character CJK queries returning nothing, and results not restoring on tab return.
  `Scripts/quality-check.sh` passes (build + 388 tests + signed app).

## Feature cycle — post-meeting transcript, more useful (F170, F177, F178, F179)

A roadmap cycle from the F175 market shortlist: make the already-local transcript more useful *after*
the meeting, without chasing live bots or speaker labeling. All local; the only non-local path remains
the pre-existing opt-in Claude summary.

- **Reference-file picker for local AI correction (F170).** The on-device correction pass could already
  accept a `reference:` document but never surfaced a way to choose one. A new "Correct with Local AI +
  Reference File…" action reads a PDF/DOCX/TXT/MD/CSV to prepared, context-window-capped text
  (`ReferenceDocument.prepared`, cut at a line boundary) and guides correction toward spellings in that
  spec/glossary — working even with an empty vocabulary, since the reference is the target. Corrections
  still flow through the same review-before-apply path; the recording is never touched.
- **Evidence-linked action items (F177).** Action items evolved from flat strings into reviewable local
  cards: a done checkbox, a user-entered owner and due, the supporting quote, and **Play source** to
  seek the recording to where the item was raised. The quote and timestamp are derived **locally**
  (`ActionItemEvidence` matches each item to its best-supporting segment) — no summarizer-contract
  change, nothing new uploaded. `MeetingSummary.actionItems` became `[ActionItem]` with
  backward-compatible decoding (old string arrays still load) so no stored summary is lost.
- **Local meeting templates (F178).** A template (Decision Log, 1:1, Project Update, Interview,
  Customer Call, General) reshapes the *structure* of a summary for the meeting type by appending
  guidance to the summarizer prompt, alongside the existing length “style”. The JSON response schema
  and the do-not-translate clause are unchanged (the F63 boundary), so the transcript-only contract
  holds.
- **Reviewable replacement rules (F179).** Business Vocabulary gained exact `heard → preferred` rules
  for a term always misheard the same way. Rules persist alongside vocabulary and surface as proposals
  in the same approve-then-apply review sheet as other corrections; nothing auto-applies and the audio
  is never changed.
- **Verification.** Each feature: a failing-first test before its core existed, green after; reachability
  named from a user surface to the new code (see `docs/TICKET_LOG.md`). Suite grew **336 → 368**. An
  adversarial multi-agent review of the whole diff surfaced two confirmed defects — action-item
  owner/due committed only on Return (data loss on focus loss) and evidence matching that failed for
  space-free Chinese — **both fixed with tests** before this entry. `swift build -c release
  -Xswiftc -warnings-as-errors` and `swift test` (via the F166 gate flags) both pass. UI surfaces
  (pickers, cards, editors, the file picker) are verified by headless wiring tests plus manual use — the
  `WhisperMeet` target has no view-render harness; their on-screen pass folds into F174.

## Maintenance cycle — Qwen aligner language by majority script

- **The opt-in Qwen forced aligner no longer mis-selects Chinese for English-dominant chunks (F155).**
  `alignment_language` returned `Chinese` if a chunk held *any* CJK scalar, so an English sentence that
  mentioned one Chinese name ("meet in 北京") was pushed through the Chinese aligner and its word timings
  degraded. It now shares one `_cjk_is_majority(text)` helper with the transcript-level
  `detected_language_code` — CJK must be the strict majority of non-whitespace characters — so the
  chunk-level and transcript-level heuristics can no longer drift apart. An explicit English/Chinese
  request is still honored.
- **Verification.** Red→green on five new `AlignmentLanguageTests` (the failing case:
  `alignment_language("Let's meet in 北京 next week", "auto")` now returns `English`); full qwen helper
  suite `Ran 12 tests … OK`. Gap: no real-audio A/B of aligner timing quality on such a chunk (needs the
  installed Qwen models + a labeled clip); the fix is verified at the language-selection boundary where
  the defect lived.

## Maintenance cycle — privacy-safe logs and motion polish

- **OSLog error text is now path-redacted (F154).** The capture-failure and dictation log sites marked
  raw `error.localizedDescription` as `.public` for Console diagnosability, but Foundation error text
  routinely embeds absolute paths — F141 had redacted only the exported diagnostics bundle. A named
  `DiagnosticsBundleBuilder.publicLogDescription(_:)` applies the tested F141 `redactPaths` to every
  `.public` interpolation, so future log sites have one entry point instead of a convention to remember.
- **The motion vocabulary is finished (F158, F161, F162).** The last inline animation durations became
  two named design-system tokens — `.tintShift` (0.22 s color-only shifts) and `.reducedMotionFade` (the
  0.2 s Reduce-Motion fallback) (F158). Async self-test and installer results now get a gentle entrance —
  `gentleFade` plus a value-scoped spring, so only the result swap animates and Reduce Motion keeps just
  the fade (F161). The sidebar meeting-row status dot animates its color handoff with `.tintShift`,
  scoped to `meeting.status` so filtering and selection never animate it (F162).
- **Verification.** Suite green at **338/338**; F158's cleanup confirmed by grep (only the two token
  definitions remain). The three motion items are presentation-only; their in-app visual and
  Reduce-Motion pass is the open manual-verify ticket F174. The log-redaction live Console check was not
  run (no safe way to force a real capture failure); the redaction mechanism itself is test-covered.

## Maintenance cycle — transcript search performance and correctness

- **Find-highlight ranges are no longer recomputed on every playback redraw (F160).** `highlightedText`
  scanned each visible segment inline while rendering, so the 4 Hz playback tick re-scanned a long
  searched transcript several times per second. A pure one-pass `TextSearch.occurrenceIndex(_:in:)`
  returns the occurrence list *and* per-field ranges with identical semantics (the F43 all-terms rule is
  pinned by a test); `recomputeVisible()` — which runs only on query change — caches them, so no
  rendering path scans transcript text anymore.
- **The copy acknowledgment can't be cleared by a stale timer (F159).** Each "Copy AI Prompt" press
  spawned its own reset task, so the earliest press's timer cleared the flag regardless of newer presses.
  A shared `@MainActor TransientAcknowledgment` cancels the pending reset before scheduling its own, and
  both copy buttons now share the one tested holder (the wait is an injected seam, so the test drives both
  windows with continuations — no real sleeps).
- **The "Correct with local AI" busy indicator is scoped to its meeting (F173).** F165 shipped the busy
  state as a single global `Bool` — right for the one-run guard, wrong for presentation, so every
  meeting's view showed the indicator during any run. A `proposingCorrectionsID: UUID?` mirrors Second
  Opinion's `secondOpinionRunningID`; a computed `isProposingCorrections` keeps the exclusivity guard.
- **Verification.** Red→green per ticket (missing-symbol compile failures before each core existed);
  suite **336/336**, release build complete. The visual spot-checks (double-press copy,
  playback-with-search, a two-meeting correction) join F174.

## Maintenance cycle — transcript toolbar: tag chips and a grouped Improve menu

- **Tag editing became a token-style chip editor (F171).** Tags shipped (F67) as a raw comma-separated
  `TextField`, so removing one meant text-editing the whole line. Now every applied tag is a chip with an
  always-visible remove control; the inline field commits on Return and live on comma; Backspace in the
  empty field removes the last chip; focus loss commits pending text so a typed-but-not-Returned tag is
  never lost; and tags used on other meetings appear as one-click "+" reuse chips so spellings stay
  consistent. At the F67 12-tag cap the field becomes a plain-language capacity note. The splitting and
  suggestion logic is pure WhisperCore (`MeetingTags.liveSplit` / `reuseSuggestions`) per the three-layer
  rule; the notes editor gained placeholder text stating its purpose and that notes stay local.
- **The transcript header actions stopped truncating (F172).** Each improvement feature (F82 glossary
  corrections, F156 second opinion, F165 local-AI corrections) had appended another button to one header
  `HStack`, so inside the 860 pt column all four rendered as identical truncated stubs ("Suggest…",
  "Correct…"). They are now grouped under one labeled "Improve" pull-down — the common path (read, copy,
  export) stays top-level; disabled items explain why in plain language instead of leaving mystery-gray
  rows; and the in-button spinners became a named status row (`gentleFade` + value-scoped `uiSpring`) that
  also lets a dismissed Second Opinion sheet be reopened via "Show Progress".
- **Verification.** Red→green on five new `MeetingTags` tests; suite **330/330**, debug and release
  builds complete, app re-signed. The regroup is presentation-only (no model-layer path changed). The
  header-at-default-width visual and VoiceOver walkthrough is F174.

## Maintenance cycle — on-device summaries by default, plus AI transcript correction

- **Local meeting summaries are now the default (F164).** Summaries run on a bundled Qwen3 model on
  this Mac — no API key, fully offline — picked by RAM (Qwen3-8B-4bit on ≥ 16 GB, a 4B model below).
  Claude cloud summaries become an opt-in premium and still require a saved key and an explicit,
  confirmed press. A new keyless `LocalSummarizer` spawns `summarize_local.py` (mlx_lm, thinking
  disabled) against a dedicated `Runtime/Summarizer` runtime, kept separate from the opt-in Qwen3-ASR
  runtime because summaries are now a default and must not depend on it. The local prompt reuses
  `ClaudeSummarizer.systemPrompt` as the single source of truth; the helper's `parse_summary`
  degrades, never raises.
- **AI transcript correction toward your business vocabulary (F165).** A new "Correct with local AI"
  action asks the on-device model to fix domain terms (names, products, jargon) that ASR mis-heard,
  guided by the Business Vocabulary list. It reuses the summary model + venv via a sibling
  `correct_local.py`, so it needs no extra download. Corrections are proposal-only: they flow through
  the same review sheet as glossary corrections, the raw recording is never modified, a hand-edited
  transcript is skipped, and any span whose `from` text is not present verbatim in the transcript is
  dropped so a hallucination can never be applied.
- **Fixed a latent suite-wide hang the correction tests exposed (F169).** All four local subprocess
  engines (`LocalWhisperClient`, `QwenASRClient`, `LocalSummarizer`, `LocalTranscriptCorrector`)
  awaited their Python helper with `Process.waitUntilExit()`, which spins a run loop on the calling
  thread; on a Swift-concurrency cooperative worker the child's termination wake-up can land on a
  different worker and the wait wedges forever. F165's extra subprocess tests tipped this into a
  deterministic full-suite stall past the 600 s watchdog. A shared `armedExitStream(for:)` arms
  `terminationHandler` before launch and replaces the blocking wait with a non-blocking `await`.
- **Verification.** Full suite **325/325** (up from 316, none dropped), via the F166 swift-testing
  framework-path workaround; the complete gate (`quality-check.sh`) passes end to end — release build
  with warnings-as-errors plus a signed app package, exit 0. Python helper suites
  (`test_summarize_local.py`, `test_correct_local.py`) green. Exercised against the **real installed
  Qwen3-8B-4bit model**: a synthetic transcript was corrected "Kew Bernetes"→"Kubernetes" and
  "Post Grease"→"Postgres" while already-correct terms were left untouched (8.0 s), and F164's
  summaries produced valid Mandarin-in/Mandarin-out and English JSON. The app was rebuilt and
  installed to `/Applications/WhisperMeet.app` (signed with the stable "WhisperMeet Dev" identity) and
  launches clean.

## Maintenance cycle — warm Whisper dictation never actually warmed

- Fixed a pre-existing defect that silently disabled the warm path for **Whisper Turbo, the default
  Quick Dictation engine**. `whisper_dictate_server.py` passed `verbose=False` to
  `mlx_whisper.transcribe`. Whisper documents `False` as "minimal details" and guards its prints
  with `if verbose is not None`, so `False` still wrote `Detected language: X` to **stdout** — the
  same stream carrying this helper's newline-delimited JSON protocol. Verified against the live
  openai/whisper source and the installed `mlx_whisper/transcribe.py:175` per `AGENTS.md`.
- Effect: the warm-up handshake read `Detected language: English` instead of `{"ready": true}` and
  threw "Dictation helper failed to start.", so `FallbackDictationEngine` quietly dropped to the
  batch Whisper CLI on every dictation. The feature still produced text, which is why it went
  unnoticed — it just never delivered the low-latency warm-model behaviour it exists for.
  Auto-detect is the default language, so this fired on warm-up and on every automatic request.
- Fix is two layers: the helper now passes `verbose=None` (the only silent value), and
  `WarmWhisperDictationEngine.readLine` skips any stdout line that is not a JSON object, recording
  it as diagnostics instead. A single stray line would otherwise desync the stream permanently, with
  every later response answering the previous request. Qwen was never affected — its helper only
  writes JSON.
- Verification: two new tests (real helper script driven with a stubbed `mlx_whisper` that
  reproduces the library's exact print guard; and the engine fed a deliberately chatty helper) fail
  before the fix and pass after. Complete suite **178/178**. Re-ran the real installed models over
  all ten `Scripts/bench/clips` with `language: null`, which is the comparison the previous cycle
  could not complete because Turbo never reached readiness.

  | engine | cold start | warm per clip | en | zh | code-switch |
  |---|---|---|---|---|---|
  | Qwen3-ASR 1.7B | 2.8 s | **0.36 s** | 0.000 | 0.000 | 0.000 |
  | Whisper Turbo | 8.6 s | 1.43 s | 0.025 | 0.049 | 0.000 |

  Turbo's non-zero rates are mostly formatting, not misrecognition (`ten`→`10`, `三点`→`3点`); the one
  true error was `纪要`→`记要`. Measured on the small synthetic corpus, so treat it as a smoke test of
  the wire path, not a general accuracy claim.

  Reproduce with `Scripts/bench/dictation-ab.py` (added under F29; the table above predated it and
  was originally produced by an uncommitted script). It drives the installed production helpers over
  the real wire protocol. The clips are gitignored — run `Scripts/bench/generate_clips.sh` first. A
  second run on the same machine reproduced the **error rates exactly**; latency moved about 15 %
  (2.2 s / 9.5 s cold, 0.31 s / 1.39 s warm), so treat the error columns as deterministic for a
  given clip set and the timings as indicative of the gap rather than as fixed figures.

## Maintenance cycle — selectable Quick Dictation model

- Added a separate Quick Dictation model choice in Settings: Whisper Turbo remains the default,
  while Qwen3-ASR 1.7B is opt-in on Apple-silicon Macs. The meeting model preference remains
  independent, and the new preference changes no recording or transcript format.
- Kept the existing microphone recorder, temporary WAV, cleanup, delivery, and history paths.
  Selection replaces only the transcription engine. Replacing an engine shuts down its resident
  model before the next one warms, preventing Whisper and Qwen from accumulating in unified memory.
- Added a persistent offline Qwen dictation helper that loads only the ASR model. It deliberately
  does not load the 1.2 GB forced aligner used for meeting timestamps, because dictation delivers
  text only. Qwen's current local API has no vocabulary prompt, so that control is disabled and
  explained whenever Qwen is selected rather than silently promising unsupported behavior.
- Added selected-model diagnostics, self-test wording, helper self-healing, installer packaging, and
  per-engine timing/model-change log entries.
- Verification: focused dictation/Qwen tests passed **10/10**; the complete suite passed
  **176/176**; shell syntax, Python compilation, and diff validation passed; the warnings-as-errors
  release build passed; the packaged app contains `qwen_dictate_server.py`, is ad-hoc signed, and
  passed strict signature verification. The installed pinned Qwen runtime also transcribed the
  repository's synthetic English clip exactly. Full command/output history and limitations are
  recorded in
  [`DICTATION_MODEL_SELECTION_LOG_2026-07-30.md`](DICTATION_MODEL_SELECTION_LOG_2026-07-30.md).
- Installed the verified build at `/Applications/WhisperMeet.app` through the guarded updater, which
  refuses to replace the application while WhisperMeet is running and rolls back a failed swap.

## Maintenance cycle — crash-safe recording writes and ASR alternatives

- Replaced every legacy `FileHandle.write(_:)` call in live source-track capture, final WAV mixing,
  interrupted-recording recovery, and the warm dictation helper. That Foundation API raises an
  uncaught `NSFileHandleOperationException` on an I/O failure; all writes now use one throwing
  boundary (`ThrowingFileHandleIO`) so existing recording-preservation and recovery paths receive a
  normal Swift error instead of the app terminating.
- Added a regression test that closes a file handle and proves the failed write throws without
  terminating the test process. Verification: focused test passed; complete suite **157/157**;
  warnings-as-errors release build passed; packaged app built, ad-hoc signed, and passed
  `codesign --verify --deep --strict`.
- Researched and, after explicit approval, isolated and benchmarked current open-source ASR
  alternatives for local English/Mandarin meetings. Qwen3-ASR 1.7B 8-bit was selected over
  SenseVoiceSmall because it combined a 0.38-second warm synthetic result with zero measured English
  WER, Mandarin CER, and code-switch CER. SenseVoice was faster at 0.19 seconds but made a
  code-switch error. Full evidence, versions, hashes, failed/corrected checks, and limitations are
  in [`ASR_EVALUATION_LOG_2026-07-29.md`](ASR_EVALUATION_LOG_2026-07-29.md).
- Added Qwen3-ASR as an opt-in meeting model while keeping Whisper Large as the default. The app
  preserves existing `large`/`turbo` preferences, so no recording or transcript data format changed.
  Qwen runs fully offline after installation, writes only an isolated temporary result before
  updating a meeting, safely falls back to complete text if timestamp alignment cannot be mapped,
  and leaves the recording untouched on failure or cancellation.
- Added a pinned, hash-verifying, staged Qwen installer and installed its 4.2 GB managed runtime
  after approval. Installation/repair cannot run during recording or transcription. The packaged app
  includes both the installer and production helper.
- Final review hardened queued jobs (engine/language snapshots), aligner-failure text preservation,
  Intel availability, installer mutual exclusion, interruption rollback, stale multi-gigabyte
  artifact cleanup, and documentation. Both standards and specification re-reviews reported no
  remaining actionable findings.
- Final verification: shell syntax, Python compilation, and `git diff --check` passed; the complete
  Swift suite passed **169/169**; the warnings-as-errors release build passed; the packaged app
  contains the Qwen installer/helper, is ad-hoc signed, and passed
  `codesign --verify --deep --strict`.

## Round 0 — Recording & transcription visibility
- Recording-health panel that explains itself: one-word status (healthy / check / at-risk),
  per-channel state chips, and a "How this is measured" explainer.
- Live volume bar reacting to whoever is speaking (~15 Hz level stream).
- Predicted recording size while recording (deliverable WAV + honest on-disk footprint).
- Transcription progress bar + ETA, parsed live from the `whisper` CLI's tqdm output
  (`WhisperProgressParser`) — no CLI-contract change; distinguishes model-download from transcribe.
- Import (upload) an existing audio/video file and transcribe it.
- Review: 7 findings fixed (cancellation/termination race, capture-init data race, parser de-dup,
  indeterminate progress bar, import-vs-record state race, size undercount, imported-file recovery
  gap).

## Round 1 — Extract & organize
- Multi-format export: SRT, WebVTT, Markdown, plain, timestamped, JSON (`TranscriptExporter`).
- Global meeting search over titles + transcripts (`TextSearch`).
- Inline meeting rename; duration on sidebar rows; disk-space guard before importing.
- Review: 5 findings fixed (≥100-min timestamp regex, rename focus-commit, search allocation,
  size-aware import guard, recovered-import duration).

## Round 2 — Read & navigate
- Segment-synced playback: tap a line to seek, live highlight of the playing segment, and a "Follow"
  toggle for auto-scroll (`TranscriptPlayback`).
- Find-in-transcript with live filtering; per-segment copy (with/without timestamp).
- Read/Edit toggle for the transcript.
- Review: 3 findings fixed, incl. a latent transcript-edit data-loss bug (normalization now runs
  once via a persisted `transcriptNormalized` flag).

## Round 3 — Throughput & automation
- Transcription queue (`TranscriptionQueue`): recordings/imports transcribe one at a time,
  automatically; queued state with Remove.
- Batch import: select many files at once, each copied in and enqueued.
- Delete now dequeues/cancels first (no queue ghosts); safer missing-meeting handling.

## Round 4 — Suggest vocabulary
- "Suggest Vocab" finds names/key terms in a transcript and offers them in a review sheet; nothing
  is added without explicit confirmation.

## Round 5 — Meeting Notes export
- One-click Markdown "Meeting Notes" combining the Claude summary and the full transcript
  (`MeetingNotesExporter`).

## New tested WhisperCore modules
`WhisperProgressParser`, `RecordingSizeEstimator`, `RecordingLevelMeter` / `RecordingHealthStatus`,
`TranscriptExporter`, `TextSearch`, `TranscriptPlayback`, `TranscriptionQueue`,
`MeetingNotesExporter`, plus `TranscriptFormatter.clock`/`stripTimestamps`.

## Review follow-up — recording performance and correctness
- Replaced raw-linear meters with one tested `RecordingLevelMeter`: perceptual dBFS calibration,
  consistent mic/system/combined scaling, attack/release smoothing, speaking hysteresis, and stale
  channel decay.
- Isolated the ~15 Hz meter stream in a nested observable model so it no longer republishes through
  the root `AppModel` and invalidates the full sidebar/detail hierarchy while recording.
- Closed the local Whisper launch/cancel race with an atomic process-launch handshake; cancellation
  cannot miss a child process that has not quite entered `isRunning` yet.
- Empty interrupted imports are never promoted as recordings. Compressed imports are verified with
  AVFoundation before successful recovery; unverified files remain intact and appear as **Needs
  attention** instead of causing repeated recovery attempts or silent data loss.
- Subtitle and JSON exports now treat the visible, possibly edited transcript as authoritative.
  Precise Whisper timings are retained when lines align; restructured and text-only transcripts get
  safe derived cues instead of stale or empty output. JSON also includes the full transcript text.
- Find-in-transcript now highlights matches and provides match counts plus Previous/Next navigation.
- Playback highlighting now respects segment end times and turns off during silence gaps and after
  the final segment.
- Added 14 regression tests across meter calibration/decay, launch/cancellation races, truncated
  recovery validation, edited/text-only/retimed exports, per-occurrence search, and playback gaps.
- Added one-command quality automation (`Scripts/quality-check.sh`) for diff validation, the full
  test suite, a warnings-as-errors release build, packaging, and signing. The identical gate now
  runs in GitHub Actions for every pull request and `main` push.
- Added a guarded installed-app updater (`Scripts/install-app.sh`) that refuses to replace the app
  while WhisperMeet is running, stages and verifies the replacement, and rolls back if the swap
  fails—protecting active recordings during development updates.
- Recording startup now writes phase timings for ScreenCaptureKit content discovery and stream start
  to the unified macOS log, so any remaining launch lag can be measured instead of guessed.

## Round 6 — Quick Dictation (push-to-talk, any app)
A second, independent feature alongside the meeting recorder: hold **Right Option** anywhere → speak
→ release → local Whisper (`turbo`) transcribes → the text is auto-pasted into the focused field
(clipboard + notification fallback). Menu-bar presence, launch-at-login, and a Quick Dictation
settings section (enable, hold/toggle mode, language, delivery, Accessibility status). 100% local —
no network.
- **Near-instant repeats via a resident "warm" helper** (`whisper_dictate_server.py`): loads the
  model once and serves clips over the child process's stdin/stdout as newline-delimited JSON
  (`DictationProtocol`), so only the first dictation pays the model-load/download cost.
- **Mic-only capture** (`MicDictationRecorder`, AVAudioEngine) — dictation never needs Screen
  Recording permission; clips are ephemeral temp WAVs, never touching `Recordings/` or the meetings
  index.
- **Global push-to-talk** (`HotkeyMonitor`, listen-only CGEventTap) with absolute per-side modifier
  detection; **auto-paste** (`TextInjector`, clipboard + synthesized ⌘V) with an honest clipboard
  fallback; a non-activating floating overlay pill (`DictationOverlay`) that never steals focus.
- Orchestrated by `DictationController` off a pure, tested `DictationSession` state machine;
  disabled while a meeting records (and vice-versa) so the two never contend for the mic.
- New tested `WhisperCore` modules: `WAVWriter` (now the single WAV path, shared with the meeting
  mixer), `DictationSession`, `DictationTextCleanup`, `DictationProtocol`. Suite grew 67 → 78.
- Built subagent-driven with per-task + final adversarial review. Fixes that review caught before
  ship: warm-helper read watchdog (no silent hang); recorder thread-safety + fail-loud empty
  capture; hotkey tap re-enable on OS-disable + correct dual-modifier release; overlay panel
  `canBecomeKey` override (no focus theft); controller coherence (no transcript loss on re-tap, no
  stuck-listening); and — from the whole-branch review — stopping the mic + resetting state when
  dictation is disabled mid-capture (no hot mic after disable), an honest paste result, and a longer
  first-run warm-up.

## Round 7 — Dictation reliability & observability
Driven by a real failure: the dictation helper wasn't installed on a runtime that predated the
feature, so transcription failed with only a "failed" toast. Fixes + a debug surface:
- **Self-healing install**: on enable/launch the app copies the bundled `whisper_dictate_server.py`
  into the runtime if the venv exists but the helper is missing — the "helper not installed" failure
  can no longer happen silently.
- **Customizable trigger key**: a "Change" control in Settings captures whatever key you press
  (validated to modifiers/F-keys, which don't emit text), for keyboards without a Right Option key.
- **Dictation pane** (new sidebar item): a Status/diagnostics panel (runtime, helper, turbo model,
  Microphone, Accessibility, hotkey — each ✓/✗) with a **Run self-test** button that pushes a clip
  through the whole pipeline and reports exactly where it breaks; plus a **persistent local
  history** of every dictation (time, text, outcome: pasted / clipboard / empty /
  failed-with-reason) with Copy and Clear — the fallback for recovering text if a paste misses.
- New tested `WhisperCore` modules `DictationLog` + `DictationKeyName` (suite 78 → 89).
- Review-caught fixes before ship: key-capture event-monitor leak (was hijacking the next keystroke
  app-wide if you left Settings mid-capture), duplicate log entry on a mic-start failure, and a warm
  Whisper process left resident after a self-test while dictation is disabled.

## Round 8 — Quick Dictation runs on MLX (Apple-Silicon), ~3.3× faster
Benchmark-driven engine swap for dictation only. A reproducible local benchmark (`Scripts/bench/`,
10 EN/中文/code-switch clips) compared the current `openai/whisper` turbo (PyTorch, CPU/fp32) against
Apple-native `mlx-whisper` turbo fp16 on this M3 Pro:

| engine | avg release→text | EN WER | 中文 CER | code-switch CER |
|---|---|---|---|---|
| openai/whisper turbo (baseline) | 4.76 s | 0.023 | 0.049 | 0.000 |
| mlx-whisper turbo fp16 | **1.42 s** | 0.023 | 0.049 | 0.000 |

Same `large-v3-turbo` weights and **matched WER/CER on the clips above**, so the accuracy risk is
low — but this is a *synthetic* benchmark (10 TTS clips, one timed pass, fixed engine order, no
noise, accents, long clips, real microphones, vocabulary, or p95/energy measurements), so it shows
"no measured regression here", not "identical output": MLX (Metal fp16) and openai/whisper (CPU
fp32) are different numeric runtimes and are not guaranteed bit-for-bit equal. MLX is purely a
faster (Metal/GPU) runtime. Adopted for dictation; **meetings stay on `openai/whisper` large,
untouched**. Verified the numbers hold in the production stdin/stdout helper path (avg 1.412 s) and
adversarially reviewed. Not "instant like Wispr" (that needs streaming — a separate, deferred bet),
but a real, perceptible win with no downside observed in this benchmark.
- Dictation helper (`whisper_dictate_server.py`) rewritten to `mlx_whisper`, pre-warmed before
  `{"ready":true}`, weights cached locally under app support; `HF_HUB_OFFLINE=1` once cached so
  warm-up never phones home (steady-state 100% local). fp16 (never q4 — protects Mandarin CER).
- Review-hardened before ship: meetings-first setup install (a dictation-only, arm64-only package
  can't abort the meetings runtime), helper auto-syncs into the runtime on version change, warm-up
  errors surfaced to diagnostics, conservative multi-term phantom-echo guard.
- Also this round: business vocabulary now feeds dictation's `initial_prompt` (shared, tested
  `VocabularyPrompt`). Suite grew 89 → 97 tests.

## Round 9 — Transcript quality review
Whisper computes per-segment confidence metrics — `avg_logprob`, `no_speech_prob`,
`compression_ratio` — and uses them internally to reject bad decodes, but the CLI only *reports*
them and WhisperMeet was throwing them away. This round keeps them and turns them into a focused,
**read-only** proofreading aid: the segments Whisper was least sure about are surfaced so the user
reviews a handful instead of re-reading everything. See `docs/TRANSCRIPT_QUALITY.md`.
- `TranscriptSegment` gains optional `avgLogprob`/`noSpeechProb`/`compressionRatio`
  (backward-compatible `Codable` — transcripts stored before this feature decode with `nil` metrics
  and are treated as *unscored*, never flagged). `LocalWhisperClient` parses the fields; the JSON
  schema and thresholds were verified against the installed `openai/whisper` `transcribe.py`.
- New pure, tested `TranscriptQuality` module classifies each scored segment using Whisper's **own**
  default thresholds — `logprob < -1.0`, `no_speech > 0.6`, `compression > 2.4` — so a flag means
  the same thing Whisper's internal quality gate means: `lowConfidence`, `likelySilence` (the
  classic silence hallucination — high no-speech *and* low confidence), or `repetitive`.
- Transcript detail shows an unobtrusive banner ("N segments may need a look") with prev/next
  step-through and a margin marker on flagged rows (suppressed during find-in-transcript). Nothing
  is ever auto-changed; the audio is never touched.
- Adversarially reviewed (no Critical/Important findings); Minor consistency fix applied. Suite 97 →
  110 tests.

## Round 10 — Preflight test recording
Answers the single biggest anxiety of any recorder — *will it actually capture when it matters?*
WhisperMeet records two independent tracks (your mic + the Mac's system audio) and either can fail
silently. Before a critical meeting you can now run a short, **disposable** test that records a few
seconds of both channels, analyzes each for real signal, and tells you plainly whether both are
captured — with specific guidance when one isn't. See `docs/PREFLIGHT_TEST.md`.
- New pure, tested `WhisperCore` modules: `PreflightSignalAnalyzer` (peak/rms → `silent`/`faint`/
  `ok`/`hot`, plus a little-endian Float32 `.f32` decoder) and `PreflightAssessment` (per-channel
  verdict + headline). The two channels are judged differently on purpose: a silent **microphone**
  is a firm failure; silent **system audio** is informational (it's only captured while another app
  is playing sound). 15 tests.
- `AppModel` drives the capture via a **dedicated** `AudioCaptureEngine` into a temp directory —
  never the meeting library, never a `MeetingRecord` — with an 8-second countdown, cancellation, and
  playback of the sample. The Record view gains a "Test Recording…" control opening a countdown →
  analyzing → per-channel result sheet.
- Adversarially reviewed; fixed one Critical + two Important concurrency/lifecycle findings before
  ship: the capture task is now the single owner of the engine (a Cancel during the
  non-cancellation-aware `start()` can no longer orphan a live stream), the error path can't
  resurrect a dismissed sheet, and import is blocked while a test is active. Suite 110 → 125.

## Round 11 — Recording markers
In a long meeting, the moments that matter are a handful of points in an hour of audio. Markers let
you flag them *as they happen* (a button or **⇧⌘M**) — or later from playback — then jump straight
back and see them in your exported notes, without scrubbing the whole recording. A marker is pure
metadata (just a timestamp); the audio is **never touched**. See `docs/RECORDING_MARKERS.md`.
- New pure, tested `WhisperCore` modules: `RecordingMarker` (Codable) and `RecordingMarkers` helpers
  — sorted insert with negative-offset clamp, 1-based display labels, active-segment lookup (robust
  to out-of-order segments), and a `## Markers` Markdown section for Meeting Notes.
- `MeetingRecord` gains an optional `markers` field (backward-compatible, like
  `transcriptNormalized`) and an `orderedMarkers` convenience.
- `AppModel` holds `pendingMarkers` during a live recording (⇧⌘M → offset from the recording timer),
  persists them on stop and through **in-process finalization recovery**, discards them on cancel.
  (A hard crash before Stop still loses markers dropped pre-crash — the audio is always recovered;
  live markers are disposable metadata, see `RECORDING_MARKERS.md`.) Plus add/remove/rename for
  saved meetings.
- UI: an "Add Marker" control + live count in the recording panel; a markers strip in playback
  (click a chip to seek, add at the current position, rename/delete); markers are also viewable and
  manageable before a transcript exists; Meeting Notes export includes the Markers section.
- Adversarially reviewed; fixed the Important "markers invisible until transcribed" gap and two
  Minor issues (out-of-order segment context, the ⌘M/Minimize shortcut clash) before ship;
  documented the bounded live-offset clock and crash-before-save behavior. Suite 125 → 138.

## Round 11.5 — one-click "Copy AI Prompt" for vocabulary
- A button on the Business Vocabulary screen copies a ready-made prompt
  (`VocabularyPrompt. generationPrompt`) to paste into any AI chat; the chat's one-term-per-line
  output pastes straight back into the Add box. Keeps the original script (English/中文), never
  translates, caps at ~80 terms.
- Privacy caution added (Round 12): the prompt is for an *external* chat, so anything pasted there
  leaves this Mac — surfaced in the UI and tooltip so business docs aren't shared unknowingly.

## Round 12 — external-review follow-ups
Independently verified all 23 findings of a code review (0 refuted; 19 confirmed, 4 partial), then
fixed **all 23**, each with tests where the logic is pure `WhisperCore`. Non-negotiable invariants
preserved. Suite 139 → 156.
- **Dictation accuracy (F6):** prompt-echo suppression now requires acoustic corroboration
  (`no_speech_prob ≥ 0.6`) before blanking, so genuinely dictated adjacent vocab terms ("Acme
  Kubernetes") are no longer silently deleted.
- **Dictation reliability (F4, F1, F3, F9):** an interrupted MLX download no longer poisons the
  cache into permanent offline mode (gate on snapshot completeness + self-repair); `shutdown()`
  interrupts in-flight helper work off-queue instead of waiting out the 120s/1800s read timeout;
  `FallbackDictationEngine` wires the batch openai/whisper engine so Intel / no-MLX / broken-install
  machines keep dictation; helper stderr is captured and surfaced in errors (was discarded).
- **Capture ownership (F2, F5):** one `isMicrophoneBusy` guard closes the preflight↔dictation
  double-capture hole and the preflight-cancel teardown race.
- **Preflight honesty (F17):** readiness needs *sustained* signal (crest factor), so a single click
  can't report "ready".
- **Quality review (F12, F22, F18):** `likely-silence` now catches the confident hallucinations
  Whisper actually emits (was an unreachable subset of Whisper's own skip rule); review steps
  through worst-first by severity (no hidden cap), banner shows "% clean"; once a transcript is
  edited its segment-derived quality flags are hidden (they no longer describe the shown text).
- **Markers (F16, F19):** marker-context fallback is bounded to nearby speech (no stale line from
  minutes earlier); export drops segment-derived context once the transcript is edited.
- **Dictation vocabulary (F10):** an optional "use business vocabulary for dictation" toggle
  (default on).
- **Perf (F21, F20):** playback active-segment lookup is linear not O(n²); transcription progress
  persists the `.processing` transition once instead of rewriting the index every tick.
- **Diagnostics / a11y / privacy / docs (F8, F15, F13, F11/F14, F7, F23):** diagnostics check the
  MLX cache not the old `.pt`; marker-delete a11y label; a privacy caution on "Copy AI Prompt";
  benchmark "zero accuracy risk / no downside" claims softened to match the synthetic evidence;
  marker crash-recovery wording corrected; README gained a features section.
