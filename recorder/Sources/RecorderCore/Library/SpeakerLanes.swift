import Foundation

/// "Jejak pembicara": one lane per speaker with the spans they talked, for the detail view's scrubber.
public struct SpeakerLane: Identifiable, Equatable, Sendable {
    public var id: String { label }
    /// Diarization label ("Saya", "Peserta 2"): what the speaker colour and renaming key on.
    public let label: String
    /// Shown name (assigned name, else the label).
    public let name: String
    public let spans: [ClosedRange<Double>]
    /// Share of all talking time, 0–1.
    public let share: Double
}

public enum SpeakerLanes {
    /// Lanes in order of first appearance; spans closer than `join` seconds are merged so lanes read as turns.
    public static func build(_ lines: [DisplayLine], join: Double = 1.5) -> [SpeakerLane] {
        var order: [String] = []
        var spans: [String: [ClosedRange<Double>]] = [:]
        var names: [String: String] = [:]
        for line in lines where line.end > line.start {
            if spans[line.label] == nil { order.append(line.label); spans[line.label] = [] }
            names[line.label] = line.speaker
            if let last = spans[line.label]?.last, line.start - last.upperBound <= join {
                spans[line.label]![spans[line.label]!.count - 1] = last.lowerBound...max(last.upperBound, line.end)
            } else {
                spans[line.label]!.append(line.start...line.end)
            }
        }
        let talk = spans.mapValues { $0.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }
        let total = max(talk.values.reduce(0, +), 1e-6)
        return order.map { SpeakerLane(label: $0, name: names[$0] ?? $0, spans: spans[$0] ?? [], share: (talk[$0] ?? 0) / total) }
    }

    /// The line playing at `time` (the last one that started), for following the player.
    public static func currentLineID(_ lines: [DisplayLine], at time: Double) -> Int? {
        lines.last { $0.start <= time + 0.05 }?.id
    }

    /// "00:12:04" / "12:04" → seconds.
    public static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.split(separator: ":").compactMap { Double($0) }
        guard (2...3).contains(parts.count) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }
}
