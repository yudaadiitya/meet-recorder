import Foundation

/// A summary template (worker `templates.py`): extra instructions for one kind of meeting.
public struct SummaryTemplate: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var instructions: String
    public var keywords: [String]
    public var builtin: Bool

    public init(id: String, name: String, instructions: String, keywords: [String], builtin: Bool) {
        self.id = id
        self.name = name
        self.instructions = instructions
        self.keywords = keywords
        self.builtin = builtin
    }
}

/// `<state>/templates-all.json`, written by `meetworker templates-list` (built-in + the user's own).
public enum SummaryTemplateCatalog {
    private struct File: Decodable {
        var schema: String
        var templates: [SummaryTemplate]
    }

    public static func load(from stateDir: URL) -> [SummaryTemplate] {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("templates-all.json")),
              let file = try? JSONDecoder().decode(File.self, from: data), file.schema == "meetrec.templates.v1"
        else { return [] }
        return file.templates
    }
}

/// Which template a summary was made with; `auto` = picked from the meeting title.
public struct TemplateRef: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var auto: Bool
}
