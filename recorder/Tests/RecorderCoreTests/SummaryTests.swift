import Foundation
import Testing
@testable import RecorderCore

private let summaryJSON = """
{"schema":"meetrec.summary.v1","status":"ok","error":null,"model":"claude-sonnet-5-5",
 "generated_at":"2026-10-01T08:00:00+00:00","title":"Diskusi PulseApp","summary":["a","b"],"decisions":[],
 "action_items":[{"id":"A1","title":"Sesuaikan desain","description":"","mentioned_owner":null,"due":null,
   "target":"sprint","priority":null,"confidence":0.8,"evidence":{"quote":"nanti aku sesuaikan","at":"00:00:24"},
   "include":true},
  {"id":"A2","title":"Cari referensi","description":"","mentioned_owner":"Raka","due":"2026-10-03",
   "target":"pribadi","confidence":0.5,"evidence":{"quote":"Raka mencari lagi","at":"00:01:39"}}]}
"""

private func dirWith(_ files: [String: String]) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-sum-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (name, body) in files { try Data(body.utf8).write(to: dir.appendingPathComponent(name)) }
    return dir
}

@Test func summaryDecodesWorkerFileWithDefaults() throws {
    let dir = try dirWith(["summary.json": summaryJSON])
    let doc = try #require(SummaryStore.load(from: dir))
    #expect(doc.isOK && doc.title == "Diskusi PulseApp" && doc.actionItems.count == 2)
    #expect(doc.actionItems[1].include)            // missing "include" defaults to true
    #expect(doc.actionItems[1].priority == nil && doc.actionItems[1].mentionedOwner == "Raka")
    #expect(doc.actionItems[0].evidence.seconds == 24)
    #expect(doc.actionItems[1].evidence.seconds == 99)
}

@Test func editingActionItemsRoundTripsInWorkerFormat() throws {
    let dir = try dirWith(["summary.json": summaryJSON])
    let edited = try SummaryStore.updateItems(in: dir) { items in
        items[0].title = "Sesuaikan desain PulseApp"
        items[1].include = false
        items[1].target = "sprint"
    }
    #expect(SummaryStore.load(from: dir) == edited)
    let raw = try String(contentsOf: SummaryStore.url(in: dir), encoding: .utf8)
    #expect(raw.contains("\"mentioned_owner\" : \"Raka\"") && raw.contains("\"include\" : false"))
    #expect(raw.contains("\"action_items\"") && raw.contains("\"generated_at\""))
}

@Test func staleWhenCorrectedAfterGeneration() throws {
    let doc = try JSONDecoder().decode(SummaryDoc.self, from: Data(summaryJSON.utf8))
    #expect(doc.isStale(annotationsModified: ISODate.parse("2026-10-01T09:00:00Z")))
    #expect(!doc.isStale(annotationsModified: ISODate.parse("2026-10-01T07:00:00Z")))
    #expect(!doc.isStale(annotationsModified: nil))
}

@Test func failedSummaryAndPublishStateDecode() throws {
    let dir = try dirWith([
        "summary.json": #"{"status":"auth_expired","error":"401"}"#,
        "published.json": #"{"doc_id":"d","doc_url":"https://x/docx/d","shared":true,"mentions":[{"message_id":"om_1","sent_at":"2026-10-01T07:49:17+00:00"}],"ack":{"message_id":"om_2","at":"2026-10-01 14:49","preview":"✅"}}"#,
        "lark.json": #"{"chat_id":"oc","chat_name":"testing","hermes_open_id":"ou","hermes_name":"Bot Assistant","hermes_app_id":"cli","user_name":"Alex","folder_token":null}"#,
    ])
    let summary = try #require(SummaryStore.load(from: dir))
    #expect(!summary.isOK && summary.status == "auth_expired" && summary.actionItems.isEmpty)
    let state = try #require(PublishState.load(from: dir))
    #expect(state.sent && state.ack?.message_id == "om_2" && state.doc_url == "https://x/docx/d")
    #expect(LarkSettings.load(from: dir) == LarkSettings(chat_name: "testing", hermes_name: "Bot Assistant"))
    #expect(PublishState.load(from: FileManager.default.temporaryDirectory.appendingPathComponent("none")) == nil)
}

