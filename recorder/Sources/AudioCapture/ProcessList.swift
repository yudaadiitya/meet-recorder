import CoreAudio
import Darwin
import RecorderCore

public enum CoreAudioProcessList {
    /// Every process Core Audio knows about, with per-process mic/speaker activity (macOS 14.4+).
    public static func snapshot() throws -> [AudioProcessSnapshot] {
        let ids: [AudioObjectID] = try AudioObjectID.systemObject.readArray(
            kAudioHardwarePropertyProcessObjectList, default: AudioObjectID(kAudioObjectUnknown))
        return ids.compactMap { id in
            guard let pid: pid_t = try? id.read(kAudioProcessPropertyPID, default: -1), pid > 0 else { return nil }
            let bundleID = (try? id.readString(kAudioProcessPropertyBundleID)) ?? ""
            let input: UInt32 = (try? id.read(kAudioProcessPropertyIsRunningInput, default: 0)) ?? 0
            let output: UInt32 = (try? id.read(kAudioProcessPropertyIsRunningOutput, default: 0)) ?? 0
            return AudioProcessSnapshot(objectID: id, pid: pid, bundleID: bundleID, executablePath: executablePath(pid),
                                        isRunningInput: input != 0, isRunningOutput: output != 0)
        }
    }

    static func executablePath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : ""
    }
}
