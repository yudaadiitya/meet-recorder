import Foundation
import Testing
@testable import RecorderCore

@Test func appleCalendarDetectsVideoLinksAndWritesValidSnapshot() throws {
    #expect(AppleCalendar.hasVideoLink(url: "https://meet.google.com/abc-defg-hij", location: nil, notes: nil))
    #expect(AppleCalendar.hasVideoLink(url: nil, location: "https://us02web.zoom.us/j/12345", notes: nil))
    #expect(AppleCalendar.hasVideoLink(url: nil, location: nil, notes: "Join at https://teams.microsoft.com/l/meetup"))
    #expect(!AppleCalendar.hasVideoLink(url: nil, location: "Ruang Rapat Lt 3", notes: "Bawa laptop"))

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("apple-cal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let ev = AppleCalendar.SnapshotEvent(
        title: "Product Sync",
        start: "2026-12-15T09:00:00+07:00",
        end: "2026-12-15T10:00:00+07:00",
        hasVideo: true,
        attendees: ["Rina", "Dimas"]
    )
    #expect(AppleCalendar.writeSnapshot([ev], to: tmp, generatedAt: "2026-12-15T08:00:00+07:00"))
    let data = try Data(contentsOf: tmp.appendingPathComponent(AppleCalendar.filename))
    let decoded = try JSONDecoder().decode(AppleCalendar.Snapshot.self, from: data)
    #expect(decoded.schema == AppleCalendar.schema)
    #expect(decoded.events == [ev])
}

@Test func appSettingsDecodesOpenAICompatAndSTTLanguageWithEditionDefaults() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("settings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

    let empty = AppSettings.load(from: tmp)
    #expect(empty.effectiveSTTLanguage(edition: .full) == "id")
    #expect(empty.effectiveSTTLanguage(edition: .personal) == "auto")
    #expect(empty.openaiBaseURL == "http://localhost:11434/v1")
    #expect(empty.openaiModel == "llama3.1")

    let json = """
    {"schema":"meetrec.settings.v1","summary_engine":"openai_compat",
     "openai_base_url":"http://localhost:1234/v1","openai_model":"qwen2.5:14b","stt_language":"en"}
    """
    try Data(json.utf8).write(to: tmp.appendingPathComponent("settings.json"))
    let loaded = AppSettings.load(from: tmp)
    #expect(loaded.summaryEngine == "openai_compat")
    #expect(loaded.openaiBaseURL == "http://localhost:1234/v1")
    #expect(loaded.openaiModel == "qwen2.5:14b")
    #expect(loaded.effectiveSTTLanguage(edition: .full) == "en")
    #expect(loaded.effectiveSTTLanguage(edition: .personal) == "en")
}
