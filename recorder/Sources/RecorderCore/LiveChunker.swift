import Foundation

/// A piece of speech to transcribe live: 16 kHz mono samples and when it started (seconds since recording start).
public struct LiveChunk: Sendable {
    public let start: Double
    public let samples: [Float]
}

/// Cuts a live audio stream into phrases: a chunk ends at a pause after speech, or after `maxSeconds` of
/// non-stop talking, so text keeps appearing every few seconds. Silence and short clicks are never sent
/// (Whisper invents words like "Terima kasih." on near-silence).
public struct LiveChunker: Sendable {
    public let sampleRate: Int
    public let maxSeconds: Double
    public let pauseSeconds: Double
    public let minSpeechSeconds: Double
    public let threshold: Float

    private var buffer: [Float] = []
    private var bufferStart: Double = 0
    private var speechSamples = 0
    private var silentRun = 0
    private let frame: Int

    public init(sampleRate: Int = 16_000, maxSeconds: Double = 8, pauseSeconds: Double = 0.6,
                minSpeechSeconds: Double = 0.5, threshold: Float = 0.01) {
        self.sampleRate = sampleRate
        self.maxSeconds = maxSeconds
        self.pauseSeconds = pauseSeconds
        self.minSpeechSeconds = minSpeechSeconds
        self.threshold = threshold
        frame = sampleRate / 50                          // 20 ms
    }

    /// Feed samples that start at `time`; returns any finished chunks.
    public mutating func feed(_ samples: [Float], at time: Double) -> [LiveChunk] {
        var out: [LiveChunk] = []
        var index = 0
        while index < samples.count {
            let end = min(index + frame, samples.count)
            let slice = samples[index..<end]
            let rms = (slice.reduce(Float(0)) { $0 + $1 * $1 } / Float(slice.count)).squareRoot()
            let speaking = rms >= threshold
            if buffer.isEmpty {
                if !speaking { index = end; continue }            // wait for speech to begin
                bufferStart = time + Double(index) / Double(sampleRate)
            }
            buffer.append(contentsOf: slice)
            if speaking { speechSamples += slice.count; silentRun = 0 } else { silentRun += slice.count }
            let paused = Double(silentRun) / Double(sampleRate) >= pauseSeconds
            let full = Double(buffer.count) / Double(sampleRate) >= maxSeconds
            if paused || full {
                if let chunk = take(trimTrailing: paused) { out.append(chunk) }
            }
            index = end
        }
        return out
    }

    /// Whatever speech is still buffered (recording stopped).
    public mutating func flush() -> [LiveChunk] {
        take(trimTrailing: true).map { [$0] } ?? []
    }

    private mutating func take(trimTrailing: Bool) -> LiveChunk? {
        defer { buffer = []; speechSamples = 0; silentRun = 0 }
        guard Double(speechSamples) / Double(sampleRate) >= minSpeechSeconds else { return nil }
        let keep = trimTrailing ? max(0, buffer.count - max(0, silentRun - sampleRate / 5)) : buffer.count
        return LiveChunk(start: bufferStart, samples: Array(buffer.prefix(keep)))
    }
}

/// When the participants were talking (their track's speech, 20 ms frames). A mic phrase that falls mostly inside
/// participant speech is the laptop speaker bleeding into the mic, not me.
public struct ActivityTimeline: Sendable {
    public let sampleRate: Int
    public let threshold: Float
    private var spans: [(start: Double, end: Double)] = []

    public init(sampleRate: Int = 16_000, threshold: Float = 0.01) {
        self.sampleRate = sampleRate
        self.threshold = threshold
    }

    public mutating func add(_ samples: [Float], at time: Double) {
        let frame = sampleRate / 50
        var index = 0
        while index < samples.count {
            let end = min(index + frame, samples.count)
            let slice = samples[index..<end]
            let rms = (slice.reduce(Float(0)) { $0 + $1 * $1 } / Float(slice.count)).squareRoot()
            if rms >= threshold {
                let a = time + Double(index) / Double(sampleRate), b = time + Double(end) / Double(sampleRate)
                if let last = spans.last, a - last.end < 0.25 { spans[spans.count - 1].end = b } else { spans.append((a, b)) }
            }
            index = end
        }
    }

    /// Share of [from, to] during which the participants were talking.
    public func activeFraction(from: Double, to: Double) -> Double {
        guard to > from else { return 0 }
        let covered = spans.reduce(0.0) { sum, span in sum + max(0, min(span.end, to) - max(span.start, from)) }
        return min(1, covered / (to - from))
    }

    public mutating func forget(before time: Double) {
        spans.removeAll { $0.end < time }
    }
}

/// Cleaning live Whisper output.
public enum LiveText {
    /// Phrases Whisper produces on near-silence or noise, not speech.
    private static let hallucinations: Set<String> = [
        "terima kasih", "terima kasih.", "terimakasih", "thank you", "thank you.", "thanks for watching",
        "terima kasih telah menonton", "sampai jumpa", "you", "ya", "oke",
    ]

    public static func clean(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, !hallucinations.contains(text.lowercased()) else { return nil }
        return text
    }

    /// The mic picked up the participants from the laptop speaker: same words as a recent "Peserta" line.
    public static func isEcho(_ mine: String, of recent: [String]) -> Bool {
        let words = Set(tokens(mine))
        guard words.count >= 3 else { return false }
        return recent.contains { line in
            let other = Set(tokens(line))
            return Double(words.intersection(other).count) / Double(words.count) >= 0.6
        }
    }

    /// A "Peserta" line just arrived: recent "Saya" lines that were only the speaker bleeding into the mic go.
    /// (The mic's copy of a phrase is often transcribed first.)
    public static func dropEchoes(of peserta: String, in lines: [(speaker: String, text: String)],
                                  lookback: Int = 6) -> [(speaker: String, text: String)] {
        let start = max(0, lines.count - lookback)
        return lines.enumerated().filter { index, line in
            !(index >= start && line.speaker == "Saya" && isEcho(line.text, of: [peserta]))
        }.map(\.element)
    }

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }
}
