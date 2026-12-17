import Foundation

/// Frames written vs. wall time for one track. After a device switch the recorder reconnects; the missing time
/// is written as silence so the mic and participant tracks keep the same timeline (the echo gate needs that).
public struct TrackClock: Sendable {
    public let sampleRate: Double
    public let startedAt: TimeInterval
    public private(set) var framesWritten: Int64 = 0
    /// Gaps shorter than this are buffer jitter, not a reconnect.
    public let tolerance: TimeInterval

    public init(sampleRate: Double, startedAt: TimeInterval, tolerance: TimeInterval = 1) {
        self.sampleRate = sampleRate
        self.startedAt = startedAt
        self.tolerance = tolerance
    }

    public mutating func wrote(frames: Int64) { framesWritten += frames }

    public var seconds: Double { Double(framesWritten) / sampleRate }

    /// Frames of silence to write before the next buffer so the file length matches the wall clock.
    public func silenceToPad(now: TimeInterval) -> Int64 {
        let expected = (now - startedAt) * sampleRate
        let missing = expected - Double(framesWritten)
        return missing > tolerance * sampleRate ? Int64(missing) : 0
    }
}

/// Is a track actually receiving sound? `stalled` = no buffers (the device went away),
/// `silent` = buffers of digital zero (wrong device / route), both for longer than the limits.
public struct TrackHealth: Sendable {
    public enum Status: Equatable, Sendable { case ok, stalled, silent }

    public let stallAfter: TimeInterval
    public let silentAfter: TimeInterval
    private var since: TimeInterval
    private var lastBuffer: TimeInterval?
    private var lastSound: TimeInterval?
    private var lastSoundBeforeReset: TimeInterval?

    public init(startedAt: TimeInterval, stallAfter: TimeInterval = 3, silentAfter: TimeInterval = 20) {
        since = startedAt
        self.stallAfter = stallAfter
        self.silentAfter = silentAfter
    }

    /// Exact zeros from a dead route, not a quiet room (room tone is around −70 dBFS ≈ 0.0003).
    public static func isDigitalSilence(peak: Float) -> Bool { peak < 0.00003 }

    public mutating func received(at time: TimeInterval, peak: Float) {
        lastBuffer = time
        if !Self.isDigitalSilence(peak: peak) { lastSound = time }
    }

    /// Timers start over after a reconnect; what was actually heard is kept (see `heardSound`).
    public mutating func reset(at time: TimeInterval) {
        since = time
        lastBuffer = nil
        lastSoundBeforeReset = lastSound ?? lastSoundBeforeReset
        lastSound = nil
    }

    /// Real sound arrived after `time` (used to decide a silent track has recovered).
    public func heardSound(since time: TimeInterval) -> Bool {
        (lastSound ?? -.infinity) > time
    }

    public func status(now: TimeInterval) -> Status {
        if now - (lastBuffer ?? since) > stallAfter { return .stalled }
        if now - (lastSound ?? since) > silentAfter { return .silent }
        return .ok
    }
}
