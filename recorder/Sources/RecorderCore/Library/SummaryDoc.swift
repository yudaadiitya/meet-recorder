import Foundation

public struct Evidence: Codable, Equatable, Sendable {
    public var quote: String
    public var at: String

    /// "HH:MM:SS" → seconds (for "play from here").
    public var seconds: Double? {
        let parts = at.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }
}

public struct Chapter: Codable, Equatable, Sendable, Identifiable {
    public var title: String
    public var start: String
    public var end: String
    public var summary: String

    public var id: String { "\(start)-\(end)-\(title)" }

    /// "HH:MM:SS" / "MM:SS" → seconds.
    public var startSeconds: Double? { SpeakerLanes.seconds(start) }
    public var endSeconds: Double? { SpeakerLanes.seconds(end) }

    public init(title: String, start: String, end: String, summary: String = "") {
        self.title = title
        self.start = start
        self.end = end
        self.summary = summary
    }

    enum CodingKeys: String, CodingKey {
        case title, start, end, summary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        start = try c.decodeIfPresent(String.self, forKey: .start) ?? ""
        end = try c.decodeIfPresent(String.self, forKey: .end) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
    }
}

public struct ActionItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var description: String
    public var mentionedOwner: String?
    public var due: String?
    public var target: String       // "sprint" | "pribadi"
    public var priority: String?
    public var confidence: Double
    public var evidence: Evidence
    public var include: Bool
    /// Ticked off in "Semua action item" (kept when the summary is remade, matched by title).
    public var done: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, description, due, target, priority, confidence, evidence, include, done
        case mentionedOwner = "mentioned_owner"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        mentionedOwner = try c.decodeIfPresent(String.self, forKey: .mentionedOwner)
        due = try c.decodeIfPresent(String.self, forKey: .due)
        target = try c.decode(String.self, forKey: .target)
        priority = try c.decodeIfPresent(String.self, forKey: .priority)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0
        evidence = try c.decodeIfPresent(Evidence.self, forKey: .evidence) ?? Evidence(quote: "", at: "")
        include = try c.decodeIfPresent(Bool.self, forKey: .include) ?? true
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(description, forKey: .description)
        try c.encode(mentionedOwner, forKey: .mentionedOwner)
        try c.encode(due, forKey: .due)
        try c.encode(target, forKey: .target)
        try c.encode(priority, forKey: .priority)
        try c.encode(confidence, forKey: .confidence)
        try c.encode(evidence, forKey: .evidence)
        try c.encode(include, forKey: .include)
        if done { try c.encode(done, forKey: .done) }
    }
}

public struct RoutineItem: Codable, Equatable, Sendable {
    public var text: String
    public var include: Bool
}

public struct RoutineSection: Codable, Equatable, Sendable {
    public var category: String
    public var items: [RoutineItem]
}

/// `summary.json → routine`: notes for the team's running doc (e.g. a weekly stand-up), reviewed before sending.
public struct RoutineInfo: Codable, Equatable, Sendable {
    public var rule: String
    public var docTitle: String
    public var dateHeading: String
    public var docURL: String?
    public var dayExists: Bool
    public var canEdit: Bool
    public var error: String?
    public var categories: [String]
    public var linkCategory: String?
    public var docID: String?
    public var sections: [RoutineSection]

    enum CodingKeys: String, CodingKey {
        case rule, error, categories, sections
        case docTitle = "doc_title"
        case dateHeading = "date_heading"
        case docURL = "doc_url"
        case dayExists = "day_exists"
        case canEdit = "can_edit"
        case linkCategory = "link_category"
        case docID = "doc_id"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rule = try c.decode(String.self, forKey: .rule)
        docTitle = try c.decode(String.self, forKey: .docTitle)
        dateHeading = try c.decode(String.self, forKey: .dateHeading)
        docURL = try c.decodeIfPresent(String.self, forKey: .docURL)
        dayExists = try c.decodeIfPresent(Bool.self, forKey: .dayExists) ?? false
        canEdit = try c.decodeIfPresent(Bool.self, forKey: .canEdit) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error)
        categories = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
        linkCategory = try c.decodeIfPresent(String.self, forKey: .linkCategory)
        docID = try c.decodeIfPresent(String.self, forKey: .docID)
        sections = try c.decodeIfPresent([RoutineSection].self, forKey: .sections) ?? []
    }

    /// Something can be written: a doc was found, the user may edit it, and there is at least one kept note.
    public var writable: Bool { docID != nil && canEdit && sections.contains { $0.items.contains(where: \.include) } }
}

/// `<session>/summary.json` — made by the worker (`claude -p`), reviewed and edited in the window.
public struct SummaryDoc: Codable, Equatable, Sendable {
    public var schema: String = "meetrec.summary.v1"
    public var status: String                // ok | failed | auth_expired
    public var error: String?
    public var model: String?
    public var generatedAt: String?
    public var title: String?
    public var summary: [String]
    /// "HH:MM:SS" per summary point (same order), when the engine gave them.
    public var summaryAt: [String]?
    public var chapters: [Chapter]
    public var decisions: [String]
    public var actionItems: [ActionItem]
    public var routine: RoutineInfo?
    public var template: TemplateRef?
    public var privacy: SummaryPrivacy?

