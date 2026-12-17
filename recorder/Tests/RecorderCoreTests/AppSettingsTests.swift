import Foundation
import Testing
@testable import RecorderCore

private func stateDir(_ body: String?) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-set-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let body { try Data(body.utf8).write(to: dir.appendingPathComponent("settings.json")) }
    return dir
}

@Test func settingsDecodeWhatTheWorkerWrites() throws {
    let dir = try stateDir("""
    {"schema":"meetrec.settings.v1","user_name":"Budi","external_sessions_dir":"/Volumes/Disk/MeetRecorder/sessions",
     "models_dir":null,"retention_days":7,"worker_dir":"/dev/worker","detect_apps":["arc","zoom"]}
    """)
    let settings = AppSettings.load(from: dir)
    #expect(settings.userName == "Budi" && settings.retentionDays == 7 && settings.detectApps == ["arc", "zoom"])
    #expect(settings.externalSessionsDir?.path == "/Volumes/Disk/MeetRecorder/sessions")
    #expect(settings.externalVolume?.path == "/Volumes/Disk" && settings.modelsDir == nil)
    #expect(settings.workerDir?.path == "/dev/worker")
}

@Test func missingOrBrokenSettingsMeanDefaults() throws {
    for body in [nil, "{rusak", #"{"schema":"lain"}"#] {
        let settings = AppSettings.load(from: try stateDir(body))
        #expect(settings.userName == nil && settings.externalSessionsDir == nil && settings.externalVolume == nil)
        #expect(settings.retentionDays == 30 && settings.detectApps == ["arc", "lark"] && settings.workerDir == nil)
    }
}

@Test func recordingRootFollowsTheExternalDiskOnlyWhileItIsMounted() throws {
    let external = URL(fileURLWithPath: "/Volumes/Disk/MeetRecorder/sessions")
    let internalRoot = URL(fileURLWithPath: "/Users/x/Library/Application Support/MeetRecorder/sessions")
    let withDisk = AppSettings(externalSessionsDir: external)
    #expect(withDisk.recordingRoot(internalRoot: internalRoot, isMounted: { $0.path == "/Volumes/Disk" }) == external)
    #expect(withDisk.recordingRoot(internalRoot: internalRoot, isMounted: { _ in false }) == internalRoot)
    #expect(AppSettings().recordingRoot(internalRoot: internalRoot, isMounted: { _ in true }) == internalRoot)
    #expect(withDisk.sessionRoots(internalRoot: internalRoot) == [external, internalRoot])
    #expect(AppSettings().sessionRoots(internalRoot: internalRoot) == [internalRoot])
}
