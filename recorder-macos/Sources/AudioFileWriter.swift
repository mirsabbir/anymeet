import AVFoundation

/// Writes one audio source (system or microphone) to an AAC .m4a file.
///
/// ScreenCaptureKit sends audio all the time, also during silence, and drops it when its callback
/// is slow or its buffers are held on to. So `append` only copies the audio, and a queue of its own
/// writes it. The file is created on the first buffer, because only then is the source's native
/// format known. It stays on the recording's clock: another microphone's format is converted, and
/// time without audio, also before the first buffer, is filled with silence.
final class AudioFileWriter {
    /// Seconds without audio, while recording or missing from the file after Stop, that are a problem.
    static let patience = 5.0

    let url: URL
    private let name: String
    private let live: LiveWav?
    private let queue = DispatchQueue(label: "recorder.writer")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var format: AVAudioFormat?  // the file's, from the first buffer
    private var converter: AVAudioConverter?
    private var start: CMTime?  // the recording's, or else the first buffer's
    private var frames = 0  // written so far
    private var filled = 0  // of those, silence for time without audio
    private var finished = false
    private let lock = NSLock()
    private var failure: Error?  // under lock
    private var lastArrived, lastWritten: SuspendingClock.Instant?  // under lock

    /// `live`: also append the audio to this growing WAV for live transcription.
    /// `start`: when the recording starts, on the clock of the buffers.
    init(url: URL, live: URL? = nil, start: CMTime? = nil) {
        self.url = url
        self.start = start
        self.live = live.map(LiveWav.init)
        name = url.lastPathComponent.hasPrefix("mic") ? "microphone" : "system audio"
    }

    var error: Error? { lock.withLock { failure } }

    /// Seconds since audio last arrived, or since the recording's start when none has yet.
    func quiet(since start: SuspendingClock.Instant) -> Double {
        max(lock.withLock { lastArrived } ?? start, start).duration(to: .now).seconds
    }

    /// Why this source isn't being recorded right now, or nil. Any thread.
    func problem(since start: SuspendingClock.Instant) -> String? {
        if let error { return "the \(name) is not being recorded (\(error.localizedDescription))" }
        if quiet(since: start) > Self.patience { return "the \(name) is not being recorded (no audio arrives)" }
        // The disk hangs: the audio waits in memory and is still written if the disk comes back.
        let waiting = max(lock.withLock { lastWritten } ?? start, start).duration(to: .now).seconds
        return waiting > Self.patience * 2 ? "the \(name) can't be written to the disk" : nil
    }

    /// Takes the next buffer; they must come in order.
    func append(_ buffer: CMSampleBuffer) {
        guard let audio = AVAudioPCMBuffer(copying: buffer) else { return }
        lock.withLock { lastArrived = .now }
        let time = buffer.presentationTimeStamp
        queue.async { self.write(audio, at: time) }
    }

    private func write(_ audio: AVAudioPCMBuffer, at time: CMTime) {
        guard error == nil, !finished else { return }
        if writer == nil { open(audio.format, at: start ?? time) }
        guard let format, let start, let audio = converted(audio, to: format) else { return }
        let missing = Int((time - start).seconds * format.sampleRate) - frames
        if missing > (frames == 0 ? 0 : Int(format.sampleRate / 2)) {
            for from in stride(from: 0, to: missing, by: Int(format.sampleRate)) where error == nil {
                put(.silence(format, frames: min(missing - from, Int(format.sampleRate))))
            }
            filled += missing
        }
        put(audio)
        lock.withLock { lastWritten = .now }
    }

    private func open(_ format: AVAudioFormat, at time: CMTime) {
        do {
            let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
            writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)  // a crash or a full disk costs seconds, not the whole file
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: min(format.sampleRate, 48_000),  // AAC's limit: AVAssetWriter ends the app above it
                AVNumberOfChannelsKey: min(Int(format.channelCount), 2),
            ], sourceFormatHint: format.formatDescription)
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            writer.startSession(atSourceTime: time)
            (self.writer, self.input, self.format, start) = (writer, input, format, time)
        } catch {
            fail(error)
        }
    }

    private func converted(_ audio: AVAudioPCMBuffer, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if audio.format == format { return audio }
        if converter?.inputFormat != audio.format {
            converter = AVAudioConverter(from: audio.format, to: format)
            converter?.downmix = true  // the voice can be on any channel
        }
        let room = AVAudioFrameCount(Double(audio.frameLength) * format.sampleRate / audio.format.sampleRate) + 1_024
        guard let converter, let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        var given = false
        converter.convert(to: result, error: nil) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : audio
        }
        return result
    }

    /// Adds audio to the end of the file. The writer is busy for a moment after a burst: waiting
    /// for it keeps audio that would otherwise be lost.
    private func put(_ audio: AVAudioPCMBuffer) {
        guard let writer, let input, let format, let start, audio.frameLength > 0 else { return }
        let end = start + CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(format.sampleRate))
        let limit = SuspendingClock.now + .seconds(300)
        while !input.isReadyForMoreMediaData && writer.status == .writing && .now < limit { usleep(2_000) }
        guard input.isReadyForMoreMediaData, let buffer = audio.sampleBuffer(at: end), input.append(buffer) else {
            return fail(writer.error ?? CocoaError(.fileWriteUnknown))
        }
        frames += Int(audio.frameLength)
        live?.append(audio)
    }

    private func fail(_ error: Error) { lock.withLock { failure = error } }

    /// Closes the file. Returns what a recording of `length` seconds misses in it, or nil.
    @discardableResult
    func finish(length: Double = 0) async -> String? {
        await withCheckedContinuation { done in  // after the audio still waiting to be written
            queue.async {
                self.finished = true
                done.resume()
            }
        }
        live?.close()
        if let writer, writer.status == .writing {
            input?.markAsFinished()
            await writer.finishWriting()
        }
        if let error = writer?.error { fail(error) }
        var saved = 0.0
        if writer != nil, let format { saved = max(0, await Self.seconds(of: url) - Double(filled) / format.sampleRate) }
        let short = length - saved > min(Self.patience, length / 2)
        guard short || error != nil else { return nil }
        let what = short ? ["only \(AppDelegate.clock(saved)) of \(AppDelegate.clock(length)) was recorded"] : []
        return "\(name): " + (what + [error?.localizedDescription].compactMap { $0 }).joined(separator: ", ")
    }

    /// Playable seconds in a file; 0 when it can't be read.
    static func seconds(of url: URL) async -> Double {
        (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
    }

    /// Self-test: audio with another number of channels makes AVAssetWriter fail for good, as a full disk does.
    func breakForTest() { queue.async(execute: breakWriter) }
    private func breakWriter() {
        guard let input, let channels = input.sourceFormatHint?.audioStreamBasicDescription?.mChannelsPerFrame else { return }
        while !input.isReadyForMoreMediaData && writer?.status == .writing { usleep(2_000) }
        let other = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels == 1 ? 2 : 1)!
        if let buffer = AVAudioPCMBuffer.silence(other, frames: 4_800).sampleBuffer(at: CMClockGetHostTimeClock().time) { input.append(buffer) }
    }
}

