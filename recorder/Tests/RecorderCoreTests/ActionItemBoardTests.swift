import Foundation
import Testing
@testable import RecorderCore

private func item(_ title: String, due: String?, done: Bool = false, owner: String? = nil, target: String = "sprint") throws -> ActionItem {
    var json: [String: Any] = ["id": title, "title": title, "target": target, "done": done]
    if let due { json["due"] = due }
    if let owner { json["mentioned_owner"] = owner }
    return try JSONDecoder().decode(ActionItem.self, from: JSONSerialization.data(withJSONObject: json))
}

@Test func actionItemsFallIntoBucketsByDueDate() throws {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let today = cal.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: 10))!
    #expect(ActionItemBoard.bucket(try item("a", due: "2026-10-18"), today: today, calendar: cal) == .overdue)
    #expect(ActionItemBoard.bucket(try item("b", due: "2026-10-19"), today: today, calendar: cal) == .thisWeek)
    #expect(ActionItemBoard.bucket(try item("c", due: "2026-10-26"), today: today, calendar: cal) == .thisWeek)
    #expect(ActionItemBoard.bucket(try item("d", due: "2026-11-30"), today: today, calendar: cal) == .later)
    #expect(ActionItemBoard.bucket(try item("e", due: nil), today: today, calendar: cal) == .undated)
    #expect(ActionItemBoard.bucket(try item("f", due: "2026-10-01", done: true), today: today, calendar: cal) == .done)
    #expect(ActionItemBoard.owner(try item("g", due: nil, target: "pribadi")) == "Saya")
    #expect(ActionItemBoard.owner(try item("h", due: nil, owner: "Rina")) == "Rina")
}

@Test func doneIsWrittenOnlyWhenTrue() throws {
    var a = try item("x", due: nil)
    #expect(!String(decoding: try JSONEncoder().encode(a), as: UTF8.self).contains("done"))
    a.done = true
    #expect(String(decoding: try JSONEncoder().encode(a), as: UTF8.self).contains("\"done\":true"))
}
