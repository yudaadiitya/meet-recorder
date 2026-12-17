import Foundation

/// "Perlu perhatian": the open action items of every meeting, sorted into three levels. The level is decided here, from
/// what the summary already says (the priority the AI found and the due date), so it is instant and needs no AI call.
public enum AttentionLevel: Int, CaseIterable, Sendable {
    case high, medium, low

    public var title: String {
        switch self {
        case .high: L("Tinggi")
        case .medium: L("Sedang")
        case .low: L("Rendah")
        }
    }
}

public enum Attention {
    /// High: marked High, overdue, or due within two days. Medium: marked Medium or due within the week. Else low.
    public static func level(_ item: ActionItem, today: Date = Date(), calendar: Calendar = .current) -> AttentionLevel {
        let priority = (item.priority ?? "").lowercased()
        let days = ActionItemBoard.dueDate(item).flatMap {
            calendar.dateComponents([.day], from: calendar.startOfDay(for: today), to: $0).day
        }
        if priority == "high" || (days.map { $0 <= 2 } ?? false) { return .high }
        if priority == "medium" || (days.map { $0 <= 7 } ?? false) { return .medium }
        return .low
    }

    /// Open items only, in the board's order (soonest due first), grouped by level.
    public static func grouped(_ board: [BoardItem], today: Date = Date(), calendar: Calendar = .current) -> [AttentionLevel: [BoardItem]] {
        Dictionary(grouping: board.filter { !$0.item.done }) { level($0.item, today: today, calendar: calendar) }
    }

    /// Short owner name for the avatar: first letter, or "?".
    public static func initial(_ owner: String) -> String {
        owner.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
    }
}
