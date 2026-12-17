import Foundation
import Testing
@testable import RecorderCore

private final class FakeCapture: CaptureControl {
    var started: [URL] = []
    var stops = 0
    var failNextStart = false
    func start(sessionDir: URL) throws {
        if failNextStart { failNextStart = false; throw NSError(domain: "test", code: 1) }
        started.append(sessionDir)
    }
    func refreshTargets(_ snapshots: [AudioProcessSnapshot]) {}
    func stop() { stops += 1 }
}

private final class FakePrompter: ConsentPrompter {
    var asked: [String] = []
    var cleared: [String] = []
    var errors: [String] = []
    func askConsent(sessionID: String, appLabel: String) { asked.append(sessionID) }
    func clear(sessionID: String) { cleared.append(sessionID) }
    func notifyError(_ message: String) { errors.append(message) }
}

private func makeSUT() -> (RecordingCoordinator, FakeCapture, FakePrompter, SessionStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-coord-\(UUID().uuidString)")
    let store = SessionStore(rootProvider: { root }, timeZone: TimeZone(identifier: "Asia/Jakarta")!)
    let capture = FakeCapture()
    let prompter = FakePrompter()
    var now = Date(timeIntervalSince1970: 1_790_000_000)
    let sut = RecordingCoordinator(store: store, capture: capture, prompter: prompter, clock: {
        defer { now = now.addingTimeInterval(60) }
        return now
    })
    return (sut, capture, prompter, store, root)
}

@Test func detectionStartsBufferingAndAsksConsent() throws {
    let (sut, capture, prompter, store, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    let session = try #require(sut.current)
    #expect(capture.started == [session.dir])
    #expect(prompter.asked == [session.meta.id])
    #expect(try store.read(from: session.dir).status == .awaitingConsent)
}

@Test func consentTeamThenEndMarksRecorded() throws {
    let (sut, capture, prompter, store, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    let session = try #require(sut.current)
    sut.handleConsent(.team, sessionID: session.meta.id)
    sut.handle(.meetingEnded)
    let meta = try store.read(from: session.dir)
    #expect(meta.status == .recorded)
    #expect(meta.visibility == .tim)
    #expect(meta.endedAt != nil)
    #expect(capture.stops == 1)
    #expect(prompter.cleared == [session.meta.id])
    #expect(sut.current == nil)
}

@Test func noAnswerBeforeEndDiscardsBuffer() throws {
    let (sut, _, _, _, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "company.thebrowser.Browser"))
    let dir = try #require(sut.current).dir
    sut.handle(.meetingEnded)
    #expect(!FileManager.default.fileExists(atPath: dir.path))
}

@Test func skipDiscardsAndIgnoresRestOfMeeting() throws {
    let (sut, capture, _, _, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    let session = try #require(sut.current)
    sut.handleConsent(.skip, sessionID: session.meta.id)
    #expect(!FileManager.default.fileExists(atPath: session.dir.path))
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    #expect(sut.current == nil)
    #expect(capture.started.count == 1)
    sut.handle(.meetingEnded)
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    #expect(sut.current != nil)
}

@Test func staleConsentForOldSessionIsIgnored() throws {
    let (sut, _, _, store, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    let session = try #require(sut.current)
    sut.handleConsent(.team, sessionID: "something-else")
    #expect(try store.read(from: session.dir).status == .awaitingConsent)
}

@Test func manualStartRecordsImmediatelyWithoutPrompt() throws {
    let (sut, _, prompter, store, _) = makeSUT()
    sut.startManual(visibility: .privat)
    let session = try #require(sut.current)
    #expect(prompter.asked.isEmpty)
    sut.stopManual()
    let meta = try store.read(from: session.dir)
    #expect(meta.status == .recorded)
    #expect(meta.visibility == .privat)
    #expect(meta.app == "manual")
}

@Test func captureFailureCleansUpAndReports() throws {
    let (sut, capture, prompter, _, root) = makeSUT()
    capture.failNextStart = true
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp"))
    #expect(sut.current == nil)
    #expect(prompter.errors.count == 1)
    let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    #expect(leftovers.isEmpty)
}

@Test func newAppMeetingClearsIgnoreFromPreviousMeeting() throws {
    let (sut, _, prompter, _, _) = makeSUT()
    sut.handle(.meetingStarted(bundleID: "company.thebrowser.browser.helper"))
    let arc = try #require(sut.current)
    sut.handleConsent(.skip, sessionID: arc.meta.id)
    sut.handle(.meetingStarted(bundleID: "com.larksuite.larkApp.helper"))
    let lark = try #require(sut.current)
    #expect(lark.meta.app == "lark")
    #expect(prompter.asked.count == 2)
}
