import Foundation
import Testing
@testable import RecorderCore

private let setupJSON = """
{"schema":"meetrec.setup.v1","ready":false,"items":[
 {"id":"ffmpeg","group":"alat","name":"ffmpeg","purpose":"Audio","state":"missing","required":true,"detail":"Belum terpasang",
  "action":{"kind":"terminal","label":"Pasang","command":"brew install ffmpeg"}},
 {"id":"model-whisper","group":"model","name":"Whisper","purpose":"Transkripsi","state":"missing","required":true,"detail":"Belum diunduh · 1625 MB",
  "action":{"kind":"worker","label":"Unduh","worker_args":["models-download","--only","whisper"]}},
 {"id":"agent","group":"worker","name":"Worker otomatis","purpose":"x","state":"ok","required":false,"detail":"Aktif","action":null},
 {"id":"profile","group":"profil","name":"Nama Anda","purpose":"x","state":"missing","required":true,"detail":"Belum diisi",
  "action":{"kind":"profile","label":"Isi","command":null}},
 {"id":"claude","group":"alat","name":"Claude CLI","purpose":"x","state":"missing","required":false,"detail":"opsional",
  "action":{"kind":"terminal","label":"Pasang","command":"npm install -g @anthropic-ai/claude-code"}}]}
"""

private func stateDir(_ files: [String: String]) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetrec-setup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (name, body) in files { try Data(body.utf8).write(to: dir.appendingPathComponent(name)) }
    return dir
}

@Test func setupReportDecodesActionsAndTellsWhatBlocks() throws {
    let report = try #require(SetupReport.load(from: try stateDir(["setup.json": setupJSON])))
    #expect(!report.ready && report.items.count == 5)
    #expect(report.blocking.map(\.id) == ["ffmpeg", "model-whisper", "profile"])      // required and not ok
    #expect(report.items[0].action == SetupAction(kind: .terminal, label: "Pasang", command: "brew install ffmpeg", workerArgs: nil))
    #expect(report.items[1].action?.workerArgs == ["models-download", "--only", "whisper"])
    #expect(report.items[2].action == nil && report.items[3].action?.kind == .profile)
    #expect(report.groups.map(\.0) == ["alat", "model", "worker", "profil"])            // in first-seen order
    let empty = try stateDir([:]), broken = try stateDir(["setup.json": "{x"])
    #expect(SetupReport.load(from: empty) == nil && SetupReport.load(from: broken) == nil)
}

@Test func modelProgressFractionAndFinalStates() throws {
    let dir = try stateDir(["models-progress.json": #"{"model":"whisper","name":"Whisper","state":"downloading","done":500,"total":2000,"updated":1}"#])
    let progress = try #require(ModelProgress.load(from: dir))
    #expect(progress.state == .downloading && progress.fraction == 0.25 && progress.name == "Whisper")
    let failedDir = try stateDir(["models-progress.json": #"{"model":"v","name":"V","state":"error","error":"HTTP 404"}"#])
    let failed = try #require(ModelProgress.load(from: failedDir))
    #expect(failed.state == .error && failed.error == "HTTP 404" && failed.fraction == 0)
    let doneDir = try stateDir(["models-progress.json": #"{"model":"v","name":"V","state":"done"}"#])
    let done = try #require(ModelProgress.load(from: doneDir))
    #expect(done.state == .done && done.fraction == 1)
}

@Test func terminalScriptWritesAnExecutableCommandFile() throws {
    let dir = try stateDir([:])
    let url = try TerminalScript.write(id: "setup-ffmpeg", title: "Memasang ffmpeg", command: "brew install ffmpeg", in: dir)
    let body = try String(contentsOf: url, encoding: .utf8)
    #expect(url.lastPathComponent == "setup-ffmpeg.command" && body.contains("brew install ffmpeg"))
    #expect(body.contains("export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH") && body.contains("Memasang ffmpeg"))
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(mode == 0o755)
}

@Test func routineRulesAndResolveAnswerDecode() throws {
    let dir = try stateDir([
        "routines.json": #"{"rules":[{"name":"Weekly","match_title":"Weekly - Apollo Team","wiki_space_id":"7","wiki_parent_node":"p","doc_title_format":"{month} {year}","date_format":"%d/%m/%Y","mode":"categories","link_category":""}]}"#,
        "routine-resolve.json": #"{"ok":true,"space_id":"7","parent_node":"p","title":"September 2026","suggested_title_format":"{month} {year}"}"#])
    let rules = RoutineRules.load(from: dir)
    #expect(rules.count == 1 && rules[0].name == "Weekly" && rules[0].matchTitle == "Weekly - Apollo Team" && rules[0].linkCategory == "")
    let answer = try #require(RoutineResolve.load(from: dir))
    #expect(answer.ok && answer.spaceID == "7" && answer.title == "September 2026" && answer.suggestedTitleFormat == "{month} {year}")
    let failed = try stateDir(["routine-resolve.json": #"{"ok":false,"error":"bukan doc"}"#])
    #expect(RoutineResolve.load(from: failed)?.error == "bukan doc" && RoutineResolve.load(from: failed)?.ok == false)
    #expect(RoutineRules.load(from: try stateDir([:])).isEmpty)
}

@Test func uvMissingIsOneBlockingStepWithAnInstallCommand() throws {
    let withBrew = SetupReport.uvMissing(brew: "/opt/homebrew/bin/brew")
    #expect(!withBrew.ready && withBrew.blocking.map(\.id) == ["uv"])
    #expect(withBrew.items[0].action?.command == "/opt/homebrew/bin/brew install uv")
    let noBrew = try #require(SetupReport.uvMissing(brew: nil).items[0].action?.command)
    #expect(noBrew.contains("astral.sh/uv/install.sh") && noBrew.contains("UV_NO_MODIFY_PATH=1"))
}
