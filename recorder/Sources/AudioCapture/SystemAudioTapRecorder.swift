import AVFoundation
import CoreAudio
import RecorderCore

/// Records the mixed output of the target processes (the meeting app, or every app playing sound) via a Core Audio process
/// tap into a PCM .caf file. When the output device changes (Bluetooth headset reconnects, sound moves to the
/// speakers) the aggregate device behind the tap dies; the recorder rebuilds it and keeps writing the same file.
public final class SystemAudioTapRecorder {
    private var processes: [AudioObjectID]
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapDescription: CATapDescription?
    private var writer: TrackWriter?
    private let queue = DispatchQueue(label: "meetrec.system-tap", qos: .userInitiated)
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var pendingRestart: DispatchWorkItem?
    var onRestart: ((String) -> Void)?

    public init(processObjectIDs: [AudioObjectID]) {
        processes = processObjectIDs
    }

    public func start(writingTo url: URL) throws {
        let format = try build()
        writer = try TrackWriter(url: url, firstFormat: format)
        try startIO()
        listenForDeviceChanges()
    }

    /// Meeting-app helper processes can appear mid-call; point the running tap at the new set.
    public func updateTargets(_ processObjectIDs: [AudioObjectID]) throws {
        guard let tapDescription, tapID != kAudioObjectUnknown else { return }
        processes = processObjectIDs
        tapDescription.processes = processObjectIDs
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var description = tapDescription
        try withUnsafeMutablePointer(to: &description) { ptr in
            try check(AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), ptr),
                      "update tap description")
        }
    }

    /// Rebuild tap + aggregate on the current output device; the gap becomes silence in the file.
    public func restart(reason: String) {
        guard writer != nil else { return }
        destroyDevices()
        writer?.restarted()
        do {
            _ = try build()
            try startIO()
            if !reason.isEmpty { onRestart?(reason) }
        } catch {
            onRestart?(L("\(reason) — audio peserta belum tersedia (\(String(describing: error))), dicoba lagi"))
        }
    }

    var status: TrackHealth.Status { writer?.status() ?? .ok }
    func setSink(_ sink: ((AVAudioPCMBuffer) -> Void)?) { writer?.setSink(sink) }
    func heardSound(since time: TimeInterval) -> Bool { writer?.heardSound(since: time) ?? false }

    public func stop() {
        if let deviceListener {
            for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
                var addr = Self.address(selector)
                AudioObjectRemovePropertyListenerBlock(AudioObjectID.systemObject, &addr, .main, deviceListener)
            }
        }
        deviceListener = nil
        pendingRestart?.cancel()
        destroyDevices()
        queue.sync { writer?.finish() }
        writer = nil
    }

    // MARK: - private

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// Creates the tap and its aggregate device; returns the tap's stream format.
    private func build() throws -> AVAudioFormat {
        // A global tap (stereoGlobalTapButExcludeProcesses) delivered only silence in testing (2026-10-12), so
        // "everything" is done by targeting every process that plays sound (see DualTrackCapture).
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.uuid = UUID()
        description.name = "MeetRecorder system tap"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        tapDescription = description
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")

        let outputDevice: AudioDeviceID = try AudioObjectID.systemObject.read(
            kAudioHardwarePropertyDefaultSystemOutputDevice, default: AudioDeviceID(kAudioObjectUnknown))
        let outputUID = try outputDevice.readString(kAudioDevicePropertyDeviceUID)
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MeetRecorder Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                              kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "AudioHardwareCreateAggregateDevice")
        var streamDescription: AudioStreamBasicDescription = try tapID.read(kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw CoreAudioError(status: -1, operation: "AVAudioFormat dari format tap")
        }
        return format
    }

    private func startIO() throws {
        var streamDescription: AudioStreamBasicDescription = try tapID.read(kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        guard let format = AVAudioFormat(streamDescription: &streamDescription) else {
            throw CoreAudioError(status: -1, operation: "AVAudioFormat dari format tap")
        }
        let writer = self.writer
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) { _, inputData, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inputData, deallocator: nil) else { return }
            writer?.write(buffer)
        }, "AudioDeviceCreateIOProcIDWithBlock")
        try check(AudioDeviceStart(aggregateID, ioProcID), "AudioDeviceStart")
    }

    private func destroyDevices() {
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            ioProcID = nil
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func listenForDeviceChanges() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Several properties change together during a switch: rebuild once, after things settle.
            guard let self else { return }
            self.pendingRestart?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.restart(reason: L("Perangkat suara berubah — rekaman disambung ulang")) }
            self.pendingRestart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
        }
        for selector in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultSystemOutputDevice] {
            var addr = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID.systemObject, &addr, .main, listener)
        }
        deviceListener = listener
    }
}

/// 16-bit PCM in a CAF container: no encoder, and a crash leaves a readable file.
func pcmFileSettings(_ format: AVAudioFormat) -> [String: Any] {
    [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: format.sampleRate,
        AVNumberOfChannelsKey: format.channelCount,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
    ]
}
