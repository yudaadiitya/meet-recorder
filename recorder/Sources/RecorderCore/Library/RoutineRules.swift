import Foundation

/// One recurring-meeting rule from `routines.json` (written by `meetworker routine-setup`).
public struct RoutineRuleInfo: Decodable, Equatable, Sendable, Identifiable {
    public var name: String
    public var matchTitle: String
    public var wikiSpaceID: String
    public var wikiParentNode: String
    public var docTitleFormat: String
    public var dateFormat: String
    public var linkCategory: String

    public var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case matchTitle = "match_title", wikiSpaceID = "wiki_space_id", wikiParentNode = "wiki_parent_node"
        case docTitleFormat = "doc_title_format", dateFormat = "date_format", linkCategory = "link_category"
    }
}

public enum RoutineRules {
    private struct File: Decodable { var rules: [RoutineRuleInfo] }

    public static func load(from stateDir: URL) -> [RoutineRuleInfo] {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("routines.json")),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        return file.rules
    }
}

/// `routine-resolve.json`: the answer to "which wiki space and folder is this pasted link in?".
public struct RoutineResolve: Decodable, Equatable, Sendable {
    public var ok: Bool
    public var spaceID: String?
    public var parentNode: String?
    public var title: String?
    public var suggestedTitleFormat: String?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case ok, title, error
        case spaceID = "space_id", parentNode = "parent_node", suggestedTitleFormat = "suggested_title_format"
    }

    public init(ok: Bool, spaceID: String? = nil, parentNode: String? = nil, title: String? = nil,
                suggestedTitleFormat: String? = nil, error: String? = nil) {
        self.ok = ok
        self.spaceID = spaceID
        self.parentNode = parentNode
        self.title = title
        self.suggestedTitleFormat = suggestedTitleFormat
        self.error = error
    }

    public static func load(from stateDir: URL) -> RoutineResolve? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("routine-resolve.json")) else { return nil }
        return try? JSONDecoder().decode(RoutineResolve.self, from: data)
    }
}
