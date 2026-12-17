import Foundation

/// One line of `transcript.json` (written by the Python worker).
public struct TranscriptSegment: Codable, Equatable, Sendable, Identifiable {
    public var id: Int
    public var start: Double
    public var end: Double
    public var text: String
    public var speaker: String

    public init(id: Int, start: Double, end: Double, text: String, speaker: String) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }
}

/// `<session>/transcript.json`. Older files have no segment `id`; the index is used instead,
/// which is exactly how the worker numbers them.
public struct TranscriptDoc: Equatable, Sendable {
    public var sessionID: String
    public var title: String?
    public var attendees: [String]
    public var calendarSource: String?
    public var visibility: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public var segments: [TranscriptSegment]

    public static func load(from dir: URL) throws -> TranscriptDoc {
        try decode(Data(contentsOf: dir.appendingPathComponent("transcript.json")))
    }

    public static func decode(_ data: Data) throws -> TranscriptDoc {
        let raw = try JSONDecoder().decode(Raw.self, from: data)
        let segments = raw.segments.enumerated().map { index, s in
            TranscriptSegment(id: s.id ?? index, start: s.start, end: s.end, text: s.text, speaker: s.speaker)
        }
        return TranscriptDoc(sessionID: raw.session_id, title: raw.title, attendees: raw.attendees ?? [],
                             calendarSource: raw.calendar_source, visibility: raw.visibility,
                             startedAt: raw.started_at.flatMap(ISODate.parse), endedAt: raw.ended_at.flatMap(ISODate.parse),
                             segments: segments)
    }

    /// Distinct diarization labels in order of first appearance ("Saya" included if present).
    public var labels: [String] {
        var seen: [String] = []
        for s in segments where !seen.contains(s.speaker) { seen.append(s.speaker) }
        return seen
    }

    private struct Raw: Decodable {
        struct Seg: Decodable {
            var id: Int?
            var start: Double
            var end: Double
            var text: String
            var speaker: String
        }
        var session_id: String
        var title: String?
        var attendees: [String]?
        var calendar_source: String?
        var visibility: String?
        var started_at: String?
        var ended_at: String?
        var segments: [Seg]
    }
}

/// ISO 8601 as written by Python (`+00:00`, optional fractional seconds) and Swift (`Z`).
public enum ISODate {
    public static func parse(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}
