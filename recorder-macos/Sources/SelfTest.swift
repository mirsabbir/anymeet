import AppKit
import AVFoundation
import CoreAudio
import CryptoKit
import ScreenCaptureKit
import WebKit

/// What the app records with: ScreenCaptureKit normally, a fake for the self-test.
protocol Capture: AnyObject {
    var onStreamError: ((Error) -> Void)? { get set }
    func start(in folder: URL, live: Bool) async throws
    /// What isn't being recorded right now; asked every second.
    func problems() -> [String]
    func stop() async -> [String]
    /// Report a stop that came from macOS rather than from AnyMeet (self-test only).
    func simulateSystemStop() async
    /// Stop the way the system's ⏹ in the menu bar does: no stream-delegate call (self-test only).
    func simulateMenuBarStop() async
    /// Make the microphone fail while recording (self-test only).
    func breakMicrophone(_ fault: MicFault) async
}

/// `writer`: its file can't be written any more. `audio`: no more buffers arrive, like a headset that ran out.
enum MicFault { case writer, audio }

extension Recorder: Capture {
    func breakMicrophone(_ fault: MicFault) async {
        guard fault == .audio else { return breakMicrophoneFile() }
        // Go over to a second microphone, then take that one away.
        var device = AudioObjectID(0)
        let uid = "anymeet-selftest-microphone"
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AnyMeet self-test", kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: AVCaptureDevice.default(for: .audio)?.uniqueID ?? ""]]]
        AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
        try? await Task.sleep(for: .seconds(1))
        useMicrophone(uid)
        try? await Task.sleep(for: .seconds(2))
        AudioHardwareDestroyAggregateDevice(device)
    }
}

/// Feeds a short spoken clip to the microphone's AudioFileWriter, and silence (or `--fake-system <wav>`)
/// to the system audio's, at the pace ScreenCaptureKit does. So the self-test covers everything except
/// screen capture, which needs a permission a test run can't grant itself.
final class FakeCapture: Capture {
    var onStreamError: ((Error) -> Void)?
    private var writers: [AudioFileWriter] = []  // microphone, system audio
    private var feeders: [Task<Void, Never>] = []
    private var started = SuspendingClock.now
    private let speech = FileManager.default.temporaryDirectory.appending(path: "anymeet-selftest-speech.wav")
    static let systemClip: URL? = CommandLine.arguments.firstIndex(of: "--fake-system")
        .flatMap { $0 + 1 < CommandLine.arguments.count ? URL(filePath: CommandLine.arguments[$0 + 1]) : nil }

    func start(in folder: URL, live: Bool) async throws {
        let say = Process()
        say.executableURL = URL(filePath: "/usr/bin/say")
        say.arguments = ["--file-format=WAVE", "--data-format=LEI16@16000", "-o", speech.path,
                         "Hello, this is an AnyMeet self test. We deploy the API next quarter."]
        try say.run()
        say.waitUntilExit()
        for (name, clip) in [("mic", speech), ("system", Self.systemClip)] {
            writers.append(AudioFileWriter(url: folder.appending(path: "\(name).m4a"), live: live ? folder.appending(path: "live/\(name).wav") : nil))
            feeders.append(feed(clip, to: writers.last!))
        }
        started = .now
    }

    func problems() -> [String] { writers.compactMap { $0.problem(since: started) } }

