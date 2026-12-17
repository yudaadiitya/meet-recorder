import Foundation
import Testing
@testable import RecorderCore

private func tempRoot() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let jakarta = TimeZone(identifier: "Asia/Jakarta")!
private let t0 = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21T21:13:20+07:00

@Test func sessionIDUsesLocalTimeAndAppLabel() {
    let store = SessionStore(rootProvider: { tempRoot() }, timeZone: jakarta)
    #expect(store.sessionID(app: "lark", startedAt: t0) == "2026-09-21T21-13-20_lark")
}

@Test func createWritesAwaitingConsentMetaThatRoundTrips() throws {
    let root = tempRoot()
    let store = SessionStore(rootProvider: { root }, timeZone: jakarta)
    let (dir, meta) = try store.create(app: "arc", startedAt: t0)
    #expect(dir.deletingLastPathComponent().path == root.path)
    #expect(meta.status == .awaitingConsent)
    #expect(try store.read(from: dir) == meta)
    let json = try String(contentsOf: dir.appendingPathComponent("meta.json"), encoding: .utf8)
    #expect(json.contains("\"started_at\" : \"2026-09-21T14:13:20Z\""))
    #expect(json.contains("\"status\" : \"awaiting_consent\""))
}

@Test func storageLocatorPrefersMountedVolume() {
    let ssd = URL(fileURLWithPath: "/Volumes/ExternalDisk/MeetRecorder/sessions")
    let internalRoot = URL(fileURLWithPath: "/Users/x/Library/Application Support/MeetRecorder/sessions")
    let volume = URL(fileURLWithPath: "/Volumes/ExternalDisk")
    #expect(StorageLocator.sessionsRoot(volume: volume, preferred: ssd, fallback: internalRoot, isMounted: { $0 == volume }) == ssd)
    #expect(StorageLocator.sessionsRoot(volume: volume, preferred: ssd, fallback: internalRoot, isMounted: { _ in false }) == internalRoot)
}

@Test func recoverOrphansFinalizesConsentedAndDropsUnconsented() throws {
    let root = tempRoot()
    let store = SessionStore(rootProvider: { root }, timeZone: jakarta)
    let (crashed, crashedMeta) = try store.create(app: "lark", startedAt: t0)
    var recording = crashedMeta
    recording.visibility = .tim
    recording.status = .recording
    try store.write(recording, to: crashed)
    let caf = crashed.appendingPathComponent("system.caf")
    try Data([0]).write(to: caf)
    let lastWrite = t0.addingTimeInterval(1800)
    try FileManager.default.setAttributes([.modificationDate: lastWrite], ofItemAtPath: caf.path)
    let (pending, _) = try store.create(app: "arc", startedAt: t0.addingTimeInterval(5))

    let recovered = store.recoverOrphans(in: [root, root.appendingPathComponent("missing")])

    #expect(recovered == [crashedMeta.id])
    let meta = try store.read(from: crashed)
    #expect(meta.status == .recorded)
    #expect(meta.endedAt == lastWrite)
    #expect(!FileManager.default.fileExists(atPath: pending.path))
}
