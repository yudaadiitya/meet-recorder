import Foundation

public enum MeetingStage: String, Equatable, Sendable {
    case awaitingConsent, recording, queued, processing, transcribed, failed, unreadable
}

/// `<session>/worker.json` (written by the worker).
public struct WorkerStatus: Decodable, Equatable, Sendable {
    public var stage: String
    public var updated_at: String?
    public var error: String?

    public static func load(from dir: URL) -> WorkerStatus? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("worker.json")) else { return nil }
        return try? JSONDecoder().decode(WorkerStatus.self, from: data)
    }
}

/// Stage-2 progress shown as a badge (from summary.json / published.json).
public enum Outbox: String, Equatable, Sendable {
    case none, summaryReady, summaryFailed, saved, sent, acked
}

/// One row of the meeting list. `fingerprint` (file mtimes) lets the 2-second refresh skip unchanged sessions.
public struct MeetingSummary: Identifiable, Equatable, Sendable {
    public let id: String
    public let dir: URL
    public let title: String
    public let app: String
    public let visibility: Visibility?
    public let startedAt: Date
    public let endedAt: Date?
    public let stage: MeetingStage
    public let error: String?
    public let fingerprint: String
    public let outbox: Outbox

    public var duration: TimeInterval? { endedAt.map { $0.timeIntervalSince(startedAt) } }
    public var hasTranscript: Bool { stage == .transcribed || FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path) }
}

public enum LibraryScanner {
    static let watched = ["meta.json", "transcript.json", "worker.json", "summary.json", "published.json"]

    public static func fingerprint(of dir: URL) -> String {
        watched.map { name -> String in
            let date = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path))?[.modificationDate] as? Date
            return date.map { String($0.timeIntervalSince1970) } ?? "-"
        }.joined(separator: "|")
    }

    /// Newest first. Sessions whose fingerprint is unchanged are reused from `previous` (no JSON parsing).
    public static func scan(roots: [URL], previous: [MeetingSummary] = []) -> [MeetingSummary] {
        let cached = Dictionary(previous.map { ($0.dir.path, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [MeetingSummary] = []
        for root in roots {
            let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for dir in dirs where (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let print = fingerprint(of: dir)
                if let hit = cached[dir.path], hit.fingerprint == print {
                    out.append(hit)
                } else if let summary = summarize(dir, fingerprint: print) {
                    out.append(summary)
                }
            }
        }
        return out.sorted { $0.startedAt > $1.startedAt }
    }

    static func summarize(_ dir: URL, fingerprint: String) -> MeetingSummary? {
        let store = SessionStore(rootProvider: { dir.deletingLastPathComponent() })
        guard let meta = try? store.read(from: dir) else {
            guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path) else { return nil }
            return MeetingSummary(id: dir.lastPathComponent, dir: dir, title: dir.lastPathComponent, app: "?", visibility: nil,
                                  startedAt: .distantPast, endedAt: nil, stage: .unreadable, error: L("Data sesi tidak terbaca"),
                                  fingerprint: fingerprint, outbox: .none)
        }
        // Transcript title (calendar), else the title an imported file was given, else the session id.
        let title = (try? TitleOnly.load(dir))?.title ?? (try? TitleOnly.load(dir, file: "meta.json"))?.title ?? meta.id
        let worker = WorkerStatus.load(from: dir)
        let stage: MeetingStage
        switch meta.status {
        case .awaitingConsent: stage = .awaitingConsent
        case .recording: stage = .recording
        case .recorded:
            switch worker?.stage {
            case "processing": stage = .processing
            case "failed": stage = .failed
            case "transcribed": stage = .transcribed
            default:
                stage = FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path) ? .transcribed : .queued
            }
        }
        return MeetingSummary(id: meta.id, dir: dir, title: title, app: meta.app, visibility: meta.visibility,
                              startedAt: meta.startedAt, endedAt: meta.endedAt, stage: stage,
                              error: stage == .failed ? worker?.error : nil, fingerprint: fingerprint,
                              outbox: outbox(dir))
    }

    static func outbox(_ dir: URL) -> Outbox {
        if let state = PublishState.load(from: dir) {
            if state.sent { return state.ack != nil ? .acked : .sent }
            if state.savedOnly { return .saved }
        }
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("summary.json")),
              let status = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["status"] as? String
        else { return .none }
        return status == "ok" ? .summaryReady : .summaryFailed
    }

    /// Only the title, without building segment structs (transcripts can be large).
    private struct TitleOnly: Decodable {
        var title: String?
        static func load(_ dir: URL, file: String = "transcript.json") throws -> TitleOnly {
            try JSONDecoder().decode(TitleOnly.self, from: Data(contentsOf: dir.appendingPathComponent(file)))
        }
    }
}

public struct DayGroup: Identifiable, Equatable, Sendable {
    public var id: String { title }
    public let title: String
    public let meetings: [MeetingSummary]
}

public enum LibraryGrouping {
    /// What to show when the window opens: the newest meeting that has a transcript, else the newest one.
    public static func preferredSelection(_ meetings: [MeetingSummary]) -> String? {
        (meetings.first { $0.stage == .transcribed } ?? meetings.first)?.id
    }

    public static func byDay(_ meetings: [MeetingSummary], now: Date = Date(), calendar: Calendar = .current) -> [DayGroup] {
        let formatter = DateFormatter()
        formatter.locale = AppLanguage.dateLocale
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "EEEE, d MMM yyyy"
        var groups: [DayGroup] = []
        for meeting in meetings {
            let title: String
            if calendar.isDate(meeting.startedAt, inSameDayAs: now) {
                title = L("Hari ini")
            } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
                      calendar.isDate(meeting.startedAt, inSameDayAs: yesterday) {
                title = L("Kemarin")
            } else if meeting.stage == .unreadable {
                title = L("Tidak terbaca")
            } else {
                title = formatter.string(from: meeting.startedAt)
            }
            if let last = groups.last, last.title == title {
                groups[groups.count - 1] = DayGroup(title: title, meetings: last.meetings + [meeting])
            } else {
                groups.append(DayGroup(title: title, meetings: [meeting]))
            }
        }
        return groups
    }
}

public struct SearchHit: Equatable, Sendable {
    public let meetingID: String
    public let snippet: String?
}

public enum LibrarySearch {
    /// Title or transcript text, case- and diacritic-insensitive. `texts`: meeting id -> full transcript text.
    public static func run(_ query: String, meetings: [MeetingSummary], texts: [String: String]) -> [SearchHit] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return meetings.map { SearchHit(meetingID: $0.id, snippet: nil) } }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return meetings.compactMap { meeting in
            if meeting.title.range(of: q, options: options) != nil { return SearchHit(meetingID: meeting.id, snippet: nil) }
            guard let text = texts[meeting.id], let range = text.range(of: q, options: options) else { return nil }
            let lower = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            let upper = text.index(range.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
            let snippet = (lower > text.startIndex ? "…" : "") + text[lower..<upper] + (upper < text.endIndex ? "…" : "")
            return SearchHit(meetingID: meeting.id, snippet: snippet.replacingOccurrences(of: "\n", with: " "))
        }
    }
}
