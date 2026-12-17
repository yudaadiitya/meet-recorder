import AVFoundation
import RecorderCore

/// One track's file. The file format is fixed at the first start; later buffers (after a device switch: other
/// sample rate or channel count) are converted to it, and the time the device was gone is written as silence.
/// Called from audio threads; the watchdog reads `status` from the main thread.
final class TrackWriter {
    private let file: AVAudioFile
    private let format: AVAudioFormat            // the file's processing format (float32, non-interleaved)
    private var clock: TrackClock
    private var health: TrackHealth
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    /// Live captions listen here (called on the audio thread, after the buffer is written).
    private var sink: ((AVAudioPCMBuffer) -> Void)?

    func setSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) {
        lock.lock()
        self.sink = sink
        lock.unlock()
    }

    init(url: URL, firstFormat: AVAudioFormat, now: TimeInterval = Date().timeIntervalSince1970) throws {
        file = try AVAudioFile(forWriting: url, settings: pcmFileSettings(firstFormat), commonFormat: .pcmFormatFloat32,
                               interleaved: false)
        format = file.processingFormat
        clock = TrackClock(sampleRate: format.sampleRate, startedAt: now)
        health = TrackHealth(startedAt: now)
    }

    func write(_ buffer: AVAudioPCMBuffer, now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        defer { lock.unlock() }
        health.received(at: now, peak: Self.peak(buffer))
        padSilence(now: now - Double(buffer.frameLength) / buffer.format.sampleRate)
        if buffer.format == format {
            append(buffer)
        } else if let converted = convert(buffer) {
            append(converted)
        }
        sink?(buffer)
    }

    /// The device was replaced: start the silence/stall timers over.
    func restarted(now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        health.reset(at: now)
        converter = nil
        lock.unlock()
    }

    func status(now: TimeInterval = Date().timeIntervalSince1970) -> TrackHealth.Status {
        lock.lock()
        defer { lock.unlock() }
        return health.status(now: now)
    }

    func heardSound(since time: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return health.heardSound(since: time)
    }

    /// Pad to the end so both tracks have the length of the recording, then close.
    func finish(now: TimeInterval = Date().timeIntervalSince1970) {
        lock.lock()
        padSilence(now: now)
        file.close()
        lock.unlock()
    }

    // MARK: - private (lock held)

    private func append(_ buffer: AVAudioPCMBuffer) {
        do {
            try file.write(from: buffer)
            clock.wrote(frames: Int64(buffer.frameLength))
        } catch {}
    }

    private func padSilence(now: TimeInterval) {
        var missing = clock.silenceToPad(now: now)
        while missing > 0 {
            let frames = AVAudioFrameCount(min(missing, Int64(format.sampleRate)))
            guard let zeros = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            zeros.frameLength = frames          // new buffers are zero-filled
            append(zeros)
            missing -= Int64(frames)
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }

    static func peak(_ buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        var peak: Float = 0
        if let channels = buffer.floatChannelData {
            let stride = buffer.stride
            let count = buffer.format.isInterleaved ? 1 : Int(buffer.format.channelCount)
            let samples = buffer.format.isInterleaved ? frames * Int(buffer.format.channelCount) : frames
            for c in 0..<count {
                let data = channels[c]
                var i = 0
                while i < samples { peak = max(peak, abs(data[i])); i += buffer.format.isInterleaved ? 1 : stride }
            }
        } else if let channels = buffer.int16ChannelData {
            for i in 0..<frames { peak = max(peak, abs(Float(channels[0][i]) / 32768)) }
        }
        return peak
    }
}
