import Foundation

public enum ConnectionState: String, Codable, Sendable {
    case ok, warning, needsLogin = "needs_login", unknown

    public init(from decoder: Decoder) throws {
        self = ConnectionState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// One account the app depends on (Claude, Lark, Google), as checked by `meetworker connections`.
public struct Connection: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var purpose: String
    public var state: ConnectionState
    public var account: String
    public var detail: String
    public var expiresAt: String?
    public var missingScopes: [String]
    public var loginCommand: String

    enum CodingKeys: String, CodingKey {
        case id, name, purpose, state, account, detail
        case expiresAt = "expires_at", missingScopes = "missing_scopes", loginCommand = "login_command"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        purpose = try c.decodeIfPresent(String.self, forKey: .purpose) ?? ""
        state = try c.decodeIfPresent(ConnectionState.self, forKey: .state) ?? .unknown
        account = try c.decodeIfPresent(String.self, forKey: .account) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        expiresAt = try c.decodeIfPresent(String.self, forKey: .expiresAt)
        missingScopes = try c.decodeIfPresent([String].self, forKey: .missingScopes) ?? []
        loginCommand = try c.decodeIfPresent(String.self, forKey: .loginCommand) ?? ""
    }
}

/// `~/Library/Application Support/MeetRecorder/connections.json`.
public struct Connections: Codable, Equatable, Sendable {
    public var schema: String
    public var checkedAt: String
    public var items: [Connection]

    enum CodingKeys: String, CodingKey {
        case schema, items
        case checkedAt = "checked_at"
    }

    public static func load(from stateDir: URL) -> Connections? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("connections.json")),
              let value = try? JSONDecoder().decode(Connections.self, from: data),
              value.schema == "meetrec.connections.v1" else { return nil }
        return value
    }

    /// Orange dot in the sidebar: login problems only. "unknown" (CLI missing, timeout) is not one.
    public var needsAttention: Bool { items.contains { $0.state == .needsLogin || $0.state == .warning } }

    public var attentionSummary: String? {
        guard let first = items.first(where: { $0.state == .needsLogin || $0.state == .warning }) else { return nil }
        return first.state == .needsLogin ? L("\(first.name) perlu login") : "\(first.name): \(first.detail)"
    }

    public var checkedDate: Date? {
        ISO8601DateFormatter().date(from: checkedAt)
    }
}

/// "Hubungkan" opens Terminal on a tiny script, so the user signs in themselves: the app never sees a password.
public enum LoginScript {
    public static func write(for connection: Connection, in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("login-\(connection.id).command")
        let body = """
        #!/bin/bash
        export PATH=/opt/homebrew/bin:$PATH
        echo "MeetRecorder — login \(connection.name)"
        echo
        \(connection.loginCommand)
        echo
        read -r -p L("Selesai — tekan Enter untuk menutup. ") _
        """
        try Data((body + "\n").utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }
}
