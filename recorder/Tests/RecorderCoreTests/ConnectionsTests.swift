import Foundation
import Testing
@testable import RecorderCore

private let connectionsJSON = """
{"schema":"meetrec.connections.v1","checked_at":"2026-10-05T09:00:00+07:00","items":[
 {"id":"claude","name":"Claude","purpose":"Ringkasan & action item","state":"ok","account":"alex@example.com · team","detail":"Terhubung",
  "expires_at":null,"missing_scopes":[],"login_command":"claude auth login"},
 {"id":"lark","name":"Lark","purpose":"Doc","state":"warning","account":"Alex","detail":"Kurang izin: wiki:node:read",
  "expires_at":"2026-10-10T20:03:46+07:00","missing_scopes":["wiki:node:read"],"login_command":"lark-cli auth login --scope \\"a b\\""},
 {"id":"google","name":"Google Calendar","purpose":"Kalender","state":"menyala-terang","account":"","detail":"","expires_at":null,
  "missing_scopes":[],"login_command":"gws auth login"}]}
"""

private func stateDir(_ body: String?) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-conn-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    if let body { try Data(body.utf8).write(to: dir.appendingPathComponent("connections.json")) }
    return dir
}

@Test func connectionsDecodeWorkerFileAndUnknownStatesFallBack() throws {
    let connections = try #require(Connections.load(from: try stateDir(connectionsJSON)))
    #expect(connections.items.map(\.id) == ["claude", "lark", "google"])
    #expect(connections.items.map(\.state) == [.ok, .warning, .unknown])      // a future state never breaks decoding
    #expect(connections.items[1].missingScopes == ["wiki:node:read"])
    #expect(connections.items[1].loginCommand == #"lark-cli auth login --scope "a b""#)
}

@Test func attentionDotOnlyForLoginProblems() throws {
    let connections = try #require(Connections.load(from: try stateDir(connectionsJSON)))
    #expect(connections.needsAttention && connections.attentionSummary == "Lark: Kurang izin: wiki:node:read")
    var calm = connections
    calm.items[1].state = .unknown
    #expect(!calm.needsAttention && calm.attentionSummary == nil)   // "could not check" is not a login problem
    calm.items[0].state = .needsLogin
    #expect(calm.needsAttention && calm.attentionSummary == "Claude perlu login")
    #expect(Connections.load(from: try stateDir(nil)) == nil)
    #expect(Connections.load(from: try stateDir("{rusak")) == nil)
}

@Test func loginScriptRunsTheCommandInTerminalWithBrewOnPath() throws {
    let dir = try stateDir(nil)
    let connections = try #require(Connections.load(from: try stateDir(connectionsJSON)))
    let url = try LoginScript.write(for: connections.items[1], in: dir)
    #expect(url.lastPathComponent == "login-lark.command")
    let body = try String(contentsOf: url, encoding: .utf8)
    #expect(body.contains("export PATH=/opt/homebrew/bin:$PATH"))
    #expect(body.contains(#"lark-cli auth login --scope "a b""#) && body.contains("read -r"))
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o755)
}
