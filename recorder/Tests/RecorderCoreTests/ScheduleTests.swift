import Foundation
import Testing
@testable import RecorderCore

private func line(_ id: Int, _ label: String, _ s: Double, _ e: Double, name: String? = nil) -> DisplayLine {
    DisplayLine(id: id, start: s, end: e, text: "x", label: label, speaker: name ?? label, edited: false)
}

@Test func speakerLanesMergeCloseTurnsAndShareTalkTime() {
    let lanes = SpeakerLanes.build([line(0, "Saya", 0, 10), line(1, "Peserta 1", 10, 30, name: "Rina"),
                                    line(2, "Saya", 30, 40), line(3, "Saya", 41, 50), line(4, "Peserta 1", 60, 70, name: "Rina")])
    #expect(lanes.map(\.label) == ["Saya", "Peserta 1"] && lanes[1].name == "Rina")
    #expect(lanes[0].spans == [0...10, 30...50])              // 40 and 41 joined
    #expect(abs(lanes[0].share - 0.5) < 0.01 && abs(lanes[1].share - 0.5) < 0.01)
    #expect(SpeakerLanes.currentLineID([line(0, "a", 0, 5), line(1, "b", 5, 9)], at: 6) == 1)
    #expect(SpeakerLanes.seconds("00:12:04") == 724 && SpeakerLanes.seconds("12:04") == 724 && SpeakerLanes.seconds("x") == nil)
}

private func meeting(_ id: String, _ start: Date, minutes: Double, stage: MeetingStage, outbox: Outbox = .none) -> MeetingSummary {
    MeetingSummary(id: id, dir: URL(fileURLWithPath: "/tmp/\(id)"), title: id, app: "lark", visibility: .tim, startedAt: start,
                   endedAt: stage == .recording ? nil : start.addingTimeInterval(minutes * 60), stage: stage, error: nil,
                   fingerprint: "", outbox: outbox)
}

@Test func scheduleMatchesRecordingsToEventsAndKeepsTheRestAsUpcomingOrMissed() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let at = { (h: Int, m: Int) in cal.date(from: DateComponents(year: 2026, month: 10, day: 19, hour: h, minute: m))! }
    let agenda = Agenda(events: [
        .init(title: "Daily standup", start: at(9, 0), end: at(9, 15), source: "google"),
        .init(title: "Sprint Review", start: at(10, 0), end: at(10, 30), source: "lark"),
        .init(title: "Sync vendor", start: at(11, 0), end: at(11, 30), source: "google"),
        .init(title: "Klien", start: at(15, 0), end: at(15, 45), source: "google")])
    let meetings = [meeting("standup", at(9, 1), minutes: 14, stage: .transcribed, outbox: .saved),
                    meeting("review", at(10, 0), minutes: 26, stage: .transcribed, outbox: .summaryReady),
                    meeting("tomorrow", at(9, 0).addingTimeInterval(86400), minutes: 10, stage: .transcribed)]
    let items = Schedule.items(day: at(12, 0), agenda: agenda, meetings: meetings, recordingSince: at(13, 0),
                               now: at(13, 12), calendar: cal)
    #expect(items.map(\.kind) == [.saved, .review, .notRecorded, .live, .upcoming])
    #expect(items.map(\.title) == ["standup", "review", "Sync vendor", "Sedang merekam", "Klien"])
    let rows = Schedule.rows(items, now: at(13, 12))
    let nowGaps = rows.filter { if case .gap(_, _, true) = $0 { return true } else { return false } }
    #expect(rows.count == 9 && nowGaps.count == 0)              // 13:12 is inside the live block, not a gap
    let rowsLater = Schedule.rows(items, now: at(14, 30))
    #expect(rowsLater.contains { if case .gap(_, _, true) = $0 { return true } else { return false } })
}
