import Foundation

public struct Anchor: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
}

public struct LineEdit: Codable, Equatable, Sendable {
    public var segmentID: Int
    public var anchor: Anchor
    public var text: String
    public var speaker: String?
    public var orphaned: Bool

    enum CodingKeys: String, CodingKey {
        case segmentID = "segment_id"
        case anchor, text, speaker, orphaned
    }
}

/// A transcript line as shown in the window: edits applied, then speaker names.
public struct DisplayLine: Identifiable, Equatable, Sendable {
    public let id: Int
    public let start: Double
    public let end: Double
    public let text: String
    /// Diarization label after any per-line override ("Peserta 3", "Saya").
    public let label: String
    /// What the user sees: the assigned name, or the label.
    public let speaker: String
    public let edited: Bool
    /// Marked "off the record": left out of what is sent to the summary engine.
    public var offRecord: Bool = false
}

/// `<session>/annotations.json` — the only session file the window writes. The worker re-anchors
/// it after a reprocess (see worker/src/meetworker/annotations.py).
public struct Annotations: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var speakers: [String: String] = [:]
    public var edits: [LineEdit] = []
    /// Lines never sent to the summary engine, anchored by time (worker: annotations.is_off_record).
    public var offRecord: [Anchor] = []

    enum CodingKeys: String, CodingKey {
        case schema, speakers, edits
        case offRecord = "off_record"
    }

    public init(speakers: [String: String] = [:], edits: [LineEdit] = [], offRecord: [Anchor] = []) {
        self.speakers = speakers
        self.edits = edits
        self.offRecord = offRecord
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1
        speakers = try c.decodeIfPresent([String: String].self, forKey: .speakers) ?? [:]
        edits = try c.decodeIfPresent([LineEdit].self, forKey: .edits) ?? []
        offRecord = try c.decodeIfPresent([Anchor].self, forKey: .offRecord) ?? []
    }

    /// Same rule as the worker: the mark covers most of the line, or most of the mark falls on it.
    public func isOffRecord(start: Double, end: Double) -> Bool {
        offRecord.contains { mark in
            let shared = min(end, mark.end) - max(start, mark.start)
            return shared > 0 && shared >= 0.5 * max(min(end - start, mark.end - mark.start), 1e-6)
        }
    }

    /// Marks or unmarks the raw segment (its own times and text, never the edited text).
    public mutating func setOffRecord(_ off: Bool, for segment: TranscriptSegment) {
        offRecord.removeAll { mark in
            let shared = min(segment.end, mark.end) - max(segment.start, mark.start)
            return shared > 0 && shared >= 0.5 * max(min(segment.end - segment.start, mark.end - mark.start), 1e-6)
        }
        if off { offRecord.append(Anchor(start: segment.start, end: segment.end, text: segment.text)) }
        offRecord.sort { $0.start < $1.start }
    }

    public var orphaned: [LineEdit] { edits.filter(\.orphaned) }

    public func displayLines(_ doc: TranscriptDoc) -> [DisplayLine] {
        let byID = Dictionary(edits.filter { !$0.orphaned }.map { ($0.segmentID, $0) }, uniquingKeysWith: { a, _ in a })
        return doc.segments.map { seg in
            let edit = byID[seg.id]
            let label = edit?.speaker ?? seg.speaker
            return DisplayLine(id: seg.id, start: seg.start, end: seg.end, text: edit?.text ?? seg.text, label: label,
                               speaker: speakers[label] ?? label, edited: edit != nil,
                               offRecord: isOffRecord(start: seg.start, end: seg.end))
        }
    }

    /// nil or empty name removes the assignment. "Saya" is never renamed.
    public mutating func setName(_ name: String?, for label: String) {
        guard label != "Saya" else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        speakers[label] = trimmed.isEmpty ? nil : trimmed
    }

    /// The anchor always comes from the raw segment (never displayed text), so the worker can re-anchor.
    /// Saving the original text with no speaker override removes the edit.
    public mutating func upsertEdit(for segment: TranscriptSegment, text: String, speaker: String?) {
        edits.removeAll { $0.segmentID == segment.id && !$0.orphaned }
        let override = speaker == segment.speaker ? nil : speaker
        guard text != segment.text || override != nil else { return }
        edits.append(LineEdit(segmentID: segment.id, anchor: Anchor(start: segment.start, end: segment.end, text: segment.text),
                              text: text, speaker: override, orphaned: false))
        edits.sort { $0.segmentID < $1.segmentID }
    }

    public mutating func removeOrphan(at index: Int) {
        let orphans = edits.enumerated().filter { $0.element.orphaned }.map(\.offset)
        guard orphans.indices.contains(index) else { return }
        edits.remove(at: orphans[index])
    }
}

public enum AnnotationStoreError: Error, Equatable {
    case changedOnDisk
}

/// Atomic read/write with an mtime check so a concurrent worker rewrite is never clobbered.
public enum AnnotationStore {
    public static func url(in dir: URL) -> URL { dir.appendingPathComponent("annotations.json") }

    public static func modified(in dir: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url(in: dir).path))?[.modificationDate] as? Date
    }

    public static func load(from dir: URL) throws -> Annotations {
        let file = url(in: dir)
        guard FileManager.default.fileExists(atPath: file.path) else { return Annotations() }
        return try JSONDecoder().decode(Annotations.self, from: Data(contentsOf: file))
    }

    /// Fails with `.changedOnDisk` when the file changed since `expectedModified` was read.
    @discardableResult
    public static func save(_ annotations: Annotations, to dir: URL, expectedModified: Date?) throws -> Date? {
        guard modified(in: dir) == expectedModified else { throw AnnotationStoreError.changedOnDisk }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(annotations).write(to: url(in: dir), options: .atomic)
        return modified(in: dir)
    }

    /// Apply `change` to the newest on-disk version and save (re-reading once if the file moved under us).
    public static func update(in dir: URL, _ change: (inout Annotations) -> Void) throws -> Annotations {
        for _ in 0..<2 {
            let stamp = modified(in: dir)
            var fresh = try load(from: dir)
            change(&fresh)
            do {
                try save(fresh, to: dir, expectedModified: stamp)
                return fresh
            } catch AnnotationStoreError.changedOnDisk {
                continue
            }
        }
        throw AnnotationStoreError.changedOnDisk
    }
}
