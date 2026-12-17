import AVFoundation
import Foundation
import RecorderCore

/// Live captions while recording: a `whisper-server` keeps the speech model loaded; each track is cut into phrases
/// (`LiveChunker`) and every phrase is sent to the server. Lines arrive on the main queue, in order per request.
public final class LiveTranscriber: @unchecked Sendable {
    public struct Line: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public let speaker: String
        public let text: String
        public let at: Double
    }

    public enum State: Equatable, Sendable { case starting, listening, failed(String) }

    public var onLine: ((Line) -> Void)?
    public var onState: ((State) -> Void)?

    private let server: URL
    private let model: URL
    private let language: String
    private var process: Process?
    private var port = 0
    private let started = Date()
    private let audioQueue = DispatchQueue(label: "meetrec.live.audio")
    private let requestQueue = DispatchQueue(label: "meetrec.live.requests")
    private var chunkers: [String: LiveChunker] = [:]
    private var converters: [String: (AVAudioFormat, AVAudioConverter)] = [:]
    private let convertLock = NSLock()   // mic and meeting audio arrive on different threads
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var pending = 0
    private var recentPeserta: [String] = []
    private var pesertaActivity = ActivityTimeline()
    private var ready = false
    /// Diagnostics: chunks cut, sent, answered, dropped (echo / backlog / empty).
    public private(set) var stats: [String: Int] = [:]
    private func count(_ key: String) { stats[key, default: 0] += 1 }

    public init(server: URL, model: URL, language: String = "id") {
        self.server = server
        self.model = model
        self.language = language
    }

    /// Starts the server and waits (off the main thread) until it answers.
    public func start() {
        onState?(.starting)
        guard FileManager.default.isExecutableFile(atPath: server.path) else {
            return report(.failed(L("whisper-server tidak ditemukan (\(server.path)) — pasang whisper-cpp")))
        }
        guard FileManager.default.fileExists(atPath: model.path) else {
            return report(.failed(L("Model Whisper belum diunduh — buka Pengaturan › Persiapan")))
        }
        port = Self.freePort()
        let process = Process()
        process.executableURL = server
        process.arguments = ["-m", model.path, "--host", "127.0.0.1", "--port", String(port), "-l", language, "-nt"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return report(.failed(L("Server teks live gagal: \(error.localizedDescription)"))) }
        self.process = process
        requestQueue.async { [weak self] in
            guard let self else { return }
            for _ in 0..<120 {                                    // up to 30 s for the model to load
                if self.process == nil { return }
                if self.ping() {
                    self.ready = true
                    return self.report(.listening)
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            self.report(.failed(L("Server teks live tidak menjawab")))
        }
    }

    /// Called on the audio thread for every recorded buffer.
    public func feed(speaker: String, _ buffer: AVAudioPCMBuffer) {
        guard ready, let samples = convert(speaker, buffer) else { return }
        let at = Date().timeIntervalSince(started) - Double(samples.count) / 16_000
        audioQueue.async { [weak self] in
            guard let self else { return }
            if speaker == "Peserta" {
                self.pesertaActivity.add(samples, at: at)
                self.pesertaActivity.forget(before: at - 120)
            }
            var chunker = self.chunkers[speaker] ?? LiveChunker()
            let chunks = chunker.feed(samples, at: at)
            self.chunkers[speaker] = chunker
            for chunk in chunks {
                self.count("chunk.\(speaker)")
                // The mic phrase falls mostly inside participant speech: it is the speaker bleeding in.
                let end = chunk.start + Double(chunk.samples.count) / 16_000
                if speaker == "Saya", self.pesertaActivity.activeFraction(from: chunk.start, to: end) >= 0.5 {
                    self.count("echo.acoustic")
                    continue
                }
                self.send(chunk, speaker: speaker)
            }
        }
    }

    public func stop() {
        ready = false
        process?.terminate()
        process = nil
    }

    deinit { process?.terminate() }

    // MARK: - private

    private func report(_ state: State) {
        DispatchQueue.main.async { [weak self] in self?.onState?(state) }
    }

    private func convert(_ speaker: String, _ buffer: AVAudioPCMBuffer) -> [Float]? {
        convertLock.lock()
        defer { convertLock.unlock() }
        if converters[speaker]?.0 != buffer.format {
            guard let converter = AVAudioConverter(from: buffer.format, to: target) else { return nil }
            converters[speaker] = (buffer.format, converter)
        }
        guard let converter = converters[speaker]?.1 else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData else { return nil }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    private func send(_ chunk: LiveChunk, speaker: String) {
        // Stay live: if the server falls behind, skip old phrases rather than lag further.
        guard pending < 3 else { count("dropped.backlog"); return }
        pending += 1
        requestQueue.async { [weak self] in
            guard let self else { return }
            let text = self.transcribe(chunk)
            self.audioQueue.async {
                self.pending -= 1
                self.count(text == nil ? "failed.request" : "answered")
                guard let text = text.flatMap(LiveText.clean) else { self.count("empty"); return }
                if speaker == "Peserta" {
                    self.recentPeserta = Array((self.recentPeserta + [text]).suffix(6))
                } else if LiveText.isEcho(text, of: self.recentPeserta) {
                    return                                         // the mic heard the laptop speaker
                }
                let line = Line(speaker: speaker, text: text, at: chunk.start)
                DispatchQueue.main.async { self.onLine?(line) }
            }
        }
    }

    private func transcribe(_ chunk: LiveChunk) -> String? {
        guard port > 0, let url = URL(string: "http://127.0.0.1:\(port)/inference") else { return nil }
        let boundary = "meetrec-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("response_format", "json")
        field("temperature", "0")
        field("language", language)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"chunk.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(Self.wav(chunk.samples))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let done = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                text = object["text"] as? String
            }
            done.signal()
        }.resume()
        done.wait()
        return text
    }

    private func ping() -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        let done = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: URLRequest(url: url, timeoutInterval: 1)) { _, response, _ in
            ok = (response as? HTTPURLResponse) != nil
            done.signal()
        }.resume()
        done.wait()
        return ok
    }

    /// 16-bit mono WAV, 16 kHz.
    static func wav(_ samples: [Float]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(Data("RIFF".utf8)); append(UInt32(36) + bytes); data.append(Data("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(16_000)); append(UInt32(32_000))
        append(UInt16(2)); append(UInt16(16)); data.append(Data("data".utf8)); append(bytes)
        for sample in samples { append(Int16(max(-1, min(1, sample)) * 32_767)) }
        return data
    }

    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) } }
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