extension AVAudioPCMBuffer {
    /// A copy of a sample buffer's audio, which doesn't hold on to the buffer. More than two channels
    /// (a studio interface; the voice can be on any of them) are added up to one: AVAudioFormat needs
    /// a layout for them, which such devices don't give.
    convenience init?(copying buffer: CMSampleBuffer) {
        guard buffer.isValid, let description = buffer.formatDescription, let source = description.audioStreamBasicDescription else { return nil }
        let frames = buffer.numSamples, many = source.mChannelsPerFrame > 2
        let format = many ? AVAudioFormat(standardFormatWithSampleRate: source.mSampleRate, channels: 1)! : AVAudioFormat(cmAudioFormatDescription: description)
        self.init(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        frameLength = AVAudioFrameCount(frames)
        guard many else {
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(frames), into: mutableAudioBufferList) == noErr else { return nil }
            return
        }
        guard source.mFormatFlags & kAudioFormatFlagIsFloat != 0, source.mBitsPerChannel == 32, let sum = floatChannelData?[0] else { return nil }
        memset(sum, 0, frames * 4)
        try? buffer.withAudioBufferList { list, _ in
            for part in list {
                let channels = Int(part.mNumberChannels)
                guard let samples = part.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<frames * channels { sum[i / channels] += samples[i] }
            }
        }
    }

    static func silence(_ format: AVAudioFormat, frames: Int) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for part in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) { memset(part.mData, 0, Int(part.mDataByteSize)) }
        return buffer
    }

    /// This audio in the form ScreenCaptureKit delivers it, starting at `time`.
    func sampleBuffer(at time: CMTime) -> CMSampleBuffer? {
        var result: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(format.sampleRate)), presentationTimeStamp: time, decodeTimeStamp: .invalid)
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: CMItemCount(frameLength), sampleTimingEntryCount: 1,
                             sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &result)
        guard let result, CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                         flags: 0, bufferList: audioBufferList) == noErr else { return nil }
        return result
    }
}

extension Duration {
    var seconds: Double { self / .seconds(1) }
}

/// A WAV that grows while recording: the first channel as 32-bit float at the
/// source's rate. The live transcriber reads it as it grows (transcriber/live.py);
/// the header's sizes are filled in on close.
final class LiveWav {
    private let url: URL
    private var handle: FileHandle?
    private var rate: UInt32 = 0
    private var bytes: UInt32 = 0

    init(url: URL) { self.url = url }

    func append(_ pcm: AVAudioPCMBuffer) {
        if handle == nil { open(rate: UInt32(pcm.format.sampleRate)) }
        let frames = Int(pcm.frameLength), stride = pcm.stride
        var samples = [Float](repeating: 0, count: frames)
        if let floats = pcm.floatChannelData?[0] {
            for i in 0..<frames { samples[i] = floats[i * stride] }
        } else if let ints = pcm.int16ChannelData?[0] {
            for i in 0..<frames { samples[i] = Float(ints[i * stride]) / 32768 }
        } else if let ints = pcm.int32ChannelData?[0] {
            for i in 0..<frames { samples[i] = Float(ints[i * stride]) / 2_147_483_648 }
        }
        // write(contentsOf:) and not write(): that one ends the app when the disk is full.
        samples.withUnsafeBytes { try? handle?.write(contentsOf: Data($0)) }
        bytes &+= UInt32(frames * 4)
    }

    private func open(rate: UInt32) {
        self.rate = rate
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Self.header(rate: rate, dataBytes: 0))
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
    }

    func close() {
        guard let handle else { return }
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: Self.header(rate: rate, dataBytes: bytes))
        try? handle.close()
        self.handle = nil
    }

    /// 44-byte header for mono IEEE float.
    private static func header(rate: UInt32, dataBytes: UInt32) -> Data {
        var d = Data()
        func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func put16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); put(36 &+ dataBytes); d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); put(16); put16(3); put16(1); put(rate); put(rate * 4); put16(4); put16(32)
        d.append(contentsOf: Array("data".utf8)); put(dataBytes)
        return d
    }
}
