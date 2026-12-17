import Foundation

/// One kept action item with the meeting it came from ("Semua action item").
public struct BoardItem: Identifiable, Equatable, Sendable {
    public var id: String { meetingID + "/" + item.id }
    public let meetingID: String
    public let meetingDir: URL
    public let meetingTitle: String
    public let meetingDate: Date
    public var item: ActionItem
}

public enum ActionItemBoard {
    public enum Bucket: String, CaseIterable, Sendable {
        case overdue, thisWeek, later, undated, done

        public var title: String {
            switch self {
            case .overdue: L("Lewat tenggat")
            case .thisWeek: L("7 hari ke depan")
            case .later: L("Nanti")
            case .undated: L("Tanpa tenggat")
            case .done: L("Selesai")
            }
        }
    }

    /// Every action item kept in a summary (unticked "include" items are left out).
    public static func collect(_ meetings: [MeetingSummary]) -> [BoardItem] {
        meetings.flatMap { m -> [BoardItem] in
            guard let summary = SummaryStore.load(from: m.dir), summary.isOK else { return [] }
            return summary.actionItems.filter(\.include).map {
                BoardItem(meetingID: m.id, meetingDir: m.dir, meetingTitle: m.title, meetingDate: m.startedAt, item: $0)
            }
        }
    }

    public static func dueDate(_ item: ActionItem) -> Date? {
        guard let due = item.due else { return nil }
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: due)
    }

    public static func bucket(_ item: ActionItem, today: Date = Date(), calendar: Calendar = .current) -> Bucket {
        if item.done { return .done }
        guard let due = dueDate(item) else { return .undated }
        let start = calendar.startOfDay(for: today)
        if due < start { return .overdue }
        return due < calendar.date(byAdding: .day, value: 8, to: start)! ? .thisWeek : .later
    }

    /// Soonest due first, undated by meeting date (newest first).
    public static func sorted(_ items: [BoardItem]) -> [BoardItem] {
        items.sorted { a, b in
            switch (dueDate(a.item), dueDate(b.item)) {
            case let (x?, y?): return x == y ? a.meetingDate > b.meetingDate : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.meetingDate > b.meetingDate
            }
        }
    }

    public static func owner(_ item: ActionItem) -> String {
        let name = item.mentionedOwner?.trimmingCharacters(in: .whitespaces) ?? ""
        return name.isEmpty ? (item.target == "pribadi" ? L("Saya") : L("Belum ada penanggung jawab")) : name
    }
}
