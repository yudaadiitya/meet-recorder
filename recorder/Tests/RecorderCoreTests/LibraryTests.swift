import Foundation
import Testing
@testable import RecorderCore

private let transcriptJSON = """
{"schema":"meetrec.transcript.v1","session_id":"2026-10-01T08-57-24_arc","title":"Weekly - Apollo Team",
 "attendees":["Raka Putra","Nadia Pratama"],"calendar_source":"google","app":"arc","visibility":"tim",
 "started_at":"2026-10-01T01:57:24+00:00","ended_at":"2026-10-01T02:00:25+00:00",
 "segments":[{"start":54.0,"end":61.0,"text":"di sprint ini atau di mana?","speaker":"Peserta 3"},
             {"start":64.2,"end":70.2,"text":"Tadinya mau yang ini dulu kan","speaker":"Saya"},
             {"start":75.0,"end":78.0,"text":"Oh, Orbit dulu.","speaker":"Peserta 3"}]}
"""

private func tempDir() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-lib-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func doc() throws -> TranscriptDoc { try TranscriptDoc.decode(Data(transcriptJSON.utf8)) }

@Test func transcriptDecodesPythonFormatAndNumbersSegmentsWithoutIDs() throws {
    let d = try doc()
    #expect(d.title == "Weekly - Apollo Team" && d.attendees == ["Raka Putra", "Nadia Pratama"])
    #expect(d.segments.map(\.id) == [0, 1, 2])
    #expect(d.startedAt == Date(timeIntervalSince1970: 1_790_819_844))
    #expect(d.labels == ["Peserta 3", "Saya"])
}

@Test func displayLinesApplyEditsThenNames() throws {
    let d = try doc()
    var ann = Annotations()
    ann.setName("Raka", for: "Peserta 3")
    ann.setName("Ignored", for: "Saya")
    ann.upsertEdit(for: d.segments[2], text: "Oh, BetaApp dulu.", speaker: nil)
    let lines = ann.displayLines(d)
    #expect(lines.map(\.speaker) == ["Raka", "Saya", "Raka"])
    #expect(lines[2].text == "Oh, BetaApp dulu." && lines[2].edited && !lines[0].edited)
    #expect(ann.edits[0].anchor == Anchor(start: 75.0, end: 78.0, text: "Oh, Orbit dulu."))
}

@Test func editBackToOriginalRemovesItAndSpeakerOverrideAlone() throws {
    let d = try doc()
    var ann = Annotations()
    ann.upsertEdit(for: d.segments[0], text: "diubah", speaker: nil)
    ann.upsertEdit(for: d.segments[0], text: d.segments[0].text, speaker: nil)
    #expect(ann.edits.isEmpty)
    ann.upsertEdit(for: d.segments[0], text: d.segments[0].text, speaker: "Saya")
    #expect(ann.displayLines(d)[0].speaker == "Saya" && ann.displayLines(d)[0].label == "Saya")
}

@Test func orphanedEditsAreNotAppliedButListed() throws {
    let d = try doc()
    var ann = Annotations(edits: [LineEdit(segmentID: 0, anchor: Anchor(start: 1, end: 2, text: "lama"), text: "X",
                                           speaker: nil, orphaned: true)])
    #expect(ann.displayLines(d)[0].text == "di sprint ini atau di mana?")
    #expect(ann.orphaned.count == 1)
    ann.removeOrphan(at: 0)
    #expect(ann.edits.isEmpty)
}

@Test func annotationsUseWorkerFileFormat() throws {
    let d = try doc()
    var ann = Annotations()
    ann.setName("Raka", for: "Peserta 3")
    ann.upsertEdit(for: d.segments[2], text: "Oh, BetaApp dulu.", speaker: nil)
    let dir = tempDir()
    try AnnotationStore.save(ann, to: dir, expectedModified: nil)
    let json = try String(contentsOf: AnnotationStore.url(in: dir), encoding: .utf8)
    #expect(json.contains("\"segment_id\" : 2"))
    #expect(json.contains("\"schema\" : 1"))
    #expect(try AnnotationStore.load(from: dir) == ann)
}

