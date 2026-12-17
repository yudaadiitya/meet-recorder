import Foundation
import Testing
@testable import RecorderCore

@Test func offRecordMarksFollowTheLineAndOldFilesStillDecode() throws {
    let old = try JSONDecoder().decode(Annotations.self, from: Data(#"{"schema":1,"speakers":{"Peserta 1":"Rina"},"edits":[]}"#.utf8))
    #expect(old.offRecord.isEmpty && old.speakers["Peserta 1"] == "Rina")

    var a = Annotations()
    let seg = TranscriptSegment(id: 3, start: 10, end: 14, text: "gaji naik", speaker: "Saya")
    a.setOffRecord(true, for: seg)
    #expect(a.isOffRecord(start: 10, end: 14))
    #expect(a.isOffRecord(start: 9.8, end: 14.5))          // reprocess moved the line slightly
    #expect(!a.isOffRecord(start: 13.5, end: 30))          // a neighbour barely touching it
    a.setOffRecord(false, for: seg)
    #expect(a.offRecord.isEmpty)

    a.setOffRecord(true, for: seg)
    let json = String(decoding: try JSONEncoder().encode(a), as: UTF8.self)
    #expect(json.contains("\"off_record\""))
}
