import AppKit
import Foundation

/// Fixed settings for a single-user tool. Change here, rebuild.
public enum AppDefaults {
    public static let detector = DetectorConfig(startAfterSeconds: 3, stopAfterSeconds: 60)
    /// Decided by spike S3; the pipeline echo filter runs regardless.
    public static let micVoiceProcessing = false

    /// The shared build is "personal": no Hermes, no routine docs (Info.plist `MeetRecorderEdition`).
    public static let edition = Edition(infoValue: Bundle.main.object(forInfoDictionaryKey: "MeetRecorderEdition") as? String)

    /// Read once at launch (changes apply after a restart).
    public static let settings = AppSettings.load(from: stateDir)
    /// The apps ticked in Settings → Deteksi; before the user chose, the suggestion (default browser + meeting apps).
    public static let detectApps: [String] = settings.detectConfirmed ? settings.detectApps
        : MeetingAppCatalog.suggested(defaultBrowser: defaultBrowserBundleID, isInstalled: isInstalled)
    /// Every known meeting app and browser plus the ones added by hand: what ends a recording (RecordingEndWatcher).
    public static var endMatcher: BundleMatcher {
        let ids = MeetingAppCatalog.all.map(\.id) + detectApps
        return MeetingAppCatalog.matcher(enabled: ids, customNames: Dictionary(uniqueKeysWithValues: detectApps.compactMap { id in
            appName(bundleID: id).map { (id, $0) }
        }))
    }

    public static var matcher: BundleMatcher {
        MeetingAppCatalog.matcher(enabled: detectApps, customNames: Dictionary(uniqueKeysWithValues: detectApps.compactMap { id in
            appName(bundleID: id).map { (id, $0) }
        }))
    }

    public static func isInstalled(_ bundleID: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    public static var defaultBrowserBundleID: String? {
        guard let url = URL(string: "https://example.com"),
              let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        return Bundle(url: app)?.bundleIdentifier
    }

    /// "Vivaldi" for com.vivaldi.Vivaldi (from the installed app), nil if not installed.
    public static func appName(bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.deletingPathExtension().lastPathComponent
    }

    /// Worker state (jobs.sqlite, settings.json, lark.json, vocabulary.txt, locks) — same folder the Python worker uses.
    public static var stateDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MeetRecorder")
    }

    public static var internalSessionsRoot: URL { stateDir.appendingPathComponent("sessions") }
    public static var sessionRoots: [URL] { settings.sessionRoots(internalRoot: internalSessionsRoot) }
    public static var recordingRoot: URL { settings.recordingRoot(internalRoot: internalSessionsRoot) }
    /// The external disk is configured but not plugged in.
    public static var externalDiskMissing: Bool {
        guard let volume = settings.externalVolume else { return false }
        return !FileManager.default.fileExists(atPath: volume.path)
    }

    /// Per-user vocabulary (the worker seeds it from its bundled starter list).
    public static var vocabularyURL: URL { stateDir.appendingPathComponent("vocabulary.txt") }

    /// The Python worker the window calls (`uv run --project …`): settings override (developer checkout), else the
    /// copy bundled in the app, else a `worker/` folder found above the executable (`swift run` from a checkout).
    public static var workerProject: URL {
        if let override = settings.workerDir { return override }
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("worker"),
           fm.fileExists(atPath: bundled.appendingPathComponent("pyproject.toml").path) { return bundled }
        var dir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("worker")
            if fm.fileExists(atPath: candidate.appendingPathComponent("pyproject.toml").path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        return stateDir.appendingPathComponent("worker")   // not found: calls fail with a readable uv error
    }

    /// A worker inside the app bundle must not create its virtualenv there (it would break the code signature).
    public static var workerEnvironment: URL? {
        workerProject.path.hasPrefix(Bundle.main.bundlePath) ? stateDir.appendingPathComponent("venv") : nil
    }

    /// Bundled standalone CLI tools inside `MeetRecorder.app/Contents/Helpers` (uv, ffmpeg, whisper-cli, whisper-server).
    public static var bundledHelpersDir: URL? {
        let dir = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue ? dir : nil
    }

    public static var uvInstalled: Bool { FileManager.default.isExecutableFile(atPath: uvBinary.path) }

    public static var brewBinary: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static var uvBinary: URL {
        if let bundled = bundledHelpersDir?.appendingPathComponent("uv"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", home + "/.local/bin/uv", home + "/.cargo/bin/uv"]
        return URL(fileURLWithPath: candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0])
    }

    public static var whisperServerBinary: URL {
        if let bundled = bundledHelpersDir?.appendingPathComponent("whisper-server"),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let candidates = ["/opt/homebrew/bin/whisper-server", "/usr/local/bin/whisper-server"]
        return URL(fileURLWithPath: candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0])
    }
}