    /// Sends the clip in real time, then silence, like a microphone in a quiet room, until the recording stops.
    private func feed(_ clip: URL?, to writer: AudioFileWriter) -> Task<Void, Never> {
        let clock = CMClockGetHostTimeClock(), start = clock.time
        return Task.detached {
            let audio = clip.flatMap(AVAudioPCMBuffer.reading)
            let format = audio?.format ?? AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
            let step = Int(format.sampleRate / 10)
            var sent = 0
            while !Task.isCancelled {
                while Double(sent) / format.sampleRate < (clock.time - start).seconds {
                    let time = start + CMTime(value: CMTimeValue(sent), timescale: CMTimeScale(format.sampleRate))
                    let piece = AVAudioPCMBuffer.silence(format, frames: step)
                    if let audio { piece.copy(audio, from: sent) }
                    if let buffer = piece.sampleBuffer(at: time) { writer.append(buffer) }
                    sent += step
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func simulateSystemStop() async {
        onStreamError?(NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
    }

    /// No recording output here; report what Recorder reports when its output finishes unasked.
    func simulateMenuBarStop() async {
        onStreamError?(RecorderError.stoppedFromMenuBar)
    }

    func breakMicrophone(_ fault: MicFault) async {
        guard let mic = writers.first else { return }
        switch fault {
        case .writer: mic.breakForTest()
        case .audio: feeders.first?.cancel()
        }
    }

    func stop() async -> [String] {
        let length = started.duration(to: .now).seconds
        for feeder in feeders { feeder.cancel(); await feeder.value }
        var problems: [String] = []
        for writer in writers {
            if let problem = await writer.finish(length: length) { problems.append(problem) }
        }
        (writers, feeders) = ([], [])
        return problems
    }
}

private extension AVAudioPCMBuffer {
    static func reading(_ url: URL) -> AVAudioPCMBuffer? {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return nil }
        return buffer
    }

    /// Fills this buffer with `source`'s samples from `offset` on; what lies past its end stays as it is.
    func copy(_ source: AVAudioPCMBuffer, from offset: Int) {
        guard let to = floatChannelData, let from = source.floatChannelData else { return }
        for i in 0..<max(0, min(Int(frameLength), Int(source.frameLength) - offset)) {
            for c in 0..<Int(format.channelCount) { to[c][i] = from[c][offset + i] }
        }
    }
}

/// `AnyMeet --self-test <report.json> [--fake-capture]`: drives the real app through a
/// recording, the transcriber, the menu-bar icon and the Settings window, checks each
/// step, writes a JSON report and exits 0 (all passed) or 1. Uses the clipboard and
/// restores it afterwards. Removes the meeting folder it creates.
///
/// `--recording-test` runs only the checks of the recordings themselves (recordingTest): no
/// transcriber, clipboard or window focus needed, so it also runs in CI. Without `--fake-capture`
/// it records the real screen, microphone and system audio.
///
/// `--download-test <model id>` runs only the model download instead: it picks the model in
/// Settings the way a user does and follows the progress to the end. Start it with HF_HOME
/// set to an empty folder, so it really downloads and leaves the user's model cache alone.
@MainActor
enum SelfTest {
    nonisolated static let enabled = CommandLine.arguments.contains("--self-test")
    nonisolated static let fakeCapture = CommandLine.arguments.contains("--fake-capture")

    static func run(_ app: AppDelegate, report: URL) async {
        var checks: [[String: Any]] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            checks.append(["name": name, "ok": ok, "detail": detail])
            print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")")
        }
        func skip(_ name: String, _ reason: String) {
            checks.append(["name": name, "ok": true, "skipped": true, "detail": reason])
            print("SKIP  \(name)  [\(reason)]")
        }
        func wait(_ seconds: Double, until done: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() && Date() < deadline { try? await Task.sleep(for: .milliseconds(200)) }
            return done()
        }

        if let i = CommandLine.arguments.firstIndex(of: "--download-test"), i + 1 < CommandLine.arguments.count {
            await downloadTest(CommandLine.arguments[i + 1], check)
            finish(checks, report)
        }
        if CommandLine.arguments.contains("--recording-test") {
            await recordingTest(app, check, wait)
            finish(checks, report)
        }
        if CommandLine.arguments.contains("--speakers-test") {
            await speakersRecordingTest(app, report: report, check, wait)
            finish(checks, report)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--cloud-test"), i + 1 < CommandLine.arguments.count {
            await cloudTest(copying: URL(filePath: CommandLine.arguments[i + 1]), shots: report.deletingLastPathComponent(), check, wait)
            finish(checks, report)
        }

        let savedMode = UserDefaults.standard.string(forKey: "transcribeMode")  // nil = never set; restore exactly
        Preferences.transcribeMode = "after"  // steps 2-4 cover transcribing after the meeting

        // 1. Menu bar while idle.
        var look = app.menuBarLook()
        check("idle: bubble icon, no tint, no timer", look.icon == "bubble" && !look.red && look.title.isEmpty, "\(look)")

        // 2. Start from the menu-bar icon (same action a click sends).
        app.simulateStatusItemClick()
        let started = await wait(10) { app.isRecording }
        look = app.menuBarLook()
        check("recording started from the menu-bar icon", started, app.recording["message"] as? String ?? "")
        check("recording: red bubble with a timer", look.icon == "bubble" && look.red && look.title.contains(":"), "\(look)")
        try? await Task.sleep(for: .seconds(6))  // the spoken clip plays in real time
        let folder = app.currentFolder

        // 3. Stop from the menu-bar icon; the icon must leave the recording look.
        app.simulateStatusItemClick()
        let stopped = await wait(30) { app.recording["state"] as? String == "idle" }
        look = app.menuBarLook()
        check("stopped from the menu-bar icon", stopped, app.recording["message"] as? String ?? "")
        check("after stop: not red, no timer", !look.red && look.title.isEmpty, "\(look)")

        // 4. The transcriber starts (uv and ffmpeg found) and the icon returns to idle when it ends.
        let message = app.recording["message"] as? String ?? ""
        check("transcriber started", message.hasPrefix("Transcribing"), message)
        let finished = await wait(180) { TranscriptionRunner.shared.running.isEmpty }
        look = app.menuBarLook()
        check("transcription finished within 3 minutes", finished)
        check("after transcription: idle bubble, no tint, no timer", look.icon == "bubble" && !look.red && look.title.isEmpty, "\(look)")
        if let folder {
            let log = (try? String(contentsOf: folder.appending(path: "transcribe.log"), encoding: .utf8)) ?? ""
            check("transcriber ran cleanly (no 'not found', no Python error)",
                  !log.isEmpty && !log.contains("not found") && !log.contains("Traceback"),
                  String(log.split(separator: "\n").last ?? ""))
            check("transcript.json written", FileManager.default.fileExists(atPath: folder.appending(path: "transcript.json").path))

            // 4b. The in-app player, the way a user reaches it: click a segment's time in the
            //     transcript; the speaker's track must load and seek inside the window (muted here).
            WebWindows.shared.showMeetings(id: folder.lastPathComponent)
            try? await Task.sleep(for: .seconds(3))
            if let (window, web) = WebWindows.shared.window("meetings") {
                let result = (try? await web.callAsyncJavaScript("""
                    const play = HTMLMediaElement.prototype.play
                    HTMLMediaElement.prototype.play = function () { this.muted = true; return play.call(this) }
                    const at = document.querySelector('.segment .at')
                    if (!at) return 'no segment to click'
                    at.click()
                    for (let i = 0; i < 50; i++) {
                      const a = document.querySelector('.player audio')
                      if (a && a.readyState >= 1 && a.duration > 0) {
                        a.currentTime = Math.min(1, a.duration / 2)
                        await new Promise((ok) => { a.onseeked = ok; setTimeout(ok, 3000) })
                        return `duration ${a.duration.toFixed(1)} s, seeked to ${a.currentTime.toFixed(1)} s, from ${a.currentSrc.split(':')[0]}`
                      }
                      await new Promise((ok) => setTimeout(ok, 200))
                    }
                    const a = document.querySelector('.player audio')
                    return a ? `audio not playable (error ${a.error && a.error.code})` : 'no player opened'
                    """, arguments: [:], in: nil, contentWorld: .page)) as? String ?? "script failed"
                check("player: clicking a segment's time plays its track in the app", result.hasPrefix("duration") && !result.contains("seeked to 0.0"), result)
                window.close()
            } else {
                check("player: Meetings window opened", false)
            }
            try? FileManager.default.removeItem(at: folder)
        }

        // 5. macOS stops the capture (the system indicator's Stop): AnyMeet must stop fully too.
        //    Transcription is off here: step 4 already covered it, and it saves a Gemini call.
        Preferences.transcribeMode = "off"
        app.simulateStatusItemClick()
        if await wait(10, until: { app.isRecording }) {
            try? await Task.sleep(for: .seconds(2))
            let systemFolder = app.currentFolder
            await app.simulateSystemStop()
            let stoppedBySystem = await wait(30) { app.recording["state"] as? String == "idle" }
            look = app.menuBarLook()
            check("macOS stop: AnyMeet stops too", stoppedBySystem, app.recording["message"] as? String ?? "")
            check("macOS stop: no red icon, no timer", !look.red && look.title.isEmpty, "\(look)")
            if let systemFolder {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: systemFolder.path)) ?? []
                check("macOS stop: the recording is saved", names.contains { $0.hasPrefix("mic.") }, names.joined(separator: ", "))
                try? FileManager.default.removeItem(at: systemFolder)
            }
        } else {
            check("second recording started", false)
        }

        // 5b. The system's ⏹ in the menu bar stops a display without telling the stream
        //     delegate: AnyMeet must notice, stop fully, and leave no menu-bar item behind.
        let itemsIdle = app.menuBarItemCount
        app.simulateStatusItemClick()
        if await wait(10, until: { app.isRecording }) {
            try? await Task.sleep(for: .seconds(2))
            let menuFolder = app.currentFolder
            let itemsRecording = app.menuBarItemCount
            await app.simulateMenuBarStop()
            let stopped = await wait(30) { app.recording["state"] as? String == "idle" }
            check("menu-bar ⏹: AnyMeet stops too", stopped, app.recording["message"] as? String ?? "")
            try? await Task.sleep(for: .seconds(1))
            check("menu-bar ⏹: no menu-bar item left behind", app.menuBarItemCount == itemsIdle,
                  "idle \(itemsIdle), recording \(itemsRecording), after \(app.menuBarItemCount)")
            if let menuFolder { try? FileManager.default.removeItem(at: menuFolder) }
        } else {
            check("third recording started", false)
        }

        // 6. Live transcription: text must appear while still recording, and the run
        //    must finish cleanly after Stop.
        Preferences.transcribeMode = "live"
        app.simulateStatusItemClick()
        if await wait(10, until: { app.isRecording }), let liveFolder = app.currentFolder {
            let transcript = liveFolder.appending(path: "transcript.json")
            check("live: transcriber starts with the recording", !TranscriptionRunner.shared.running.isEmpty,
                  app.recording["message"] as? String ?? "")
            let early = await wait(45) { FileManager.default.fileExists(atPath: transcript.path) }
            check("live: transcript appears while still recording", early && app.isRecording,
                  early ? "recording: \(app.isRecording)" : "no transcript.json after 45 s")
            app.simulateStatusItemClick()
            _ = await wait(30) { app.recording["state"] as? String == "idle" }
            let finished = await wait(180) { TranscriptionRunner.shared.running.isEmpty }
            look = app.menuBarLook()
            let log = (try? String(contentsOf: liveFolder.appending(path: "transcribe.log"), encoding: .utf8)) ?? ""
            check("live: finishes after Stop", finished && !log.contains("Traceback"), String(log.split(separator: "\n").last ?? ""))
            check("live: live/ folder cleaned up", !FileManager.default.fileExists(atPath: liveFolder.appending(path: "live").path))
            check("live: icon back to idle", look.icon == "bubble" && !look.red && look.title.isEmpty, "\(look)")
            try? FileManager.default.removeItem(at: liveFolder)
        } else {
            check("live: recording started", false)
        }
        if let savedMode { Preferences.transcribeMode = savedMode } else { UserDefaults.standard.removeObject(forKey: "transcribeMode") }
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appending(path: "anymeet-selftest-speech.wav"))

