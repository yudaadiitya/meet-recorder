import Foundation

/// One Core Audio process object, as seen at a single poll.
public struct AudioProcessSnapshot: Equatable, Sendable {
    public let objectID: UInt32
    public let pid: Int32
    public let bundleID: String
    public let executablePath: String
    public let isRunningInput: Bool
    public let isRunningOutput: Bool

    public init(objectID: UInt32, pid: Int32, bundleID: String, executablePath: String,
                isRunningInput: Bool, isRunningOutput: Bool) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.executablePath = executablePath
        self.isRunningInput = isRunningInput
        self.isRunningOutput = isRunningOutput
    }
}

/// Decides whether a process belongs to one of the enabled meeting apps, including helper processes.
public struct BundleMatcher: Sendable {
    public let bundlePrefixes: [String]
    public let pathFragments: [String]

    public init(bundlePrefixes: [String], pathFragments: [String]) {
        self.bundlePrefixes = bundlePrefixes.map { $0.lowercased() }
        self.pathFragments = pathFragments
    }

    public func matches(_ process: AudioProcessSnapshot) -> Bool {
        let id = process.bundleID.lowercased()
        if !id.isEmpty, bundlePrefixes.contains(where: { id.hasPrefix($0) }) { return true }
        return pathFragments.contains { process.executablePath.contains($0) }
    }

    /// Process objects the system-audio tap should include.
    public func targetObjectIDs(_ snapshots: [AudioProcessSnapshot], excludingPID ownPID: Int32) -> [UInt32] {
        snapshots
            .filter { $0.pid != ownPID && matches($0) }
            .map(\.objectID)
            .sorted()
    }

    /// Label for a process, falling back to its executable path when Core Audio has no bundle ID.
    public static func appLabel(for process: AudioProcessSnapshot) -> String {
        if !process.bundleID.isEmpty { return appLabel(for: process.bundleID) }
        return MeetingAppCatalog.app(forExecutablePath: process.executablePath)?.id ?? "app"
    }

    /// Short label used in session ids and notifications ("arc", "lark", "chrome", …).
    public static func appLabel(for bundleID: String) -> String {
        MeetingAppCatalog.app(forBundleID: bundleID)?.id ?? MeetingAppCatalog.label(forUnknownBundleID: bundleID)
    }
}
