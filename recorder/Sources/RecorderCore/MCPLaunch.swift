import Foundation

/// How an AI agent starts `meetworker mcp` on this Mac, and the commands that register it with Claude Code and Codex.
public struct MCPLaunch: Equatable, Sendable {
    public var command: String
    public var arguments: [String]
    public var environment: [String: String]

    public static let name = "meetrecorder"

    public init(uv: String, project: String, venv: String?, edition: String, includePrivate: Bool) {
        command = uv
        arguments = ["run", "--quiet", "--project", project, "meetworker", "mcp"] + (includePrivate ? ["--include-private"] : [])
        var env = ["MEETREC_EDITION": edition]
        if let venv { env["UV_PROJECT_ENVIRONMENT"] = venv }
        environment = env
    }

    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private var commandLine: String { ([command] + arguments).map(Self.quote).joined(separator: " ") }

    private func envFlags(_ flag: String) -> String {
        environment.keys.sorted().map { "\(flag) \(Self.quote("\($0)=\(environment[$0]!)"))" }.joined(separator: " ")
    }

    /// Replaces an earlier registration, so the button can be pressed again after an update.
    public var claudeCode: String {
        "claude mcp remove \(Self.name) -s user >/dev/null 2>&1; claude mcp add --scope user \(Self.name) \(envFlags("-e")) -- \(commandLine)"
    }

    public var codex: String {
        "codex mcp remove \(Self.name) >/dev/null 2>&1; codex mcp add \(Self.name) \(envFlags("--env")) -- \(commandLine)"
    }

    /// `mcpServers` JSON for Claude Desktop, Cursor and other clients.
    public var json: String {
        let server: [String: Any] = ["command": command, "args": arguments, "env": environment]
        let data = try? JSONSerialization.data(withJSONObject: ["mcpServers": [Self.name: server]],
                                               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
