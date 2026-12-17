import Foundation

public enum Visibility: String, Codable, Sendable { case tim, privat }

public enum SessionStatus: String, Codable, Sendable {
    case awaitingConsent = "awaiting_consent"
    case recording
    case recorded
}

/// Contract with the Python worker: `<session dir>/meta.json`. The worker only picks up `recorded`.
public struct SessionMeta: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var id: String
    public var app: String
    public var visibility: Visibility?
    public var status: SessionStatus
    public var startedAt: Date
    public var endedAt: Date?

    enum CodingKeys: String, CodingKey {
        case schema, id, app, visibility, status
        case startedAt = "started_at"
        case endedAt = "ended_at"
    }

    public init(id: String, app: String, visibility: Visibility?, status: SessionStatus, startedAt: Date, endedAt: Date? = nil) {
        self.id = id
        self.app = app
        self.visibility = visibility
        self.status = status
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

public enum StorageLocator {
    /// SSD when its volume is mounted, otherwise the internal fallback (the worker relocates it later).
    public static func sessionsRoot(volume: URL, preferred: URL, fallback: URL,
                                    isMounted: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        isMounted(volume) ? preferred : fallback
    }
}

public struct SessionStore {
    public let rootProvider: () -> URL
    public let timeZone: TimeZone

    public init(rootProvider: @escaping () -> URL, timeZone: TimeZone = .current) {
        self.rootProvider = rootProvider
        self.timeZone = timeZone
    }

    public func sessionID(app: String, startedAt: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return "\(f.string(from: startedAt))_\(app)"
    }

    public func create(app: String, startedAt: Date) throws -> (URL, SessionMeta) {
        let meta = SessionMeta(id: sessionID(app: app, startedAt: startedAt), app: app, visibility: nil,
                               status: .awaitingConsent, startedAt: startedAt)
        let dir = rootProvider().appendingPathComponent(meta.id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try write(meta, to: dir)
        return (dir, meta)
    }

    public func write(_ meta: SessionMeta, to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(meta).write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
    }

    public func read(from dir: URL) throws -> SessionMeta {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionMeta.self, from: Data(contentsOf: dir.appendingPathComponent("meta.json")))
    }

    public func discard(_ dir: URL) throws {
        try FileManager.default.removeItem(at: dir)
    }

    /// After a crash or force-quit: keep consented recordings (CAF survives), drop unconsented buffers.
    /// Returns the ids that were finalized.
    @discardableResult
    public func recoverOrphans(in roots: [URL]) -> [String] {
        let fm = FileManager.default
        var recovered: [String] = []
        for root in roots {
            let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for dir in dirs {
                guard var meta = try? read(from: dir) else { continue }
                switch meta.status {
                case .awaitingConsent:
                    try? discard(dir)
                case .recording:
                    let audio = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                        .filter { $0.pathExtension == "caf" }
                    let lastWrite = audio.compactMap {
                        try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    }.max()
                    meta.status = .recorded
                    meta.endedAt = lastWrite ?? meta.startedAt
                    if (try? write(meta, to: dir)) != nil { recovered.append(meta.id) }
                case .recorded:
                    continue
                }
            }
        }
        return recovered
    }
}
