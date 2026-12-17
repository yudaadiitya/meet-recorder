import Testing
@testable import RecorderCore

private let matcher = BundleMatcher(bundlePrefixes: ["company.thebrowser", "com.larksuite"],
                                    pathFragments: ["/Arc.app/", "/LarkSuite.app/"])

private func proc(_ pid: Int32, _ bundle: String, path: String = "", input: Bool = false, output: Bool = false,
                  object: UInt32 = 0) -> AudioProcessSnapshot {
    AudioProcessSnapshot(objectID: object == 0 ? UInt32(pid) : object, pid: pid, bundleID: bundle,
                         executablePath: path, isRunningInput: input, isRunningOutput: output)
}

@Test func matcherAcceptsHelperByPrefixCaseInsensitive() {
    #expect(matcher.matches(proc(1, "company.thebrowser.browser.helper")))
    #expect(matcher.matches(proc(2, "com.larksuite.larkApp")))
    #expect(!matcher.matches(proc(3, "com.google.Chrome")))
}

@Test func matcherFallsBackToExecutablePathWhenBundleIDEmpty() {
    let helper = proc(4, "", path: "/Volumes/ExternalDisk/Apps/Arc.app/Contents/Frameworks/Helper")
    #expect(matcher.matches(helper))
}

@Test func targetObjectIDsExcludeOwnProcessAndOtherApps() {
    let snaps = [proc(10, "company.thebrowser.Browser", object: 7), proc(11, "com.apple.Music", object: 3),
                 proc(99, "com.larksuite.larkApp", object: 5)]
    #expect(matcher.targetObjectIDs(snaps, excludingPID: 99) == [7])
}

@Test func appLabel() {
    #expect(BundleMatcher.appLabel(for: "company.thebrowser.Browser") == "arc")
    #expect(BundleMatcher.appLabel(for: "com.larksuite.larkApp") == "lark")
    #expect(BundleMatcher.appLabel(for: "com.example") == "example")   // outside the catalog: named after the bundle id
}

@Test func startsOnlyAfterMicHeldForStartDelay() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99, config: DetectorConfig(startAfterSeconds: 3, stopAfterSeconds: 60))
    let live = [proc(10, "com.larksuite.larkApp", input: true)]
    #expect(d.update(live, now: 0) == nil)
    #expect(d.update(live, now: 2) == nil)
    #expect(d.update(live, now: 3) == .meetingStarted(bundleID: "com.larksuite.larkApp"))
    #expect(d.isInMeeting)
}

@Test func briefMicBlipDoesNotStartMeeting() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99)
    #expect(d.update([proc(10, "com.larksuite.larkApp", input: true)], now: 0) == nil)
    #expect(d.update([], now: 1) == nil)
    #expect(d.update([proc(10, "com.larksuite.larkApp", input: true)], now: 2) == nil)
    #expect(d.update([proc(10, "com.larksuite.larkApp", input: true)], now: 4) == nil)
}

@Test func ownProcessUsingMicNeverCounts() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99)
    let mine = [proc(99, "com.larksuite.larkApp", input: true)]
    #expect(d.update(mine, now: 0) == nil)
    #expect(d.update(mine, now: 10) == nil)
}

@Test func endsOnlyAfterMicReleasedForStopDelay() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99, config: DetectorConfig(startAfterSeconds: 0, stopAfterSeconds: 60))
    let live = [proc(10, "company.thebrowser.Browser", input: true)]
    #expect(d.update(live, now: 0) == .meetingStarted(bundleID: "company.thebrowser.Browser"))
    #expect(d.update([], now: 10) == nil)
    #expect(d.update(live, now: 40) == nil)          // unmute resets the idle timer
    #expect(d.update([], now: 50) == nil)
    #expect(d.update([], now: 109) == nil)
    #expect(d.update([], now: 110) == .meetingEnded)
    #expect(!d.isInMeeting)
}

@Test func secondAppStartingMicIsANewMeetingEvenWhileFirstStillHoldsIt() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99, config: DetectorConfig(startAfterSeconds: 3, stopAfterSeconds: 60))
    let arc = proc(10, "company.thebrowser.browser.helper", input: true)
    let lark = proc(20, "com.larksuite.larkApp.helper", input: true)
    #expect(d.update([arc], now: 0) == nil)
    #expect(d.update([arc], now: 3) == .meetingStarted(bundleID: "company.thebrowser.browser.helper"))
    #expect(d.update([arc, lark], now: 100) == nil)
    #expect(d.update([arc, lark], now: 103) == .meetingStarted(bundleID: "com.larksuite.larkApp.helper"))
    #expect(d.update([arc, lark], now: 200) == nil)   // no repeat while both stay active
    #expect(d.update([], now: 300) == nil)
    #expect(d.update([], now: 360) == .meetingEnded)
}

@Test func sameAppHelperChurnIsNotANewMeeting() {
    let d = MeetingDetector(matcher: matcher, ownPID: 99, config: DetectorConfig(startAfterSeconds: 0, stopAfterSeconds: 60))
    #expect(d.update([proc(10, "company.thebrowser.browser.helper", input: true)], now: 0) != nil)
    #expect(d.update([proc(11, "company.thebrowser.Browser", input: true)], now: 5) == nil)
}

@Test func catalogMatcherFollowsTheEnabledApps() {
    let helper = AudioProcessSnapshot(objectID: 1, pid: 10, bundleID: "com.google.Chrome.helper",
                                      executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper",
                                      isRunningInput: true, isRunningOutput: false)
    #expect(MeetingAppCatalog.matcher(enabled: ["chrome"]).matches(helper))
    #expect(!MeetingAppCatalog.matcher(enabled: ["arc", "lark"]).matches(helper))
    #expect(!MeetingAppCatalog.matcher(enabled: []).matches(helper))
    #expect(!MeetingAppCatalog.matcher(enabled: ["tidak-ada"]).matches(helper))
    let zoom = AudioProcessSnapshot(objectID: 2, pid: 11, bundleID: "", executablePath: "/Applications/zoom.us.app/Contents/MacOS/zoom.us",
                                    isRunningInput: true, isRunningOutput: true)
    #expect(MeetingAppCatalog.matcher(enabled: ["zoom"]).matches(zoom) && BundleMatcher.appLabel(for: zoom) == "zoom")
}

@Test func catalogLabelsAndDefaults() {
    #expect(BundleMatcher.appLabel(for: "com.google.Chrome") == "chrome" && BundleMatcher.appLabel(for: "us.zoom.xos") == "zoom")
    #expect(BundleMatcher.appLabel(for: "company.thebrowser.Browser") == "arc" && BundleMatcher.appLabel(for: "com.example") == "example")
    #expect(Set(MeetingAppCatalog.all.map(\.id)).count == MeetingAppCatalog.all.count)
    #expect(MeetingAppCatalog.all.filter(\.verified).map(\.id) == ["arc", "lark"])
    #expect(AppSettings.defaultApps == ["arc", "lark"])
}
