import RecorderCore
import CoreAudio
import Foundation

public struct CoreAudioError: Error, CustomStringConvertible {
    public let status: OSStatus
    public let operation: String
    public var description: String { L("\(operation) gagal (OSStatus \(status))") }
}

func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw CoreAudioError(status: status, operation: operation) }
}

extension AudioObjectID {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    func read<T>(_ selector: AudioObjectPropertySelector, default value: T) throws -> T {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        var result = value
        try withUnsafeMutablePointer(to: &result) { ptr in
            try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, ptr), "read \(selector)")
        }
        return result
    }

    func readArray<T>(_ selector: AudioObjectPropertySelector, default value: T) throws -> [T] {
        var addr = address(selector)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size), "size \(selector)")
        var items = [T](repeating: value, count: Int(size) / MemoryLayout<T>.stride)
        try items.withUnsafeMutableBytes { buffer in
            try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, buffer.baseAddress!), "read \(selector)")
        }
        return items
    }

    func readString(_ selector: AudioObjectPropertySelector) throws -> String {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<CFString>.size)
        var value: CFString = "" as CFString
        try withUnsafeMutablePointer(to: &value) { ptr in
            try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, ptr), "read \(selector)")
        }
        return value as String
    }
}
