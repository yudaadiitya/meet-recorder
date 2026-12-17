import Foundation

/// `<state>/agenda.json` from `meetworker agenda`: calendar events for the schedule view.
public struct Agenda: Decodable, Equatable, Sendable {
    public struct Event: Decodable, Equatable, Sendable {
        public var title: String
        public var start: Date
        public var end: Date
        public var source: String
    }
    public var events: [Event]
    public var errors: [String]
    public var generatedAt: Date?

    enum CodingKeys: String, CodingKey { case events, errors, generatedAt = "generated_at" }

    public init(events: [Event], errors: [String] = [], generatedAt: Date? = nil) {
        self.events = events
        self.errors = errors
        self.generatedAt = generatedAt
    }

    public static func load(from stateDir: URL) -> Agenda? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("agenda.json")) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let text = try d.singleValueContainer().decode(String.self)
            guard let date = ISODate.parse(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: d.codingPath, debugDescription: text))
            }
            return date
        }
        return try? decoder.decode(Agenda.self, from: data)
    }
}

/// One block on a day of the schedule: a recording (with its state) and/or the calendar event it belongs to.
public struct ScheduleItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case saved, review, processing, failed, live, upcoming, notRecorded
    }
    public let id: String
    public let title: String
    public let start: Date
    public let end: Date
    public let kind: Kind
    public let meetingID: String?
}

/// A row of the compressed timeline: a block, or the time between blocks (long gaps shrink to one line).
public enum ScheduleRow: Identifiable, Equatable, Sendable {
    case item(ScheduleItem)
    case gap(from: Date, to: Date, containsNow: Bool)

    public var id: String {
        switch self {
        case .item(let i): return i.id
        case .gap(let from, _, _): return "gap-\(from.timeIntervalSince1970)"
        }
    }
}

public enum Schedule {
    /// The day's blocks: recordings matched to the calendar event they overlap most (the event gives the title),
    /// leftover events as upcoming or not recorded, leftover recordings on their own. Sorted by start.
    public static func items(day: Date, agenda: Agenda?, meetings: [MeetingSummary], recordingSince: Date?,
                             now: Date = Date(), calendar: Calendar = .current) -> [ScheduleItem] {
        guard let range = calendar.dateInterval(of: .day, for: day) else { return [] }
        let events = (agenda?.events ?? []).filter { $0.start < range.end && $0.end > range.start }
        let recorded = meetings.filter { range.contains($0.startedAt) && $0.stage != .awaitingConsent }
        var usedEvents = Set<Int>()
        var out: [ScheduleItem] = []
        for m in recorded {
            let end = m.endedAt ?? (m.stage == .recording ? max(now, m.startedAt.addingTimeInterval(60)) : m.startedAt.addingTimeInterval(60))
            let best = events.enumerated().filter { !usedEvents.contains($0.offset) }
                .map { ($0.offset, min($0.element.end, end).timeIntervalSince(max($0.element.start, m.startedAt))) }
                .filter { $0.1 > 0 }.max { $0.1 < $1.1 }
            if let best { usedEvents.insert(best.0) }
            out.append(ScheduleItem(id: m.id, title: m.title, start: m.startedAt, end: end, kind: kind(of: m), meetingID: m.id))
        }
        if let since = recordingSince, range.contains(since), !recorded.contains(where: { $0.stage == .recording }) {
            out.append(ScheduleItem(id: "live", title: L("Sedang merekam"), start: since, end: max(now, since.addingTimeInterval(60)), kind: .live, meetingID: nil))
        }
        for (i, e) in events.enumerated() where !usedEvents.contains(i) {
            out.append(ScheduleItem(id: "event-\(e.start.timeIntervalSince1970)-\(e.title)", title: e.title, start: e.start, end: e.end,
                                    kind: e.end > now ? .upcoming : .notRecorded, meetingID: nil))
        }
        return out.sorted { $0.start < $1.start }
    }

    static func kind(of m: MeetingSummary) -> ScheduleItem.Kind {
        switch m.stage {
        case .recording: return .live
        case .queued, .processing: return .processing
        case .failed, .unreadable: return .failed
        case .awaitingConsent: return .processing
        case .transcribed:
            switch m.outbox {
            case .saved, .sent, .acked: return .saved
            default: return .review
            }
        }
    }

    /// Blocks with the time between them; a gap that holds `now` is marked so the view can draw the "now" line.
    public static func rows(_ items: [ScheduleItem], now: Date = Date()) -> [ScheduleRow] {
        var rows: [ScheduleRow] = []
        var cursor: Date?
        for item in items {
            if let c = cursor, item.start > c {
                rows.append(.gap(from: c, to: item.start, containsNow: now > c && now < item.start))
            }
            rows.append(.item(item))
            cursor = max(cursor ?? item.end, item.end)
        }
        return rows
    }
}