@Test func saveRefusesToClobberAConcurrentChangeAndUpdateMerges() throws {
    let dir = tempDir()
    var first = Annotations()
    first.setName("Raka", for: "Peserta 3")
    try AnnotationStore.save(first, to: dir, expectedModified: nil)
    #expect(throws: AnnotationStoreError.changedOnDisk) {
        try AnnotationStore.save(Annotations(), to: dir, expectedModified: Date(timeIntervalSince1970: 1))
    }
    let merged = try AnnotationStore.update(in: dir) { $0.setName("Nadia", for: "Peserta 1") }
    #expect(merged.speakers == ["Peserta 3": "Raka", "Peserta 1": "Nadia"])
}

private func makeSession(_ root: URL, id: String, status: String, started: String, worker: String? = nil,
                         transcript: Bool = false) throws -> URL {
    let dir = root.appendingPathComponent(id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let meta = """
    {"schema":1,"id":"\(id)","app":"lark","visibility":"tim","status":"\(status)","started_at":"\(started)","ended_at":"\(started)"}
    """
    try Data(meta.utf8).write(to: dir.appendingPathComponent("meta.json"))
    if let worker { try Data("{\"stage\":\"\(worker)\",\"error\":\"boom\"}".utf8).write(to: dir.appendingPathComponent("worker.json")) }
    if transcript { try Data(transcriptJSON.utf8).write(to: dir.appendingPathComponent("transcript.json")) }
    return dir
}

@Test func scannerDerivesStageAndTitleNewestFirst() throws {
    let root = tempDir()
    _ = try makeSession(root, id: "a", status: "recorded", started: "2026-10-01T01:00:00Z", transcript: true)
    _ = try makeSession(root, id: "b", status: "recorded", started: "2026-10-01T03:00:00Z")
    _ = try makeSession(root, id: "c", status: "recorded", started: "2026-10-01T02:00:00Z", worker: "failed")
    _ = try makeSession(root, id: "d", status: "recording", started: "2026-10-01T04:00:00Z")
    let bad = root.appendingPathComponent("e")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
    try Data("{nope".utf8).write(to: bad.appendingPathComponent("meta.json"))

    let list = LibraryScanner.scan(roots: [root, root.appendingPathComponent("missing")])
    #expect(list.map(\.id) == ["d", "b", "c", "a", "e"])
    #expect(list.map(\.stage) == [.recording, .queued, .failed, .transcribed, .unreadable])
    #expect(list[2].error == "boom")
    #expect(list[3].title == "Weekly - Apollo Team" && list[1].title == "b")
}

@Test func scannerReusesUnchangedSummaries() throws {
    let root = tempDir()
    _ = try makeSession(root, id: "a", status: "recorded", started: "2026-10-01T01:00:00Z")
    let first = LibraryScanner.scan(roots: [root])
    #expect(LibraryScanner.scan(roots: [root], previous: first) == first)
    try Data("{\"stage\":\"processing\"}".utf8).write(to: root.appendingPathComponent("a/worker.json"))
    #expect(LibraryScanner.scan(roots: [root], previous: first)[0].stage == .processing)
}

@Test func groupsByDayWithIndonesianLabels() throws {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Jakarta")!
    let now = ISODate.parse("2026-10-01T05:00:00Z")!
    func summary(_ id: String, _ iso: String) -> MeetingSummary {
        MeetingSummary(id: id, dir: URL(fileURLWithPath: "/tmp/\(id)"), title: id, app: "arc", visibility: .tim,
                       startedAt: ISODate.parse(iso)!, endedAt: nil, stage: .transcribed, error: nil, fingerprint: "",
                       outbox: .none)
    }
    let groups = LibraryGrouping.byDay([summary("a", "2026-10-01T02:00:00Z"), summary("b", "2026-09-30T02:00:00Z"),
                                        summary("c", "2026-09-28T02:00:00Z")], now: now, calendar: cal)
    #expect(groups.map(\.title) == ["Hari ini", "Kemarin", "Senin, 28 Sep 2026"])
}

@Test func searchMatchesTitleOrTextWithSnippet() throws {
    func summary(_ id: String, _ title: String) -> MeetingSummary {
        MeetingSummary(id: id, dir: URL(fileURLWithPath: "/tmp/\(id)"), title: title, app: "arc", visibility: .tim,
                       startedAt: Date(), endedAt: nil, stage: .transcribed, error: nil, fingerprint: "", outbox: .none)
    }
    let meetings = [summary("a", "Weekly - Apollo Team"), summary("b", "1on1 Dina Alex")]
    let texts = ["b": String(repeating: "x ", count: 40) + "kita pakai napkin math dulu ya" + String(repeating: " y", count: 40)]
    #expect(LibrarySearch.run("apollo", meetings: meetings, texts: texts) == [SearchHit(meetingID: "a", snippet: nil)])
    let hits = LibrarySearch.run("NAPKIN", meetings: meetings, texts: texts)
    #expect(hits.count == 1 && hits[0].meetingID == "b")
    #expect(hits[0].snippet!.hasPrefix("…") && hits[0].snippet!.contains("napkin math"))
    #expect(LibrarySearch.run("  ", meetings: meetings, texts: texts).count == 2)
}

@Test func preferredSelectionIsNewestTranscribedMeeting() {
    func summary(_ id: String, _ stage: MeetingStage) -> MeetingSummary {
        MeetingSummary(id: id, dir: URL(fileURLWithPath: "/tmp/\(id)"), title: id, app: "arc", visibility: .tim,
                       startedAt: Date(), endedAt: nil, stage: stage, error: nil, fingerprint: "", outbox: .none)
    }
    #expect(LibraryGrouping.preferredSelection([summary("rec", .recording), summary("q", .queued),
                                                summary("done", .transcribed), summary("old", .transcribed)]) == "done")
    #expect(LibraryGrouping.preferredSelection([summary("q", .queued)]) == "q")
    #expect(LibraryGrouping.preferredSelection([]) == nil)
}

