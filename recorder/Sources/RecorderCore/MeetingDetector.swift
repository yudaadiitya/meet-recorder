import Foundation

public enum DetectorEvent: Equatable, Sendable {
    case meetingStarted(bundleID: String)
    case meetingEnded
}

public struct DetectorConfig: Sendable {
    /// Mic must be held by a meeting app this long before we call it a meeting.
    public var startAfterSeconds: Double
    /// Mic must be released this long before we call the meeting over (survives mute/unmute).
    public var stopAfterSeconds: Double

    public init(startAfterSeconds: Double = 3, stopAfterSeconds: Double = 60) {
        self.startAfterSeconds = startAfterSeconds
        self.stopAfterSeconds = stopAfterSeconds
    }
}

/// Per-process mic detection, tracked per app (arc, lark). Our own process is excluded so our recorder
/// never keeps a meeting "alive". A second app starting its mic is a new meeting even if the first app
/// still holds the mic (e.g. a Meet tab left open in Arc while a Lark call starts).
public final class MeetingDetector {
    private let matcher: BundleMatcher
    private let ownPID: Int32
    private let config: DetectorConfig
    private var inputSince: [String: Double] = [:]   // app label -> first second seen, not yet announced
    private var idleSince: [String: Double] = [:]    // announced app label -> first second without mic
    private var announced: Set<String> = []
    public var isInMeeting: Bool { !announced.isEmpty }

    public init(matcher: BundleMatcher, ownPID: Int32, config: DetectorConfig = DetectorConfig()) {
        self.matcher = matcher
        self.ownPID = ownPID
        self.config = config
    }

    public func update(_ snapshots: [AudioProcessSnapshot], now: Double) -> DetectorEvent? {
        var active: [String: String] = [:]   // app label -> a bundle ID holding the mic
        for p in snapshots where p.pid != ownPID && p.isRunningInput && matcher.matches(p) {
            let label = BundleMatcher.appLabel(for: p)
            if active[label] == nil { active[label] = p.bundleID }
        }
        for label in Array(inputSince.keys) where active[label] == nil {
            inputSince[label] = nil   // a blip, not a meeting
        }

        let wasInMeeting = isInMeeting
        for label in Array(announced) {
            if active[label] != nil {
                idleSince[label] = nil
                continue
            }
            let since = idleSince[label] ?? now
            idleSince[label] = since
            if now - since >= config.stopAfterSeconds {
                announced.remove(label)
                idleSince[label] = nil
            }
        }
        if wasInMeeting && !isInMeeting { return .meetingEnded }

        for label in active.keys.sorted() where !announced.contains(label) {
            let since = inputSince[label] ?? now
            inputSince[label] = since
            if now - since >= config.startAfterSeconds {
                announced.insert(label)
                inputSince[label] = nil
                return .meetingStarted(bundleID: active[label]!)
            }
        }
        return nil
    }
}