        // 7. Paste into the API key field with Cmd+V, and copy from the page.
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        WebWindows.shared.showSettings(tab: "transcription")
        try? await Task.sleep(for: .seconds(2))
        if let (window, web) = WebWindows.shared.window("settings") {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            window.makeFirstResponder(web)
            _ = try? await web.evaluateJavaScript("document.getElementById('key').focus(); document.getElementById('key').value = ''; 1")
            pasteboard.clearContents()
            pasteboard.setString("anymeet-selftest-key", forType: .string)
            // (a) Cmd+V must map to Paste in the Edit menu: without it macOS never delivers
            //     paste to the page. (b) The field must accept that Paste. Sending the menu's
            //     action directly keeps this independent of which app is in front.
            let pasteItem = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
                .first { $0.keyEquivalent == "v" && $0.keyEquivalentModifierMask == .command }
            check("Edit menu maps Cmd+V to Paste", pasteItem?.action == #selector(NSText.paste(_:)),
                  pasteItem.map { "\($0.title) → \($0.action.map(NSStringFromSelector) ?? "nil")" } ?? "no Cmd+V item")
            if NSApp.isActive {  // WebKit only pastes into the focused field of the active window
                if let action = pasteItem?.action { NSApp.sendAction(action, to: web, from: pasteItem) }
                try? await Task.sleep(for: .milliseconds(500))
                let value = (try? await web.evaluateJavaScript("document.getElementById('key').value")) as? String ?? ""
                check("Paste puts the clipboard into the API key field", value == "anymeet-selftest-key", "field: '\(value)'")
            } else {
                skip("Paste puts the clipboard into the API key field", "AnyMeet is not the frontmost app; macOS won't let it take focus")
            }

            pasteboard.clearContents()
            _ = try? await web.callAsyncJavaScript("await navigator.clipboard.writeText('anymeet-copy-test'); return 1",
                                                   arguments: [:], in: nil, contentWorld: .page)
            let copied = pasteboard.string(forType: .string) ?? ""
            check("Copy transcript can write to the clipboard", copied == "anymeet-copy-test", "clipboard: '\(copied)'")
            window.close()
        } else {
            check("Settings window opened", false)
        }
        pasteboard.clearContents()
        if let saved { pasteboard.setString(saved, forType: .string) }

