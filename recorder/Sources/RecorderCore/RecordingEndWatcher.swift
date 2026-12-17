import Foundation

/// Ends a recording once the call is over, so nobody has to remember to stop it: when every meeting app that was in
/// the call has let go of the mic for `stopAfterSeconds` (long enough to survive mute/unmute). Unlike the detector it
/// watches every known meeting app and browser, not only the ones ticked for detection, so a recording started by
/// hand still stops. A recording during which no meeting app ever used the mic (an in-person meeting) never ends here.
public final class RecordingEndWatcher {
    private let matcher: BundleMatcher
    private let ownPID: Int32
    private let stopAfterSeconds: Double
    private var lastApp: String?
    private var idleSince: Double?

    public init(matcher: BundleMatcher, ownPID: Int32, stopAfterSeconds: Double = 60) {
        self.matcher = matcher
        self.ownPID = ownPID
        self.stopAfterSeconds = stopAfterSeconds
    }

    public func reset() {
        lastApp = nil
        idleSince = nil
    }

    /// The label of the app whose call ended, once; nil otherwise.
    public func update(_ snapshots: [AudioProcessSnapshot], now: Double) -> String? {
        if let p = snapshots.first(where: { $0.pid != ownPID && $0.isRunningInput && matcher.matches($0) }) {
            lastApp = BundleMatcher.appLabel(for: p)
            idleSince = nil
            return nil
        }
        guard let app = lastApp else { return nil }
        let since = idleSince ?? now
        idleSince = since
        guard now - since >= stopAfterSeconds else { return nil }
        reset()
        return app
    }
}
