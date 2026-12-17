import Testing
@testable import RecorderCore

private let anyMeetingApp = BundleMatcher(bundlePrefixes: ["com.google.chrome", "com.larksuite"], pathFragments: [])

private func mic(_ pid: Int32, _ bundle: String, _ on: Bool) -> AudioProcessSnapshot {
    AudioProcessSnapshot(objectID: UInt32(pid), pid: pid, bundleID: bundle, executablePath: "",
                         isRunningInput: on, isRunningOutput: false)
}

@Test func endsOnceTheMeetingAppHasLetGoOfTheMicForTheDelay() {
    let w = RecordingEndWatcher(matcher: anyMeetingApp, ownPID: 99, stopAfterSeconds: 60)
    #expect(w.update([mic(10, "com.google.Chrome.helper", true)], now: 0) == nil)
    #expect(w.update([mic(10, "com.google.Chrome.helper", false)], now: 10) == nil)   // left the call
    #expect(w.update([], now: 69) == nil)
    #expect(w.update([], now: 70) == "chrome")
    #expect(w.update([], now: 80) == nil)                                              // fires once
}

@Test func muteOrABriefDropDoesNotEndIt() {
    let w = RecordingEndWatcher(matcher: anyMeetingApp, ownPID: 99, stopAfterSeconds: 60)
    _ = w.update([mic(10, "com.larksuite.larkApp", true)], now: 0)
    _ = w.update([], now: 10)
    #expect(w.update([mic(10, "com.larksuite.larkApp", true)], now: 50) == nil)        // back before 60 s
    #expect(w.update([], now: 60) == nil)
    #expect(w.update([], now: 109) == nil)
}

@Test func neverEndsARecordingNoMeetingAppJoined() {
    // e.g. an in-person meeting recorded by hand: only our own process and unrelated apps use the mic
    let w = RecordingEndWatcher(matcher: anyMeetingApp, ownPID: 99, stopAfterSeconds: 60)
    #expect(w.update([mic(99, "com.larksuite.larkApp", true), mic(5, "com.apple.Siri", true)], now: 0) == nil)
    #expect(w.update([], now: 1000) == nil)
}

@Test func resetStartsOverForTheNextRecording() {
    let w = RecordingEndWatcher(matcher: anyMeetingApp, ownPID: 99, stopAfterSeconds: 60)
    _ = w.update([mic(10, "com.google.Chrome", true)], now: 0)
    w.reset()
    #expect(w.update([], now: 100) == nil)
}