        await speakersTest(check)
        await recordingTest(app, check, wait)
        finish(checks, report)
    }

    /// 9. The recordings themselves: every Start gets its own folder, the files are as long as the
    ///    recording, and audio that isn't being recorded shows while recording, not after.
    private static func recordingTest(_ app: AppDelegate, _ check: (String, Bool, String) -> Void,
                                      _ wait: (Double, () -> Bool) async -> Bool) async {
        await writerTest(check)
        let made = FileManager.default.temporaryDirectory
        for (id, expected) in [("2026-12-31_1404", "2026-12-31T14:04:00"), ("2026-12-31_1404_2", "2026-12-31T14:04:00"), ("2026-12-31_1404_12", "2026-12-31T14:04:00")] {
            let got = MeetingStore.startedAt(id: id, folder: made)
            check("started at: \(id)", got == expected, got)
        }
        let created = (try? made.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        let other = MeetingStore.startedAt(id: "Team lunch", folder: made)
        check("started at: a folder with another name uses its creation date", other == created.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)T\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)", timeZone: .current, calendar: .current)), other)

        let savedMode = UserDefaults.standard.string(forKey: "transcribeMode"), savedBackup = Preferences.autoBackup
        Preferences.transcribeMode = "off"
        Preferences.autoBackup = false  // test recordings stay on this Mac
        defer {
            if let savedMode { Preferences.transcribeMode = savedMode } else { UserDefaults.standard.removeObject(forKey: "transcribeMode") }
            Preferences.autoBackup = savedBackup
        }
        func message() -> String { app.recording["message"] as? String ?? "" }
        func start() async -> URL? {
            app.simulateStatusItemClick()
            return await wait(15, { app.isRecording }) ? app.currentFolder : nil
        }
        func stop() async {
            app.simulateStatusItemClick()
            _ = await wait(30, { app.recording["state"] as? String == "idle" })
        }

        // Start, Stop, Start within one clock minute, keeping the first folder.
        let seconds = fakeCapture ? 7.0 : 32.0
        let second = Calendar.current.component(.second, from: Date())
        if Double(second) + seconds > 52 { try? await Task.sleep(for: .seconds(61 - second)) }  // both starts in one minute
        var folders: [URL] = [], before = ""
        for n in ["first", "second"] {
            guard let folder = await start() else { check("same minute: \(n) recording started", false, message()); continue }
            let began = Date()
            var warnings = Set<String>()
            while Date().timeIntervalSince(began) < (n == "first" ? seconds : seconds + 4) {
                if message().contains("⚠️") { warnings.insert(message()) }
                try? await Task.sleep(for: .milliseconds(200))
            }
            let length = Date().timeIntervalSince(began)
            await stop()
            check("same minute: no warning during the \(n) recording", warnings.isEmpty, warnings.joined(separator: "; "))
            check("same minute: \(n) recording saved", message() == "Saved \(folder.lastPathComponent)", message())
            for file in ["mic.m4a", "system.m4a"] + (fakeCapture ? [] : ["display-1.mp4"]) {
                let saved = await AudioFileWriter.seconds(of: folder.appending(path: file))
                check("same minute: \(n) \(file) is as long as the recording", abs(saved - length) < 2, String(format: "%.1f of %.1f s", saved, length))
            }
            folders.append(folder)
            if n == "first" { before = fingerprint(folder) }
        }
        if folders.count == 2 {
            let names = folders.map(\.lastPathComponent)
            check("same minute: the second recording has its own folder", names[1] == names[0] + "_2", names.joined(separator: ", "))
            check("same minute: the first recording is unchanged", fingerprint(folders[0]) == before, "")
        }
        for folder in Set(folders) { try? FileManager.default.removeItem(at: folder) }

        // A double click is one Start, not two recordings on top of each other.
        func meetings() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: Preferences.meetingsRoot.path)) ?? []) }
        let known = meetings()
        app.simulateStatusItemClick()
        app.simulateStatusItemClick()
        if await wait(15, { app.isRecording }), let folder = app.currentFolder {
            try? await Task.sleep(for: .seconds(6))
            await stop()
            let new = meetings().subtracting(known), saved = await AudioFileWriter.seconds(of: folder.appending(path: "mic.m4a"))
            check("double click: one recording, saved", new.count == 1 && saved > 5 && message().hasPrefix("Saved"), String(format: "%.1f s · ", saved) + "\(new.sorted()) · " + message())
            for name in new { try? FileManager.default.removeItem(at: Preferences.meetingsRoot.appending(path: name)) }
        } else {
            check("double click: recording started", false, message())
        }

        // The microphone fails while recording: the menu bar, the window and a notification say so within 10 s.
        for (fault, name) in [(MicFault.writer, "file can't be written"), (.audio, "audio stops")] {
            guard let folder = await start() else { check("microphone \(name): recording started", false, message()); continue }
            WebWindows.shared.window("meetings")?.0.close()
            try? await Task.sleep(for: .seconds(4))
            app.lastNotification = ""
            let broke = Date()
            await app.breakMicrophone(fault)
            if fault == .audio && !fakeCapture {
                // The recorder goes back to the microphone by itself; the rest of the audio must be there.
                try? await Task.sleep(for: .seconds(12))
                let length = Date().timeIntervalSince(broke) + 4
                await stop()
                let saved = await AudioFileWriter.seconds(of: folder.appending(path: "mic.m4a"))
                check("microphone \(name): recorded again by itself", abs(saved - length) < 2 && message().hasPrefix("Saved"), String(format: "%.1f of %.1f s · ", saved, length) + message())
            } else {
                let shown = await wait(15, { app.menuBarLook().icon != "bubble" && message().hasPrefix("⚠️") })
                let hidden = !app.iconVisible, opened = WebWindows.shared.window("meetings") != nil
                let took = Date().timeIntervalSince(broke)
                check("microphone \(name): shown within 10 s", shown && took <= 10, String(format: "%.1f s · ", took) + message())
                check("microphone \(name): menu-bar icon changed, timer still running", app.menuBarLook().icon == "exclamationmark.triangle.fill" && app.menuBarLook().title.contains(":"), "\(app.menuBarLook())")
                check("microphone \(name): notification sent", app.lastNotification.contains("microphone"), app.lastNotification)
                check("microphone \(name): the window opens when the icon is hidden", opened || !hidden, "icon hidden: \(hidden), window opened: \(opened)")
                WebWindows.shared.showMeetings()
                try? await Task.sleep(for: .seconds(2))
                let page = (try? await WebWindows.shared.window("meetings")?.1.evaluateJavaScript("document.querySelector('.rec-problem')?.innerText ?? ''")) as? String ?? ""
                check("microphone \(name): the window says so", page.contains("microphone"), page)
                try? await Task.sleep(for: .seconds(max(0, 12 - Date().timeIntervalSince(broke))))  // clearly shorter than the rest
                await stop()
                check("microphone \(name): after Stop it says what is missing", message().hasPrefix("⚠️") && message().contains("microphone: only"), message())
                check("microphone \(name): icon back to normal after Stop", app.menuBarLook().icon == "bubble" && !app.menuBarLook().red, "\(app.menuBarLook())")
            }
            WebWindows.shared.window("meetings")?.0.close()
            try? FileManager.default.removeItem(at: folder)
        }
        if let folder = await start() {
            check("a new recording starts without the old warning", app.menuBarLook().icon == "bubble" && message() == "Recording", message())
            await stop()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// AudioFileWriter with synthetic audio, in a temporary folder.
    private static func writerTest(_ check: (String, Bool, String) -> Void) async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "anymeet-selftest-writer")
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mic = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        /// 0.1 s of a 440 Hz tone for each moment in `times` (tenths of a second).
        func write(_ times: some Sequence<Int>, _ format: AVAudioFormat, to writer: AudioFileWriter) {
            for t in times {
                let piece = AVAudioPCMBuffer.silence(format, frames: Int(format.sampleRate / 10))
                for i in 0..<Int(piece.frameLength) { piece.floatChannelData![0][i] = 0.3 * sinf(Float(i) * 2 * .pi * 440 / Float(format.sampleRate)) }
                if let buffer = piece.sampleBuffer(at: CMTime(value: CMTimeValue(1_000 + t), timescale: 10)) { writer.append(buffer) }
            }
        }
        func result(_ writer: AudioFileWriter, _ seconds: Double) async -> (Bool, String) {
            let problem = await writer.finish(length: seconds)
            let saved = await AudioFileWriter.seconds(of: writer.url)
            return (writer.error == nil && abs(saved - seconds) < 0.3, String(format: "%.2f of %.0f s ", saved, seconds) + (problem ?? ""))
        }
        /// The loudest sample between two moments of a file.
        func peak(_ url: URL, _ from: Double, _ to: Double) -> Float {
            guard let file = try? AVAudioFile(forReading: url), let audio = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
                  (try? file.read(into: audio)) != nil, let samples = audio.floatChannelData?[0] else { return -1 }
            let rate = file.processingFormat.sampleRate
            return (Int(from * rate)..<min(Int(to * rate), Int(audio.frameLength))).reduce(0) { max($0, abs(samples[$1])) }
        }

        let normal = AudioFileWriter(url: folder.appending(path: "normal.m4a"))
        write(0..<200, mic, to: normal)
        var (ok, detail) = await result(normal, 20)
        check("writer: 20 s of audio make a 20 s file", ok, detail)

        let before = fingerprint(folder)
        let second = AudioFileWriter(url: normal.url)
        write(0..<1, mic, to: second)
        try? await Task.sleep(for: .milliseconds(300))
        check("writer: an existing file is reported with the first buffer", second.error != nil, second.error?.localizedDescription ?? "no error")
        write(1..<50, mic, to: second)
        await second.finish()
        check("writer: an existing file is left as it is", fingerprint(folder) == before, "")

        let gap = AudioFileWriter(url: folder.appending(path: "gap.m4a"))
        write(Array(0..<80) + Array(150..<200), mic, to: gap)
        (ok, detail) = await result(gap, 20)
        check("writer: 7 s without audio stay 7 s, so the tracks stay in step", ok, detail)
        check("writer: the silence is where the audio was missing", peak(gap.url, 6, 7.8) > 0.2 && peak(gap.url, 8.2, 14.8) < 0.01 && peak(gap.url, 15.2, 19) > 0.2, "")
        check("writer: audio missing in the middle is reported after Stop", detail.contains("only 00:13 of 00:20"), detail)

        let late = AudioFileWriter(url: folder.appending(path: "late.m4a"), start: CMTime(value: 1_000, timescale: 10))
        write(30..<200, mic, to: late)
        (ok, detail) = await result(late, 20)
        check("writer: a microphone that starts 3 s late stays 3 s late", ok && peak(late.url, 0, 2.8) < 0.01 && peak(late.url, 3.2, 19) > 0.2, detail)

        let other = AudioFileWriter(url: folder.appending(path: "other.m4a"))
        write(0..<100, mic, to: other)
        write(100..<200, AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!, to: other)
        (ok, detail) = await result(other, 20)
        check("writer: another microphone's format half way is recorded too", ok && peak(other.url, 11, 19) > 0.2, detail)

        for (rate, channels) in [(96_000.0, 1), (192_000, 2), (48_000, 8)] {  // studio interfaces
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
            let format = channels > 2 ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
                                      : AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels))!
            let studio = AudioFileWriter(url: folder.appending(path: "studio-\(Int(rate))-\(channels).m4a"))
            write(0..<100, format, to: studio)
            (ok, detail) = await result(studio, 10)
            check("writer: \(Int(rate / 1000)) kHz, \(channels) channels are recorded", ok && peak(studio.url, 1, 9) > 0.2, detail)
        }

        // What a crash or a full disk leaves behind: the file as it is while still being written.
        let open = AudioFileWriter(url: folder.appending(path: "open.m4a")), cut = folder.appending(path: "cut.m4a")
        write(0..<400, mic, to: open)
        try? await Task.sleep(for: .seconds(1))
        try? FileManager.default.copyItem(at: open.url, to: cut)
        let kept = await AudioFileWriter.seconds(of: cut)
        check("writer: a file that was never closed keeps its audio, but for the last seconds", kept >= 25, String(format: "%.1f of 40 s", kept))
        await open.finish()

        let failed = AudioFileWriter(url: folder.appending(path: "failed.m4a"))
        write(0..<300, mic, to: failed)
        failed.breakForTest()
        write(300..<400, mic, to: failed)
        await failed.finish()
        let rest = await AudioFileWriter.seconds(of: failed.url)
        check("writer: when writing fails, what was recorded before stays playable", failed.error != nil && rest >= 15, String(format: "%.1f of 30 s, ", rest) + (failed.error?.localizedDescription ?? "no error"))
    }

    /// Name, modification date and contents of every file in a folder.
    private static func fingerprint(_ folder: URL) -> String {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return names.map { name in
            let url = folder.appending(path: name)
            let changed = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let hash = (try? Data(contentsOf: url)).map { SHA256.hash(data: $0).description } ?? ""
            return "\(name) \(changed) \(hash)"
        }.joined(separator: "\n")
    }

    /// `--speakers-test --fake-capture --fake-system <wav>`: records the WAV as system audio, once
    /// transcribed after the meeting and once live, with "Tell speakers apart" on (needs the
    /// model downloaded). "Others" must come out as Speaker 1, Speaker 2…; each transcript is
    /// copied next to the report as speakers-<mode>.json for scoring.
    private static func speakersRecordingTest(_ app: AppDelegate, report: URL, _ check: (String, Bool, String) -> Void,
                                              _ wait: (Double, () -> Bool) async -> Bool) async {
        guard let clip = FakeCapture.systemClip, fakeCapture else { return check("speakers: --fake-capture --fake-system <wav> given", false, "") }
        guard Preferences.speakers else { return check("speakers: Tell speakers apart is on in Settings", false, "") }
        let savedMode = UserDefaults.standard.string(forKey: "transcribeMode")
        defer { if let savedMode { Preferences.transcribeMode = savedMode } else { UserDefaults.standard.removeObject(forKey: "transcribeMode") } }
        let clipSeconds = Double((try? FileManager.default.attributesOfItem(atPath: clip.path)[.size] as? Int) ?? 0) / 32_000
        for mode in ["after", "live"] {
            Preferences.transcribeMode = mode
            app.simulateStatusItemClick()
            guard await wait(10, { app.isRecording }), let folder = app.currentFolder else {
                check("speakers \(mode): recording started", false, ""); continue
            }
            try? await Task.sleep(for: .seconds(clipSeconds + 3))  // the clip plays in real time
            app.simulateStatusItemClick()
            _ = await wait(30, { app.recording["state"] as? String == "idle" })
            let started = Date()
            let finished = await wait(900, { TranscriptionRunner.shared.running.isEmpty })
            let log = (try? String(contentsOf: folder.appending(path: "transcribe.log"), encoding: .utf8)) ?? ""
            let data = try? Data(contentsOf: folder.appending(path: "transcript.json"))
            let segments = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["segments"] as? [[String: Any]] ?? []
            let names = Set(segments.compactMap { $0["speaker"] as? String })
            let system = segments.filter { $0["track"] as? String == "system" }
            check("speakers \(mode): transcription finished cleanly", finished && !log.contains("Traceback") && !log.contains("WARNING"),
                  "\(Int(Date().timeIntervalSince(started))) s after stop · " + (log.split(separator: "\n").first { $0.hasPrefix("speakers:") }.map(String.init) ?? "no speakers line"))
            check("speakers \(mode): Others split into Speaker 1, Speaker 2…",
                  !names.contains("Others") && names.filter { $0.hasPrefix("Speaker ") }.count >= 2 && system.allSatisfy { ($0["speaker"] as? String ?? "").hasPrefix("Speaker ") },
                  names.sorted().joined(separator: ", ") + " · \(system.count) system segments")
            if let data { try? data.write(to: report.deletingLastPathComponent().appending(path: "speakers-\(mode).json")) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// 8. Speakers, the way a user meets them: Settings shows the switch and where models run;
    ///    on a meeting page, clicking "Speaker 1", typing a name and pressing Enter renames it
    ///    in the transcript files through the real transcriber.
    private static func speakersTest(_ check: (String, Bool, String) -> Void) async {
        WebWindows.shared.showSettings(tab: "transcription")
        try? await Task.sleep(for: .seconds(2))
        if let (window, web) = WebWindows.shared.window("settings") {
            let savedSpeakers = UserDefaults.standard.object(forKey: "identifySpeakers")  // nil = never set; restore exactly
            let found = (try? await web.callAsyncJavaScript("""
                const radios = [...document.querySelectorAll('[aria-label="Run local models on"] [role=radio]')].map((r) => r.innerText.split('\\n')[0])
                const toggle = document.querySelector('[role=switch][aria-label="Tell speakers apart"]')
                if (!toggle) return 'no speakers switch; processors: ' + radios.join(' | ')
                const before = toggle.getAttribute('aria-checked')
                toggle.click()
                for (let i = 0; i < 20 && toggle.getAttribute('aria-checked') === before; i++) await new Promise((ok) => setTimeout(ok, 100))
                return radios.join(' | ') + ' · switch ' + before + ' → ' + toggle.getAttribute('aria-checked')
                """, arguments: [:], in: nil, contentWorld: .page)) as? String ?? "script failed"
            check("settings: processors listed by name", found.contains("Graphics card (GPU) · \(Preferences.gpuName ?? "-")") && found.contains("Processor (CPU)"), found)
            check("settings: the speakers switch turns the setting on and off", Preferences.speakers != (savedSpeakers as? Bool ?? false), found)
            if let savedSpeakers { UserDefaults.standard.set(savedSpeakers, forKey: "identifySpeakers") }
            else { UserDefaults.standard.removeObject(forKey: "identifySpeakers") }
            window.close()
        } else {
            check("Settings window opened", false, "")
        }

        let folder = Preferences.meetingsRoot.appending(path: "anymeet-selftest-speakers")
        defer { try? FileManager.default.removeItem(at: folder) }
        let segments: [[String: Any]] = [("Speaker 1", 0, "hello"), ("Speaker 2", 3, "hi"), ("Speaker 1", 6, "again")].map {
            ["speaker": $0.0, "start": $0.1, "end": $0.1 + 3, "text": $0.2, "failed": "", "track": "system"]
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? JSONSerialization.data(withJSONObject: ["model": "selftest", "duration": 9.0, "segments": segments])
            .write(to: folder.appending(path: "transcript.json"))
        FileManager.default.createFile(atPath: folder.appending(path: "system.wav").path, contents: Data())
        WebWindows.shared.showMeetings(id: folder.lastPathComponent)
        try? await Task.sleep(for: .seconds(3))
        guard let (window, web) = WebWindows.shared.window("meetings") else { return check("rename: Meetings window opened", false, "") }
        let typed = (try? await web.callAsyncJavaScript("""
            const chip = document.querySelector('[aria-label="Rename Speaker 1"]')
            if (!chip) return 'no Speaker 1 to click'
            chip.click()
            await new Promise((ok) => setTimeout(ok, 200))
            const input = document.getElementById('rename')
            if (!input) return 'no name field opened'
            Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, 'Rahim Uddin')
            input.dispatchEvent(new Event('input', { bubbles: true }))
            input.form.requestSubmit()
            for (let i = 0; i < 50; i++) {
              const names = [...document.querySelectorAll('.speakers .who')].map((b) => b.innerText.trim())
              if (names.includes('Rahim Uddin')) return 'page shows ' + names.join(', ')
              await new Promise((ok) => setTimeout(ok, 200))
            }
            return 'page never showed the new name'
            """, arguments: [:], in: nil, contentWorld: .page)) as? String ?? "script failed"
        check("rename: the page shows the new name", typed.hasPrefix("page shows") && !typed.contains("Speaker 1"), typed)
        let saved = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "transcript.json")))) as? [String: Any]
        let names = (saved?["segments"] as? [[String: Any]] ?? []).map { $0["speaker"] as? String ?? "" }
        let markdown = (try? String(contentsOf: folder.appending(path: "transcript.md"), encoding: .utf8)) ?? ""
        check("rename: every segment of that speaker renamed in transcript.json", names == ["Rahim Uddin", "Speaker 2", "Rahim Uddin"], names.joined(separator: ", "))
        check("rename: transcript.md rewritten", markdown.contains("**[00:00:06] Rahim Uddin:** again"), String(markdown.prefix(160)))
        window.close()
    }

    /// `--cloud-test <meeting folder>`: needs cloud backup set up. Copies the meeting under a
    /// throwaway name, then on its page: Back up, Free up, Download recordings (byte-for-byte the
    /// same), Delete here and in the cloud; and Settings → Test the connection. Saves a screenshot
    /// of each step next to the report.
    private static func cloudTest(copying source: URL, shots: URL, _ check: (String, Bool, String) -> Void,
                                  _ wait: (Double, () -> Bool) async -> Bool) async {
        guard Preferences.cloudReady else { return check("cloud: set up in Settings", false, "no server address or token") }
        let id = "2000-01-01_0000_2"  // a second recording in one minute: its _2 must survive the round trip
        let folder = Preferences.meetingsRoot.appending(path: id)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: source.path)) ?? [])
            .filter { $0.hasPrefix("display-") || $0.hasSuffix(".m4a") || $0.hasPrefix("transcript.") }
        for name in names { try? FileManager.default.copyItem(at: source.appending(path: name), to: folder.appending(path: name)) }
        let recordings = names.filter { !$0.hasPrefix("transcript.") }
        check("cloud: test meeting made", !recordings.isEmpty, names.joined(separator: ", "))

        WebWindows.shared.showMeetings(id: id)
        try? await Task.sleep(for: .seconds(3))
        guard let (_, web) = WebWindows.shared.window("meetings") else { return check("cloud: Meetings window", false, "") }
        func text(_ selector: String) async -> String {
            (try? await web.evaluateJavaScript("document.querySelector(\(String(reflecting: selector)))?.innerText ?? ''")) as? String ?? ""
        }
        func click(_ label: String, in scope: String = "document") async -> Bool {
            let js = "(() => { const b = [...\(scope).querySelectorAll('button')].find((b) => b.innerText.trim().startsWith(\(String(reflecting: label))) && !b.disabled); b?.click(); return !!b })()"
            return (try? await web.evaluateJavaScript(js)) as? Bool ?? false
        }
        func until(_ seconds: Double, _ selector: String, contains words: String) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if await text(selector).contains(words) { return true }
                try? await Task.sleep(for: .milliseconds(500))
            }
            return false
        }
        func shot(_ name: String) async { await WebWindows.shared.snapshot("meetings", to: shots.appending(path: "cloud-\(name).png").path) }

        check("cloud: header says not backed up", await until(10, ".detail-head", contains: "Not backed up"), await text(".detail-head .meta"))
        check("cloud: Back up clicked", await click("Back up"), "")
        let progress = await until(60, ".banner.run", contains: "Backing up to the cloud")
        await shot("1-backing-up")
        check("cloud: progress banner while backing up", progress, await text(".banner.run"))
        check("cloud: header says backed up and safe to remove", await until(20 * 60, ".detail-head", contains: "safe to remove"), await text(".detail-head .meta"))
        await shot("2-backed-up")

        check("cloud: Free up clicked", await click("Free up"), "")
        let freed = await wait(120) { recordings.allSatisfy { !FileManager.default.fileExists(atPath: folder.appending(path: $0).path) } }
        check("cloud: recordings deleted from this computer", freed, recordings.joined(separator: ", "))
        check("cloud: Download recordings offered", await until(10, ".detail-head", contains: "Download recordings"), await text(".detail-head .actions"))
        check("cloud: files listed as only in the cloud", await until(10, ".files", contains: "ONLY IN THE CLOUD"), await text(".files"))  // the heading is styled uppercase
        let segments = (try? await web.evaluateJavaScript("document.querySelectorAll('.segment').length")) as? Int ?? 0
        check("cloud: transcript still shown", segments > 0 || !names.contains("transcript.json"), "\(segments) segments")
        await shot("3-freed")

        check("cloud: Download recordings clicked", await click("Download recordings"), "")
        let back = await wait(20 * 60) { recordings.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) } }
        let same = recordings.allSatisfy { FileManager.default.contentsEqual(atPath: folder.appending(path: $0).path, andPath: source.appending(path: $0).path) }
        check("cloud: recordings downloaded, byte for byte the same", back && same, recordings.joined(separator: ", "))
        check("cloud: header says backed up again", await until(30, ".detail-head", contains: "safe to remove"), await text(".detail-head .meta"))
        await shot("4-downloaded")

        WebWindows.shared.showSettings(tab: "cloud")
        try? await Task.sleep(for: .seconds(2))
        if let (_, settings) = WebWindows.shared.window("settings") {
            _ = try? await settings.evaluateJavaScript("[...document.querySelectorAll('button.link')].find((b) => b.innerText.includes('Test the connection'))?.click(); 1")
            var note = ""
            for _ in 0..<60 where !note.contains("Connected") {
                try? await Task.sleep(for: .milliseconds(500))
                note = (try? await settings.evaluateJavaScript("document.querySelector('.note')?.innerText ?? ''")) as? String ?? ""
            }
            check("cloud: Settings → Test the connection", note.contains("Connected ·"), note)
            let table = (try? await settings.evaluateJavaScript("document.querySelector('.cloud-table')?.innerText ?? ''")) as? String ?? ""
            check("cloud: Settings lists it in the cloud, also here", table.contains("1 Jan 2000") && table.contains("Here and in the cloud"), table)
            await WebWindows.shared.snapshot("settings", to: shots.appending(path: "cloud-5-settings.png").path)
        }

        WebWindows.shared.showMeetings(id: id)
        try? await Task.sleep(for: .seconds(2))
        check("cloud: Delete clicked", await click("Delete"), "")
        let asks = await text(".confirm")
        check("cloud: delete asks about here and the cloud", asks.contains("here and in the cloud"), asks)
        check("cloud: delete confirmed", await click("Delete", in: "document.querySelector('.confirm')"), "")
        check("cloud: meeting folder gone", await wait(60) { !FileManager.default.fileExists(atPath: folder.path) }, folder.path)
        let listed = (try? await TranscriptionRunner.output(["anymeet", "check"])).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let left = (try? await TranscriptionRunner.output(["anymeet", "sync", Preferences.meetingsRoot.path])) != nil
            && !FileManager.default.fileExists(atPath: folder.path)
        check("cloud: deleted in the cloud too (no folder comes back on sync)", left, "\(listed ?? [:])")
        // Out of the Trash as well: the downloaded copies are real bytes, unlike the clones.
        let trash = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".Trash")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? [] where name.hasPrefix(id) {
            try? FileManager.default.removeItem(at: trash.appending(path: name))
        }
    }

    private static func finish(_ checks: [[String: Any]], _ report: URL) -> Never {
        let failed = checks.filter { $0["ok"] as? Bool != true }.count
        let skipped = checks.filter { $0["skipped"] as? Bool == true }.count
        let summary: [String: Any] = ["passed": checks.count - failed - skipped, "failed": failed, "skipped": skipped,
                                      "fakeCapture": fakeCapture, "checks": checks]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted]) { try? data.write(to: report) }
        print("\(checks.count - failed - skipped) passed, \(failed) failed, \(skipped) skipped")
        exit(failed == 0 ? 0 : 1)
    }

    /// Settings → Transcription: the card of a model that isn't downloaded says so; clicking it
    /// shows progress that goes up to the end, and the transcriber then finds every file.
    private static func downloadTest(_ id: String, _ check: (String, Bool, String) -> Void) async {
        let savedTranscriber = UserDefaults.standard.string(forKey: "transcriber")
        defer {
            if let savedTranscriber { UserDefaults.standard.set(savedTranscriber, forKey: "transcriber") }
            else { UserDefaults.standard.removeObject(forKey: "transcriber") }
        }
        let name = Preferences.transcribers.first { $0["id"] as? String == id }?["name"] as? String ?? id
        WebWindows.shared.showSettings(tab: "transcription")
        try? await Task.sleep(for: .seconds(4))  // the page asks the transcriber which models are downloaded
        guard let (_, web) = WebWindows.shared.window("settings") else { return check("Settings window opened", false, "") }
        let card = "[...document.querySelectorAll('.card')].find((c) => c.innerText.includes(\(String(reflecting: name))))"
        func status() async -> String {
            (try? await web.evaluateJavaScript("(\(card)?.querySelector('.download')?.innerText ?? '').trim()")) as? String ?? ""
        }
        let before = await status()
        check("download: card says the model isn't downloaded", before.contains("Not downloaded"), before)
        _ = try? await web.evaluateJavaScript("\(card).click()")

        var seen: [String] = []
        var percents: [Int] = []
        let started = Date()
        while Date().timeIntervalSince(started) < 30 * 60 {
            let text = await status()
            if text != seen.last { seen.append(text) }
            if let match = text.firstMatch(of: #/Downloading (\d+)%/#), let pct = Int(match.1) { percents.append(pct) }
            if text.contains("Downloaded") || text.contains("failed") { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let steps = Set(percents).count
        check("download: progress shown and only goes up", steps >= 5 && percents == percents.sorted() && (percents.last ?? 0) >= 90,
              "\(steps) different percentages, last \(percents.last ?? -1)%, \(Int(Date().timeIntervalSince(started))) s")
        check("download: card ends with 'Downloaded'", seen.last?.contains("Downloaded") == true, seen.suffix(3).joined(separator: " → "))
        let models = (try? await ModelDownloads.shared.list(refresh: true)) ?? []
        let found = models.first { $0["id"] as? String == id }?["downloaded"] as? Bool == true
        check("download: the transcriber finds every file", found, "\(models.map { "\($0["id"] ?? ""): \($0["downloaded"] ?? "")" })")
    }
}