@Test func scannerReportsSummaryAndSendState() throws {
    let root = tempDir()
    let a = try makeSession(root, id: "a", status: "recorded", started: "2026-10-01T01:00:00Z", transcript: true)
    let b = try makeSession(root, id: "b", status: "recorded", started: "2026-10-01T02:00:00Z", transcript: true)
    let c = try makeSession(root, id: "c", status: "recorded", started: "2026-10-01T03:00:00Z", transcript: true)
    try Data(#"{"status":"ok"}"#.utf8).write(to: a.appendingPathComponent("summary.json"))
    try Data(#"{"status":"ok"}"#.utf8).write(to: b.appendingPathComponent("summary.json"))
    try Data(#"{"mentions":[{"message_id":"m","sent_at":"x"}]}"#.utf8).write(to: b.appendingPathComponent("published.json"))
    try Data(#"{"status":"auth_expired"}"#.utf8).write(to: c.appendingPathComponent("summary.json"))
    let byID = Dictionary(uniqueKeysWithValues: LibraryScanner.scan(roots: [root]).map { ($0.id, $0.outbox) })
    #expect(byID == ["a": .summaryReady, "b": .sent, "c": .summaryFailed])
    try Data(#"{"mentions":[{"message_id":"m","sent_at":"x"}],"ack":{"message_id":"r"}}"#.utf8)
        .write(to: b.appendingPathComponent("published.json"))
    #expect(LibraryScanner.scan(roots: [root]).first { $0.id == "b" }?.outbox == .acked)
}

@Test func personalSaveIsItsOwnState() throws {
    let root = tempDir()
    let a = try makeSession(root, id: "a", status: "recorded", started: "2026-10-01T01:00:00Z", transcript: true)
    try Data(#"{"status":"ok"}"#.utf8).write(to: a.appendingPathComponent("summary.json"))
    try Data(#"{"doc_id":"d","doc_url":"https://x/docx/d","mentions":[]}"#.utf8).write(to: a.appendingPathComponent("published.json"))
    #expect(LibraryScanner.scan(roots: [root]).first?.outbox == .saved)       // doc exists, Hermes not asked
    try Data(#"{"doc_id":"d","mentions":[{"message_id":"m","sent_at":"x"}]}"#.utf8).write(to: a.appendingPathComponent("published.json"))
    #expect(LibraryScanner.scan(roots: [root]).first?.outbox == .sent)
    let state = try #require(PublishState.load(from: a))
    #expect(state.hasDoc && state.sent && !state.savedOnly)
}
