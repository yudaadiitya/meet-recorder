import Foundation
import Testing
@testable import RecorderCore

private func item(_ title: String, due: String?, priority: String? = nil, done: Bool = false) throws -> ActionItem {
    var json: [String: Any] = ["id": title, "title": title, "target": "sprint", "done": done]
    if let due { json["due"] = due }
    if let priority { json["priority"] = priority }
    return try JSONDecoder().decode(ActionItem.self, from: JSONSerialization.data(withJSONObject: json))
}

@Test func attentionLevelFollowsPriorityAndDueDate() throws {
    let cal = Calendar.current
    let today = cal.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: 10))!
    func level(_ due: String?, _ priority: String? = nil) throws -> AttentionLevel {
        Attention.level(try item("x", due: due, priority: priority), today: today, calendar: cal)
    }
    #expect(try level("2026-10-17") == .high)             // overdue
    #expect(try level("2026-10-21") == .high)             // within two days
    #expect(try level("2026-10-24") == .medium)           // within the week
    #expect(try level("2026-11-30") == .low)
    #expect(try level(nil) == .low)
    #expect(try level(nil, "High") == .high)
    #expect(try level("2026-11-30", "Medium") == .medium)
    #expect(try level("2026-10-17", "Low") == .high)      // an overdue date wins over a low mark
}

@Test func attentionLeavesDoneItemsOutAndGroupsByLevel() throws {
    let cal = Calendar.current
    let today = cal.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: 10))!
    func entry(_ i: ActionItem) -> BoardItem {
        BoardItem(meetingID: "m", meetingDir: URL(fileURLWithPath: "/tmp/m"), meetingTitle: "M", meetingDate: today, item: i)
    }
    let board = [entry(try item("a", due: "2026-10-20")), entry(try item("b", due: "2026-10-20", done: true)),
                 entry(try item("c", due: nil))]
    let groups = Attention.grouped(board, today: today, calendar: cal)
    #expect(groups[.high]?.map(\.item.title) == ["a"])
    #expect(groups[.low]?.map(\.item.title) == ["c"])
    #expect(Attention.initial("  rina") == "R")
    #expect(Attention.initial("") == "?")
}