    enum CodingKeys: String, CodingKey {
        case schema, status, error, model, title, summary, chapters, decisions, routine, template, privacy
        case summaryAt = "summary_at"
        case generatedAt = "generated_at"
        case actionItems = "action_items"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decodeIfPresent(String.self, forKey: .schema) ?? "meetrec.summary.v1"
        status = try c.decode(String.self, forKey: .status)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        generatedAt = try c.decodeIfPresent(String.self, forKey: .generatedAt)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        summary = try c.decodeIfPresent([String].self, forKey: .summary) ?? []
        summaryAt = try? c.decodeIfPresent([String].self, forKey: .summaryAt)
        chapters = (try? c.decodeIfPresent([Chapter].self, forKey: .chapters)) ?? []
        decisions = try c.decodeIfPresent([String].self, forKey: .decisions) ?? []
        actionItems = try c.decodeIfPresent([ActionItem].self, forKey: .actionItems) ?? []
        routine = try c.decodeIfPresent(RoutineInfo.self, forKey: .routine)
        template = try? c.decodeIfPresent(TemplateRef.self, forKey: .template)
        privacy = try? c.decodeIfPresent(SummaryPrivacy.self, forKey: .privacy)
    }

    public var isOK: Bool { status == "ok" }

    /// Seconds into the recording for summary point `index`, if known.
    public func pointTime(_ index: Int) -> Double? {
        guard let at = summaryAt, at.count == summary.count, at.indices.contains(index) else { return nil }
        return SpeakerLanes.seconds(at[index])
    }

    /// Corrections made after the summary was generated are not reflected in it.
    public func isStale(annotationsModified: Date?) -> Bool {
        guard let annotationsModified, let generatedAt, let generated = ISODate.parse(generatedAt) else { return false }
        return annotationsModified > generated
    }
}

/// What was kept from the summary engine: masked values and lines left out (worker redact.py).
public struct SummaryPrivacy: Codable, Equatable, Sendable {
    public var redacted: Int
    public var skippedLines: Int
    public var masking: Bool

    enum CodingKeys: String, CodingKey {
        case redacted, masking
        case skippedLines = "skipped_lines"
    }
}

/// `<session>/summary-prompt.json`: exactly what went to the engine, after masking.
public struct SentPrompt: Decodable, Equatable, Sendable {
    public var engine: String
    public var model: String?
    public var template: String?
    public var system: String
    public var prompt: String
    public var generatedAt: String?

    enum CodingKeys: String, CodingKey {
        case engine, model, template, system, prompt
        case generatedAt = "generated_at"
    }

    public static func load(from dir: URL) -> SentPrompt? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("summary-prompt.json")) else { return nil }
        return try? JSONDecoder().decode(SentPrompt.self, from: data)
    }
}

public enum SummaryStore {
    public static func url(in dir: URL) -> URL { dir.appendingPathComponent("summary.json") }

    public static func load(from dir: URL) -> SummaryDoc? {
        guard let data = try? Data(contentsOf: url(in: dir)) else { return nil }
        return try? JSONDecoder().decode(SummaryDoc.self, from: data)
    }

    /// Edit action items on the newest on-disk version (the worker may have regenerated it).
    public static func updateItems(in dir: URL, _ change: (inout [ActionItem]) -> Void) throws -> SummaryDoc {
        try update(in: dir) { change(&$0.actionItems) }
    }

    /// Edit the team-doc notes (no-op when the summary has no routine part).
    public static func updateRoutine(in dir: URL, _ change: (inout [RoutineSection]) -> Void) throws -> SummaryDoc {
        try update(in: dir) { doc in
            if doc.routine != nil { change(&doc.routine!.sections) }
        }
    }

    private static func update(in dir: URL, _ change: (inout SummaryDoc) -> Void) throws -> SummaryDoc {
        guard var doc = load(from: dir) else { throw CocoaError(.fileReadNoSuchFile) }
        change(&doc)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(doc).write(to: url(in: dir), options: .atomic)
        return doc
    }
}

/// `<session>/published.json` — written by `meetworker publish` and the ack check.
public struct PublishState: Decodable, Equatable, Sendable {
    public struct Mention: Decodable, Equatable, Sendable {
        public var message_id: String
        public var sent_at: String
    }
    public struct Ack: Decodable, Equatable, Sendable {
        public var message_id: String
        public var at: String?
        public var preview: String?
    }

    public struct Written: Decodable, Equatable, Sendable {
        public var category: String
        public var text: String
        public var block_id: String
    }
    public struct Routine: Decodable, Equatable, Sendable {
        public var doc_url: String?
        public var doc_title: String?
        public var date_heading: String?
        public var written: [Written]?
        public var error: String?
    }

    public struct Folder: Decodable, Equatable, Sendable {
        public var name: String?
        public var url: String?
    }

    public var doc_id: String?
    public var doc_url: String?
    public var folder: Folder?
    public var created_at: String?
    public var folder_error: String?
    public var shared: Bool?
    public var mentions: [Mention]?
    public var ack: Ack?
    public var routine: Routine?

    /// Note already in the team doc (written items are locked in the window).
    public func wasWritten(category: String, text: String) -> Bool {
        (routine?.written ?? []).contains { $0.category == category && $0.text == text.trimmingCharacters(in: .whitespaces) }
    }

    public var sent: Bool { !(mentions ?? []).isEmpty }
    /// A Lark doc exists (the summary it was made from is frozen from here on).
    public var hasDoc: Bool { doc_id != nil }
    /// "Simpan ke Lark (pribadi)": the private doc exists but Hermes was never asked.
    public var savedOnly: Bool { hasDoc && !sent }

    public static func load(from dir: URL) -> PublishState? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("published.json")) else { return nil }
        return try? JSONDecoder().decode(PublishState.self, from: data)
    }
}

/// `~/Library/Application Support/MeetRecorder/lark.json` (written by `meetworker lark-setup`).
public struct LarkSettings: Decodable, Equatable, Sendable {
    public var chat_name: String
    public var hermes_name: String

    public static func load(from stateDir: URL) -> LarkSettings? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("lark.json")) else { return nil }
        return try? JSONDecoder().decode(LarkSettings.self, from: data)
    }
}
