import Foundation

/// An app whose call audio MeetRecorder can record. `verified` = tried on a real meeting by the author;
/// the others use the apps' documented bundle ids and are marked "belum diuji" in Settings.
public struct MeetingApp: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    /// The app's own bundle id (to see whether it is installed).
    public let bundleID: String
    public let bundlePrefixes: [String]
    public let pathFragments: [String]
    public let verified: Bool
    public let isBrowser: Bool

    init(_ id: String, _ name: String, _ bundleID: String, prefixes: [String]? = nil, paths: [String],
         verified: Bool = false, browser: Bool = false) {
        self.id = id
        self.name = name
        self.bundleID = bundleID
        bundlePrefixes = (prefixes ?? [bundleID]).map { $0.lowercased() }
        pathFragments = paths
        self.verified = verified
        isBrowser = browser
    }
}

/// Apps whose call audio MeetRecorder can record. `verified` = tried on a real meeting; the others use the apps'
/// documented bundle ids. Any other app can be added by bundle id (`detect_apps` then holds the bundle id itself).
public enum MeetingAppCatalog {
    public static let all: [MeetingApp] = [
        // Browsers (Google Meet, Teams/Zoom on the web, …)
        MeetingApp("arc", "Arc", "company.thebrowser.Browser", paths: ["/Arc.app/"], verified: true, browser: true),
        MeetingApp("chrome", "Google Chrome", "com.google.Chrome", paths: ["/Google Chrome.app/"], browser: true),
        // Safari plays call audio from the shared WebKit GPU process.
        MeetingApp("safari", "Safari", "com.apple.Safari", prefixes: ["com.apple.Safari", "com.apple.WebKit.GPU"],
                   paths: ["/Safari.app/", "/Safari Technology Preview.app/"], browser: true),
        MeetingApp("firefox", "Firefox", "org.mozilla.firefox", prefixes: ["org.mozilla.firefox", "org.mozilla.plugincontainer"],
                   paths: ["/Firefox.app/"], browser: true),
        MeetingApp("edge", "Microsoft Edge", "com.microsoft.edgemac", paths: ["/Microsoft Edge.app/"], browser: true),
        MeetingApp("brave", "Brave", "com.brave.Browser", paths: ["/Brave Browser.app/"], browser: true),
        MeetingApp("vivaldi", "Vivaldi", "com.vivaldi.Vivaldi", paths: ["/Vivaldi.app/"], browser: true),
        MeetingApp("opera", "Opera", "com.operasoftware.Opera", paths: ["/Opera.app/"], browser: true),
        MeetingApp("orion", "Orion", "com.kagi.kagimacOS", paths: ["/Orion.app/"], browser: true),
        MeetingApp("zen", "Zen", "app.zen-browser.zen", paths: ["/Zen.app/", "/Zen Browser.app/"], browser: true),
        MeetingApp("dia", "Dia", "company.thebrowser.dia", paths: ["/Dia.app/"], browser: true),
        // Meeting apps
        MeetingApp("lark", "Lark", "com.larksuite.larkApp", prefixes: ["com.larksuite", "com.bytedance"],
                   paths: ["/LarkSuite.app/", "/Lark.app/"], verified: true),
        MeetingApp("zoom", "Zoom", "us.zoom.xos", paths: ["/zoom.us.app/"]),
        MeetingApp("teams", "Microsoft Teams", "com.microsoft.teams2", prefixes: ["com.microsoft.teams"],
                   paths: ["/Microsoft Teams.app/", "/Microsoft Teams (work or school).app/"]),
        MeetingApp("webex", "Webex", "Cisco-Systems.Spark", paths: ["/Webex.app/"]),
        MeetingApp("slack", "Slack (huddle)", "com.tinyspeck.slackmacgap", paths: ["/Slack.app/"]),
        MeetingApp("discord", "Discord", "com.hnc.Discord", paths: ["/Discord.app/"]),
    ]

    /// Catalog apps installed on this Mac (`isInstalled` takes a bundle id).
    public static func installed(_ isInstalled: (String) -> Bool) -> [MeetingApp] {
        all.filter { isInstalled($0.bundleID) }
    }

    /// First-run choice: the default browser plus every installed meeting app (not every browser).
    public static func suggested(defaultBrowser: String?, isInstalled: (String) -> Bool) -> [String] {
        var ids: [String] = []
        if let browser = defaultBrowser {
            ids.append(app(forBundleID: browser)?.id ?? browser)
        }
        ids += installed(isInstalled).filter { !$0.isBrowser && !ids.contains($0.id) }.map(\.id)
        return ids
    }

    /// The matcher for the chosen apps. An id that is not in the catalog is a bundle id added by the user;
    /// `customNames` (bundle id → app name) lets helper processes without a bundle id match by path.
    public static func matcher(enabled ids: [String], customNames: [String: String] = [:]) -> BundleMatcher {
        let apps = all.filter { ids.contains($0.id) }
        let custom = ids.filter { id in !all.contains { $0.id == id } }
        return BundleMatcher(bundlePrefixes: apps.flatMap(\.bundlePrefixes) + custom,
                             pathFragments: apps.flatMap(\.pathFragments) + custom.compactMap { customNames[$0].map { "/\($0).app/" } })
    }

    public static func app(forBundleID bundleID: String) -> MeetingApp? {
        let id = bundleID.lowercased()
        return all.first { app in app.bundlePrefixes.contains { id.hasPrefix($0) } }
    }

    public static func app(forExecutablePath path: String) -> MeetingApp? {
        all.first { app in app.pathFragments.contains { path.contains($0) } }
    }

    /// Short label for an app outside the catalog: "com.vivaldi.Vivaldi" → "vivaldi".
    public static func label(forUnknownBundleID bundleID: String) -> String {
        let parts = bundleID.lowercased().split(separator: ".").map(String.init)
            .filter { !["helper", "renderer", "gpu", "plugin", "app"].contains($0) }
        let word = (parts.last ?? "app").filter { $0.isLetter || $0.isNumber }
        return word.isEmpty ? "app" : word
    }
}
