import AVFoundation
import RecorderCore

/// Records the default input device into a PCM .caf file. When the input changes under it (Bluetooth headset
/// switching to call mode, a headset plugged in or removed) AVAudioEngine stops; the recorder rebuilds the engine
/// on the new device and keeps writing the same file (see `TrackWriter`).
public final class MicRecorder {
    private var engine: AVAudioEngine?
    private var writer: TrackWriter?
    private var observer: NSObjectProtocol?
    private let voiceProcessing: Bool
    var onRestart: ((String) -> Void)?

    public init(voiceProcessing: Bool) {
        self.voiceProcessing = voiceProcessing
    }

    public func start(writingTo url: URL) throws {
        let engine = try makeEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        writer = try TrackWriter(url: url, firstFormat: format)
        try run(engine)
    }

    /// Rebuild on the current default input; the gap is filled with silence on the next buffer.
    public func restart(reason: String) {
        guard writer != nil else { return }
        teardown()
        writer?.restarted()
        do {
            try run(try makeEngine())
            if !reason.isEmpty { onRestart?(reason) }
        } catch {
            onRestart?(L("\(reason) — mikrofon belum tersedia (\(error.localizedDescription)), dicoba lagi"))
        }
    }

    var status: TrackHealth.Status { writer?.status() ?? .ok }
    func setSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) { writer?.setSink(sink) }
    func heardSound(since time: TimeInterval) -> Bool { writer?.heardSound(since: time) ?? false }

    public func stop() {
        teardown()
        writer?.finish()
        writer = nil
    }

    private func makeEngine() throws -> AVAudioEngine {
        let engine = AVAudioEngine()
        if voiceProcessing { try engine.inputNode.setVoiceProcessingEnabled(true) }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw CoreAudioError(status: -1, operation: L("mikrofon tidak tersedia"))
        }
        return engine
    }

    private func run(_ engine: AVAudioEngine) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let writer = self.writer
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in writer?.write(buffer) }
        engine.prepare()
        try engine.start()
        self.engine = engine
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: .main) { [weak self] _ in
            self?.restart(reason: L("Perangkat mikrofon berubah — rekaman disambung ulang"))
        }
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }
}