private let routineSummaryJSON = """
{"status":"ok","summary":[],"decisions":[],"action_items":[],
 "routine":{"rule":"Weekly","doc_title":"Oktober 2026","date_heading":"01/10/2026","doc_url":"https://www.larksuite.com/wiki/x",
  "doc_id":"ANzy","day_exists":true,"can_edit":true,"error":null,"link_category":"Next",
  "categories":["Operational","Sprint","Next"],
  "sections":[{"category":"Sprint","items":[{"text":"Report BETA diupdate","include":true},{"text":"lain","include":false}]}]}}
"""

@Test func routineNotesDecodeEditAndKnowWhatWasWritten() throws {
    let dir = try dirWith(["summary.json": routineSummaryJSON,
                           "published.json": #"{"mentions":[],"routine":{"doc_title":"Oktober 2026","written":[{"category":"Sprint","text":"Report BETA diupdate","block_id":"b1"}],"error":null}}"#])
    let doc = try #require(SummaryStore.load(from: dir))
    let routine = try #require(doc.routine)
    #expect(routine.rule == "Weekly" && routine.dateHeading == "01/10/2026" && routine.writable)
    #expect(routine.sections[0].items.map(\.include) == [true, false])
    let edited = try SummaryStore.updateRoutine(in: dir) { $0[0].items[0].include = false }
    #expect(edited.routine?.writable == false)
    #expect(SummaryStore.load(from: dir)?.routine?.sections[0].items[0].include == false)
    let raw = try String(contentsOf: SummaryStore.url(in: dir), encoding: .utf8)
    #expect(raw.contains("\"date_heading\" : \"01\\/10\\/2026\"") || raw.contains("\"date_heading\" : \"01/10/2026\""))
    let state = try #require(PublishState.load(from: dir))
    #expect(state.wasWritten(category: "Sprint", text: "Report BETA diupdate"))
    #expect(!state.wasWritten(category: "Sprint", text: "lain"))
}

@Test func summaryWithoutRoutineStaysNil() throws {
    let dir = try dirWith(["summary.json": summaryJSON])
    #expect(SummaryStore.load(from: dir)?.routine == nil)
    _ = try SummaryStore.updateRoutine(in: dir) { $0.removeAll() }   // no-op
    #expect(SummaryStore.load(from: dir)?.routine == nil)
}

@Test func publishStateTellsPersonalSaveFromHermesSend() throws {
    let saved = try dirWith(["published.json": #"{"doc_id":"d","doc_url":"https://x/docx/d","shared":false}"#])
    let state = try #require(PublishState.load(from: saved))
    #expect(state.hasDoc && state.savedOnly && !state.sent)
    let none = try dirWith(["published.json": "{}"])
    #expect(try #require(PublishState.load(from: none)).hasDoc == false)
}

@Test func chaptersDecodeWithDefaultsAndConvertToSeconds() throws {
    let legacy = try JSONDecoder().decode(SummaryDoc.self, from: Data(summaryJSON.utf8))
    #expect(legacy.chapters.isEmpty)

    let withChapters = """
    {"status":"ok","summary":["a"],"decisions":[],"action_items":[],
     "chapters":[
       {"title":"Pembukaan","start":"00:00:00","end":"00:02:30","summary":"Menentukan agenda."},
       {"title":"Ekspor & Demo","start":"00:02:30","end":"01:00:05","summary":"Review progres ekspor."}
     ]}
    """
    let doc = try JSONDecoder().decode(SummaryDoc.self, from: Data(withChapters.utf8))
    #expect(doc.chapters.count == 2)
    #expect(doc.chapters[0].title == "Pembukaan")
    #expect(doc.chapters[0].startSeconds == 0)
    #expect(doc.chapters[0].endSeconds == 150)
    #expect(doc.chapters[1].startSeconds == 150)
    #expect(doc.chapters[1].endSeconds == 3605)
}
