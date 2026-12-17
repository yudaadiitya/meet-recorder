import AVFoundation
import CoreAudio
import Foundation
import RecorderCore

/// `system.caf` (meeting-app output = "Peserta") + `mic.caf` ("Saya") in the session folder.
/// A watchdog checks both tracks every 2 s: a track that stopped receiving audio is reconnected, and a track that
/// records only digital silence is reported (once) so the user can fix the device while the meeting is still on.
public final class DualTrackCapture: CaptureControl {
    private let matcher: BundleMatcher
    private let ownPID: Int32
    private let voiceProcessing: Bool
    private var tap: SystemAudioTapRecorder?
    private var mic: MicRecorder?
    private var targets: [AudioObjectID] = []
    /// No meeting app was making sound at the start (e.g. a manual recording): follow every app that plays sound.
    private var followAllOutput = false
    private var watchdog: Timer?
    private var lastRestart: [String: Date] = [:]
    private var warned: [String: TimeInterval] = [:]   // track → when the silence warning was shown
    public var onError: ((String) -> Void)?
    /// A track records only silence: the user should check the device while the meeting is still on.
    public var onWarning: ((String) -> Void)?
    /// A track was reconnected after a device change (informational).
    public var onNotice: ((String) -> Void)?
    /// Every silent track has sound again.
    public var onRecovered: (() -> Void)?

    public init(matcher: BundleMatcher, ownPID: Int32, voiceProcessing: Bool) {
        self.matcher = matcher
        self.ownPID = ownPID
        self.voiceProcessing = voiceProcessing
    }

    public func start(sessionDir: URL) throws {
        let snapshots = try CoreAudioProcessList.snapshot()
        targets = matcher.targetObjectIDs(snapshots, excludingPID: ownPID)
        followAllOutput = targets.isEmpty
        if followAllOutput { targets = Self.playing(snapshots, excludingPID: ownPID) }
        let tap = SystemAudioTapRecorder(processObjectIDs: targets)
        tap.onRestart = { [weak self] in self?.onNotice?($0) }
        try tap.start(writingTo: sessionDir.appendingPathComponent("system.caf"))
        let mic = MicRecorder(voiceProcessing: voiceProcessing)
        mic.onRestart = { [weak self] in self?.onNotice?($0) }
        do {
            try mic.start(writingTo: sessionDir.appendingPathComponent("mic.caf"))
        } catch {
            tap.stop()
            throw error
        }
        self.tap = tap
        self.mic = mic
        warned = [:]
        lastRestart = [:]
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.checkTracks() }
    }

    public func refreshTargets(_ snapshots: [AudioProcessSnapshot]) {
        guard let tap else { return }
        let next = followAllOutput
            ? Array(Set(targets).union(Self.playing(snapshots, excludingPID: ownPID))).filter { id in snapshots.contains { $0.objectID == id } }.sorted()
            : matcher.targetObjectIDs(snapshots, excludingPID: ownPID)
        guard !next.isEmpty, next != targets else { return }
        do {
            try tap.updateTargets(next)
            targets = next
        } catch {
            onError?(L("Gagal memperbarui target tap: \(String(describing: error))"))
        }
    }

    public func stop() {
        watchdog?.invalidate()
        watchdog = nil
        tap?.stop()
        mic?.stop()
        tap = nil
        mic = nil
        targets = []
    }

    /// Live captions: every buffer of both tracks ("Saya" = mic, "Peserta" = meeting audio). nil stops it.
    public func setLiveSink(_ sink: ((String, AVAudioPCMBuffer) -> Void)?) {
        mic?.setSink(sink.map { forward in { forward("Saya", $0) } })
        tap?.setSink(sink.map { forward in { forward("Peserta", $0) } })
    }

    public var isRecording: Bool { tap != nil }

    /// Processes currently playing sound, except MeetRecorder itself.
    static func playing(_ snapshots: [AudioProcessSnapshot], excludingPID ownPID: Int32) -> [AudioObjectID] {
        snapshots.filter { $0.isRunningOutput && $0.pid != ownPID }.map(\.objectID).sorted()
    }

    /// Self-test: behave as if both devices just changed.
    public func simulateDeviceChange() {
        mic?.restart(reason: "uji: mikrofon disambung ulang")
        tap?.restart(reason: "uji: audio peserta disambung ulang")
    }

    private func checkTracks() {
        check("mic", label: L("Mikrofon Anda"), status: mic?.status, heard: { [weak self] in self?.mic?.heardSound(since: $0) ?? false }) {
            [weak self] in self?.mic?.restart(reason: $0)
        }
        check("system", label: L("Suara peserta"), status: tap?.status, heard: { [weak self] in self?.tap?.heardSound(since: $0) ?? false }) {
            [weak self] in self?.tap?.restart(reason: $0)
        }
    }

    private func check(_ key: String, label: String, status: TrackHealth.Status?, heard: (TimeInterval) -> Bool,
                       restart: (String) -> Void) {
        guard let status else { return }
        if let since = warned[key] {
            // Silent track: recovered only once real sound arrives (a reconnect alone resets the timers).
            if heard(since) {
                warned[key] = nil
                if warned.isEmpty { onRecovered?() }
            }
            if status == .stalled { reconnect(key, L("\(label) terputus — rekaman disambung ulang"), restart) }
            return
        }
        switch status {
        case .ok: return
        case .stalled:
            reconnect(key, L("\(label) terputus — rekaman disambung ulang"), restart)
        case .silent:
            warned[key] = Date().timeIntervalSince1970
            onWarning?(L("\(label) tidak terekam (senyap). Cek perangkat audio — headset Bluetooth atau mikrofon iPhone bisa jadi penyebabnya."))
            reconnect(key, "", restart)       // one quiet retry on the current device
        }
    }

    /// At most one reconnect per 10 s per track, so a device that keeps failing doesn't loop.
    private func reconnect(_ key: String, _ reason: String, _ restart: (String) -> Void) {
        guard Date().timeIntervalSince(lastRestart[key] ?? .distantPast) > 10 else { return }
        lastRestart[key] = Date()
        restart(reason)
    }
}
