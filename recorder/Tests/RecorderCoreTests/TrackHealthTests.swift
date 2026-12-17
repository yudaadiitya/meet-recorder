import Foundation
import Testing
@testable import RecorderCore

@Test func gapAfterAReconnectIsFilledSoBothTracksStayAligned() {
    var clock = TrackClock(sampleRate: 48_000, startedAt: 100)
    #expect(clock.silenceToPad(now: 100.5) == 0)            // nothing written yet, but under the tolerance
    clock.wrote(frames: 48_000 * 10)                          // 10 s of audio
    #expect(clock.silenceToPad(now: 110.1) == 0)             // small jitter is not a gap
    #expect(clock.silenceToPad(now: 113) == 48_000 * 3)      // device switch: 3 s missing
    clock.wrote(frames: 48_000 * 3)
    #expect(clock.silenceToPad(now: 113) == 0 && clock.seconds == 13)
}

@Test func healthTellsStalledFromSilentFromFine() {
    var health = TrackHealth(startedAt: 0, stallAfter: 3, silentAfter: 20)
    #expect(health.status(now: 2) == .ok)                     // just started
    #expect(health.status(now: 4) == .stalled)                // no buffers at all
    health.received(at: 4, peak: 0)
    #expect(health.status(now: 15) == .stalled)               // nothing since 4 s
    for t in stride(from: 5.0, through: 21, by: 1) { health.received(at: t, peak: 0) }
    #expect(health.status(now: 21) == .silent)                // buffers, but digital zero for > 20 s
    health.received(at: 22, peak: 0.02)
    #expect(health.status(now: 22.5) == .ok)
    health.reset(at: 30)                                      // after a restart the timers start over
    #expect(health.status(now: 31) == .ok && health.status(now: 34) == .stalled)
}

@Test func quietButRealSoundIsNotSilence() {
    var health = TrackHealth(startedAt: 0, stallAfter: 3, silentAfter: 20)
    for t in stride(from: 0.5, through: 40, by: 0.5) { health.received(at: t, peak: 0.0004) }   // ~ −68 dBFS room tone
    #expect(health.status(now: 40) == .ok)
    #expect(TrackHealth.isDigitalSilence(peak: 0.00001) && !TrackHealth.isDigitalSilence(peak: 0.0004))
}

@Test func recoveryNeedsRealSoundNotJustARestart() {
    var health = TrackHealth(startedAt: 0, stallAfter: 3, silentAfter: 20)
    for t in stride(from: 1.0, through: 21, by: 1) { health.received(at: t, peak: 0) }
    #expect(health.status(now: 21) == .silent && !health.heardSound(since: 0))
    health.reset(at: 22)                                   // reconnect: timers start over, status looks fine again…
    health.received(at: 23, peak: 0)
    #expect(health.status(now: 23) == .ok && !health.heardSound(since: 21))   // …but nothing was heard
    health.received(at: 24, peak: 0.05)
    #expect(health.heardSound(since: 21))
}
