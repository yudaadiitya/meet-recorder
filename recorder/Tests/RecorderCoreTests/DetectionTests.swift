import Foundation
import Testing
@testable import RecorderCore

@Test func onlyInstalledAppsAreOfferedAndTheDefaultBrowserIsSuggested() {
    let installed: Set<String> = ["com.google.Chrome", "com.larksuite.larkApp", "us.zoom.xos", "com.apple.Safari"]
    let offered = MeetingAppCatalog.installed { installed.contains($0) }
    #expect(offered.map(\.id) == ["chrome", "safari", "lark", "zoom"])
    let suggested = MeetingAppCatalog.suggested(defaultBrowser: "com.google.Chrome") { installed.contains($0) }
    #expect(suggested == ["chrome", "lark", "zoom"])                          // default browser + meeting apps, not Safari
    let unknownBrowser = MeetingAppCatalog.suggested(defaultBrowser: "com.vivaldi.Vivaldi") { installed.contains($0) || $0 == "com.vivaldi.Vivaldi" }
    #expect(unknownBrowser.first == "vivaldi")
    let custom = MeetingAppCatalog.suggested(defaultBrowser: "org.example.Browser") { _ in false }
    #expect(custom == ["org.example.Browser"])                               // not in the catalog: kept as a bundle id
}

@Test func customAppsMatchByBundleIdAndAppName() {
    let matcher = MeetingAppCatalog.matcher(enabled: ["org.example.Browser"], customNames: ["org.example.Browser": "Example Browser"])
    let helper = AudioProcessSnapshot(objectID: 1, pid: 2, bundleID: "org.example.Browser.helper", executablePath: "/x",
                                      isRunningInput: true, isRunningOutput: false)
    let noBundle = AudioProcessSnapshot(objectID: 2, pid: 3, bundleID: "",
                                        executablePath: "/Applications/Example Browser.app/Contents/MacOS/Helper",
                                        isRunningInput: true, isRunningOutput: false)
    #expect(matcher.matches(helper) && matcher.matches(noBundle))
    #expect(BundleMatcher.appLabel(for: "org.example.Browser.helper") == "browser")
    #expect(BundleMatcher.appLabel(for: "com.vivaldi.Vivaldi") == "vivaldi")
}

@Test func arcAndDiaAreTwoDifferentApps() {
    #expect(BundleMatcher.appLabel(for: "company.thebrowser.Browser") == "arc")
    #expect(BundleMatcher.appLabel(for: "company.thebrowser.dia") == "dia")
    #expect(!MeetingAppCatalog.matcher(enabled: ["arc"]).matches(
        AudioProcessSnapshot(objectID: 1, pid: 2, bundleID: "company.thebrowser.dia.helper", executablePath: "/x",
                             isRunningInput: true, isRunningOutput: false)))
}

@Test func settingsKnowWhetherTheAppsWereChosen() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-det-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(#"{"schema":"meetrec.settings.v1","detect_apps":["arc"],"detect_confirmed":true}"#.utf8)
        .write(to: dir.appendingPathComponent("settings.json"))
    #expect(AppSettings.load(from: dir).detectConfirmed)
    #expect(!AppSettings().detectConfirmed)
}
