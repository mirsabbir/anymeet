import AVFoundation
import ScreenCaptureKit

/// Records every display to its own display-N.mp4, system audio to system.m4a
/// and the default microphone to mic.m4a, all in one meeting folder.
///
/// Video uses SCRecordingOutput (hardware encoding, written by the system).
/// Audio comes from one extra stream that delivers raw buffers, so system and
/// microphone land in separate files: the transcriber labels mic as "আমি".
///
/// That stream records from the microphone that is the default at the start. It stays with it when
/// another one is connected, and ends without an error when it goes away.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, SCRecordingOutputDelegate {
    var onStreamError: ((Error) -> Void)?

    private var streams: [SCStream] = []
    private var system: AudioFileWriter?
    private var mic: AudioFileWriter?
    private let audioQueue = DispatchQueue(label: "recorder.audio")
    private var videoDone = DispatchGroup()
    private let lock = NSLock()  // recording-output callbacks arrive on arbitrary threads
    private var videoFinished = Set<ObjectIdentifier>()
    private var videoErrors: [Error] = []
    private var recordingOutputs: [(SCStream, SCRecordingOutput)] = []
    private var started = SuspendingClock.now
    private var microphone: String?  // the one asked for; nil is macOS's default
    private var lastRescue: SuspendingClock.Instant?
    private var stopping = false  // under lock: outputs finishing now were asked to

    /// Records into `folder`, which is new and empty.
    /// `live`: also write live/mic.wav and live/system.wav as they record, for live transcription.
    func start(in folder: URL, live: Bool) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let firstDisplay = content.displays.first else { throw RecorderError.noDisplay }
        videoDone = DispatchGroup()

        for (n, display) in content.displays.enumerated() {
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []),
                                  configuration: Self.videoConfig(for: display), delegate: self)
            let rc = SCRecordingOutputConfiguration()
            rc.outputURL = folder.appending(path: "display-\(n + 1).mp4")
            rc.outputFileType = .mp4
            if rc.availableVideoCodecTypes.contains(.hevc) { rc.videoCodecType = .hevc }
            let output = SCRecordingOutput(configuration: rc, delegate: self)
            try stream.addRecordingOutput(output)
            recordingOutputs.append((stream, output))
            videoDone.enter()
            streams.append(stream)
        }

        do {
            for stream in streams { try await stream.startCapture() }
            // The audio files start here, also when a slow headset sends its first audio later.
            let now = CMClockGetHostTimeClock().time, liveFolder = folder.appending(path: "live")
            system = AudioFileWriter(url: folder.appending(path: "system.m4a"), live: live ? liveFolder.appending(path: "system.wav") : nil, start: now)
            mic = AudioFileWriter(url: folder.appending(path: "mic.m4a"), live: live ? liveFolder.appending(path: "mic.wav") : nil, start: now)
            let audioStream = SCStream(filter: SCContentFilter(display: firstDisplay, excludingWindows: []),
                                       configuration: Self.audioConfig(), delegate: self)
            try audioStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            try audioStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
            streams.append(audioStream)
            try await audioStream.startCapture()
            started = .now
        } catch {
            _ = await stop()
            throw error
        }
    }

    /// Called every second while recording: what isn't being recorded right now. When the microphone
    /// is gone (a headset ran out), goes on with the one that is the default now.
    func problems() -> [String] {
        if let mic, mic.error == nil, mic.quiet(since: started) > 2, lastRescue.map({ $0.duration(to: .now) > .seconds(5) }) ?? true {
            lastRescue = .now
            // macOS starts the microphone again only when this changes: by name once, "the default" the next time.
            useMicrophone(microphone == nil ? AVCaptureDevice.default(for: .audio)?.uniqueID : nil)
        }
        return [mic, system].compactMap { $0?.problem(since: started) }
    }

    /// Stops everything and returns problems worth showing (empty when all files are good).
    func stop() async -> [String] {
        let length = started.duration(to: .now).seconds
        lock.withLock { stopping = true }
        for stream in streams { try? await stream.stopCapture() }
        let hadVideo = !recordingOutputs.isEmpty
        streams = []
        // Recording outputs finish asynchronously after the stream stops.
        if hadVideo, await waitForVideo(seconds: 15) == .timedOut { videoErrors.append(RecorderError.videoTimeout) }

        var problems = lock.withLock { videoErrors.map { "video: \($0.localizedDescription)" } }
        // Let buffers already queued reach the writers before closing the files.
        await withCheckedContinuation { done in audioQueue.async { done.resume() } }
        for writer in [mic, system] {
            if let problem = await writer?.finish(length: length) { problems.append(problem) }
        }
        (system, mic, microphone, lastRescue) = (nil, nil, nil, nil)
        // Let go of the outputs, so nothing of this recording (such as the system's ⏹) outlives it.
        for (stream, output) in recordingOutputs { try? stream.removeRecordingOutput(output) }
        recordingOutputs = []
        lock.withLock { (videoErrors, videoFinished, stopping) = ([], [], false) }
        return problems
    }

    private func waitForVideo(seconds: Double) async -> DispatchTimeoutResult {
        await withCheckedContinuation { done in
            DispatchQueue.global().async { done.resume(returning: self.videoDone.wait(timeout: .now() + seconds)) }
        }
    }

    private static func videoConfig(for display: SCDisplay) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        let mode = CGDisplayCopyDisplayMode(display.displayID)
        config.width = mode?.pixelWidth ?? display.width  // full pixels keep small text readable
        config.height = mode?.pixelHeight ?? display.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        config.showsCursor = true
        return config
    }

    private static func audioConfig() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.captureMicrophone = true  // default input device
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // This stream exists only for audio; keep its video as cheap as possible.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        return config
    }

    // MARK: ScreenCaptureKit callbacks

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .audio: system?.append(buffer)
        case .microphone: mic?.append(buffer)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }

    /// Self-test: stops the first display's stream without telling its delegate, the way
    /// the system's ⏹ in the menu bar does.
    func simulateMenuBarStop() async {
        try? await streams.first?.stopCapture()
    }

    /// Self-test: stops the first display's stream and reports it the way macOS does when
    /// the user clicks Stop on the system's screen-recording indicator.
    func simulateSystemStop() async {
        guard let first = streams.first else { return }
        try? await first.stopCapture()
        stream(first, didStopWithError: SCStreamError(.userStopped))
    }

    /// Records from this input device from now on; nil is the default one.
    func useMicrophone(_ id: String?) {
        microphone = id
        let config = Self.audioConfig()
        config.microphoneCaptureDeviceID = id
        streams.last?.updateConfiguration(config) { _ in }  // the audio stream
    }

    /// Self-test: the microphone's file can't be written any more.
    func breakMicrophoneFile() { audioQueue.async { self.mic?.breakForTest() } }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        markVideoDone(recordingOutput, error: nil)
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        markVideoDone(recordingOutput, error: error)
    }

    /// A failed output may also report finishing; leave the group only once per output.
    ///
    /// macOS puts a ⏹ in the menu bar for every recording output. Clicking it stops that
    /// display's stream without calling the stream delegate, so an output that finishes
    /// while AnyMeet isn't stopping is the only sign: treat it as Stop for the whole recording.
    private func markVideoDone(_ output: SCRecordingOutput, error: Error?) {
        let (first, unasked) = lock.withLock {
            if let error { videoErrors.append(error) }
            return (videoFinished.insert(ObjectIdentifier(output)).inserted, !stopping)
        }
        guard first else { return }
        videoDone.leave()
        if unasked { onStreamError?(error ?? RecorderError.stoppedFromMenuBar) }
    }
}

enum RecorderError: LocalizedError {
    case noDisplay, videoTimeout, stoppedFromMenuBar

    var errorDescription: String? {
        switch self {
        case .noDisplay: "no display found to record"
        case .videoTimeout: "a display recording did not finish within 15 seconds"
        case .stoppedFromMenuBar: "the recording was stopped from the menu bar"
        }
    }
}
