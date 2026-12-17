import Foundation
import Testing
@testable import RecorderCore

private func connection(_ state: String, account: String = "Budi Santoso", detail: String = "") throws -> Connection {
    let json = #"{"id":"lark","name":"Lark","purpose":"x","state":"\#(state)","account":"\#(account)","detail":"\#(detail)","login_command":"lark-cli auth login"}"#
    return try JSONDecoder().decode(Connection.self, from: Data(json.utf8))
}

private func publish(_ json: String) throws -> PublishState {
    try JSONDecoder().decode(PublishState.self, from: Data(json.utf8))
}

@Test func larkCardWalksThroughInstallConnectSaveAndSaved() throws {
    #expect(LarkSaveStatus.resolve(larkCLIInstalled: false, connection: nil, publish: nil) == .needsTool)
    #expect(LarkSaveStatus.resolve(larkCLIInstalled: true, connection: try connection("needs_login"), publish: nil)
            == .needsLogin(reason: "Lark belum terhubung"))
    let ready = LarkSaveStatus.resolve(larkCLIInstalled: true, connection: try connection("ok"), publish: nil)
    #expect(ready == .ready(account: "Budi Santoso", destination: "Drive › MeetRecorder", note: nil))
    let saved = try publish(#"{"doc_id":"d","doc_url":"https://x/docx/d","created_at":"2026-10-16T07:05:00+00:00","folder":{"name":"MeetRecorder","url":"https://f"}}"#)
    #expect(LarkSaveStatus.resolve(larkCLIInstalled: true, connection: try connection("ok"), publish: saved)
            == .saved(path: "Drive › MeetRecorder", docURL: "https://x/docx/d", folderURL: "https://f", note: nil))
}

@Test func missingFolderPermissionIsExplainedNotHidden() throws {
    let warning = try connection("warning", detail: "Kurang izin: drive:drive")
    let ready = LarkSaveStatus.resolve(larkCLIInstalled: true, connection: warning, publish: nil)
    #expect(ready == .ready(account: "Budi Santoso", destination: "Drive (akar)",
                            note: "Untuk menyimpan di folder MeetRecorder, hubungkan ulang Lark dan izinkan akses Drive."))
    let root = try publish(#"{"doc_id":"d","doc_url":"https://x/docx/d","folder_error":"folder MeetRecorder tidak bisa dibuat"}"#)
    #expect(LarkSaveStatus.resolve(larkCLIInstalled: true, connection: warning, publish: root)
            == .saved(path: "Drive (akar)", docURL: "https://x/docx/d", folderURL: nil,
                      note: "Folder MeetRecorder belum bisa dibuat, jadi doc ada di akar Drive."))
    // "unknown" (could not check) does not block saving
    #expect(LarkSaveStatus.resolve(larkCLIInstalled: true, connection: try connection("unknown", account: ""), publish: nil)
            == .ready(account: nil, destination: "Drive › MeetRecorder", note: nil))
}

@Test func larkErrorsInPlainLanguage() {
    #expect(LarkErrorText.friendly("gagal kirim: 99991663: Invalid access token for authorization. Please login again")
            == "Login Lark kedaluwarsa. Hubungkan ulang di Pengaturan › Koneksi.")
    #expect(LarkErrorText.friendly("gagal kirim: izin Lark kurang: docx:document:create (99991679)")
            == "Lark belum memberi izin yang dibutuhkan (docx:document:create). Hubungkan ulang dan setujui izinnya.")
    #expect(LarkErrorText.friendly("gagal kirim: ringkasan belum ada atau gagal — buat ringkasan dulu")
            == "ringkasan belum ada atau gagal — buat ringkasan dulu")
    #expect(LarkErrorText.friendly("Traceback … ConnectionError: timed out") == "Tidak bisa menghubungi Lark. Cek internet lalu coba lagi.")
}

@Test func editionComesFromTheBundle() {
    #expect(Edition(infoValue: "personal") == .personal && Edition(infoValue: nil) == .full && Edition(infoValue: "x") == .full)
}
