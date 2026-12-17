import EventKit
import Foundation

/// Native macOS Apple Calendar bridge (EventKit) → `<state_dir>/apple-calendar.json`.
/// Lets the Python worker read meeting titles and attendees with zero external CLIs (`gws` / `lark-cli`).
public enum AppleCalendar {
    public static let filename = "apple-calendar.json"
    public static let schema = "meetrec.apple_calendar.v1"

    public enum Access: Sendable, Equatable {
        case granted, denied, notDetermined, unknown
    }

    public struct SnapshotEvent: Codable, Equatable, Sendable {
        public let title: String
        public let start: String
        public let end: String
        public let has_video: Bool
        public let attendees: [String]
        public let prompt_names: [String]

        public init(title: String, start: String, end: String, hasVideo: Bool, attendees: [String], promptNames: [String]? = nil) {
            self.title = title
            self.start = start
            self.end = end
            self.has_video = hasVideo
            self.attendees = attendees
            self.prompt_names = promptNames ?? attendees
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public let schema: String
        public let generated_at: String
        public let events: [SnapshotEvent]
    }

    public static var access: Access {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: .granted
        case .denied, .restricted, .writeOnly: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    public static func requestAccess() async -> Bool {
        let store = EKEventStore()
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    private static let videoHosts = [
        "meet.google.com", "zoom.us", "teams.microsoft.com", "teams.live.com",
        "larksuite.com", "feishu.cn", "webex.com", "whereby.com", "app.slack.com/huddle",
    ]

    public static func hasVideoLink(url: String?, location: String?, notes: String?) -> Bool {
        let hay = [url, location, notes].compactMap { $0?.lowercased() }.joined(separator: " ")
        return videoHosts.contains { hay.contains($0) }
    }

    /// Reads authorized Apple Calendar events in `[from, to]` and writes `<stateDir>/apple-calendar.json` atomically.
    @discardableResult
    public static func sync(to stateDir: URL, from start: Date, to end: Date) -> Bool {
        guard access == .granted else { return false }
        let store = EKEventStore()
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = .current

        let events: [SnapshotEvent] = store.events(matching: predicate).compactMap { ev in
            guard !ev.isAllDay, ev.endDate > ev.startDate else { return nil }
            let people = ev.attendees ?? []
            if people.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) {
                return nil
            }
            var attendees: [String] = []
            var promptNames: [String] = []
            for person in people {
                if person.isCurrentUser || person.participantStatus == .declined { continue }
                let rawName = person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !rawName.isEmpty {
                    attendees.append(rawName)
                    if !rawName.contains("@") { promptNames.append(rawName) }
                } else {
                    let fallback = person.url.absoluteString
                        .replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
                        .split(separator: "@").first.map(String.init) ?? ""
                    if !fallback.isEmpty { attendees.append(fallback) }
                }
            }
            return SnapshotEvent(
                title: (ev.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                start: iso.string(from: ev.startDate),
                end: iso.string(from: ev.endDate),
                hasVideo: hasVideoLink(url: ev.url?.absoluteString, location: ev.location, notes: ev.notes),
                attendees: attendees,
                promptNames: promptNames.isEmpty ? attendees : promptNames
            )
        }
        return writeSnapshot(events, to: stateDir, generatedAt: iso.string(from: Date()))
    }

    @discardableResult
    public static func writeSnapshot(_ events: [SnapshotEvent], to stateDir: URL, generatedAt: String) -> Bool {
        let snapshot = Snapshot(schema: schema, generated_at: generatedAt, events: events)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return false }
        do {
            try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
            let target = stateDir.appendingPathComponent(filename)
            let tmp = stateDir.appendingPathComponent(filename + ".tmp")
            try data.write(to: tmp, options: .atomic)
            _ = try? FileManager.default.replaceItemAt(target, withItemAt: tmp)
            if FileManager.default.fileExists(atPath: tmp.path) {
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.moveItem(at: tmp, to: target)
            }
            return true
        } catch {
            return false
        }
    }
}
