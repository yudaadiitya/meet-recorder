import Foundation
import Testing
@testable import RecorderCore

private let rate = 16_000

private func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
    (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 0.2) }
}

private func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0.0005, count: Int(seconds * Double(rate))) }

@Test func aPhraseIsCutAtThePauseAfterIt() {
    var chunker = LiveChunker(sampleRate: rate)
    var chunks = chunker.feed(quiet(1), at: 0)
    #expect(chunks.isEmpty)                                          // silence alone is never sent
    chunks = chunker.feed(tone(2), at: 1)
    #expect(chunks.isEmpty)                                          // still talking
    chunks = chunker.feed(quiet(0.8), at: 3)
    #expect(chunks.count == 1)
    let chunk = chunks[0]
    #expect(abs(chunk.start - 1) < 0.35 && chunk.samples.count >= 2 * rate && chunk.samples.count < Int(3.2 * Double(rate)))
}

@Test func longSpeechIsCutEveryFewSecondsSoTextKeepsComing() {
    var chunker = LiveChunker(sampleRate: rate, maxSeconds: 6)
    var all: [LiveChunk] = []
    var t = 0.0
    for _ in 0..<15 { all += chunker.feed(tone(1), at: t); t += 1 }     // 15 s without a pause
    #expect(all.count == 2 && all.allSatisfy { $0.samples.count <= 6 * rate + rate / 2 })
    #expect(abs(all[1].start - 6) < 0.6)
}

@Test func coughsAndClicksAreNotSent() {
    var chunker = LiveChunker(sampleRate: rate)
    var chunks = chunker.feed(quiet(1), at: 0)
    chunks += chunker.feed(tone(0.2), at: 1)
    chunks += chunker.feed(quiet(1.5), at: 1.2)
    #expect(chunks.isEmpty)
    #expect(chunker.flush().isEmpty)
}

@Test func flushSendsWhatIsLeftWhenRecordingStops() {
    var chunker = LiveChunker(sampleRate: rate)
    _ = chunker.feed(tone(1.5), at: 0)
    #expect(chunker.flush().count == 1 && chunker.flush().isEmpty)
}

@Test func liveTextCleanup() {
    #expect(LiveText.clean(" Yang atas, Hartono Basuki, ditambahin.\n") == "Yang atas, Hartono Basuki, ditambahin.")
    #expect(LiveText.clean("[BLANK_AUDIO]") == nil && LiveText.clean(" (musik) ") == nil && LiveText.clean("   ") == nil)
    #expect(LiveText.clean("Terima kasih.") == nil)                  // the classic hallucination on near-silence
    #expect(LiveText.isEcho("oke kita mulai rapatnya sekarang", of: ["Oke, kita mulai rapatnya sekarang ya."]))
    #expect(!LiveText.isEcho("saya setuju dengan itu", of: ["Oke, kita mulai rapatnya sekarang ya."]))
}

@Test func anEchoThatArrivedFirstIsRemovedWhenTheRealLineComes() {
    var lines: [(speaker: String, text: String)] = [("Peserta", "Lanjut ke topik berikutnya."), ("Saya", "Selamat pagi semua."),
                                                    ("Saya", "Saya mau tanya soal deadline.")]
    lines = LiveText.dropEchoes(of: "Selamat pagi semua, kita mulai rapat mingguan hari ini.", in: lines)
    #expect(lines.map(\.text) == ["Lanjut ke topik berikutnya.", "Saya mau tanya soal deadline."])
}

@Test func micChunkOverlappingParticipantSpeechIsAnEcho() {
    var timeline = ActivityTimeline(sampleRate: rate)
    timeline.add(quiet(2), at: 0)
    timeline.add(tone(4), at: 2)                  // participants talk 2–6 s
    timeline.add(quiet(4), at: 6)
    #expect(timeline.activeFraction(from: 2.5, to: 5.5) > 0.9)   // the mic heard the speaker
    #expect(timeline.activeFraction(from: 7, to: 9.5) < 0.05)    // I spoke in a pause
    let partly = timeline.activeFraction(from: 5, to: 8)
    #expect(partly > 0.25 && partly < 0.45)
    timeline.forget(before: 100)
    #expect(timeline.activeFraction(from: 2, to: 6) == 0)
}
