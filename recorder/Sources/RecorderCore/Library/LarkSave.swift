import Foundation

/// Which build this is: the author's full app, or the shared "personal" build (no Hermes, no routine docs).
public enum Edition: String, Sendable {
    case full, personal

    public init(infoValue: String?) {
        self = infoValue == "personal" ? .personal : .full
    }

    /// The transcription model the worker downloads for this edition (models.py `whisper_for`).
    public var whisperModelFile: String {
        self == .personal ? "ggml-large-v3-turbo-q5_0.bin" : "ggml-large-v3-turbo.bin"
    }

    /// The model file to load from `dir`: this edition's own, else the other one if only that is downloaded
    /// (a shared build installed over an older kit keeps the full model it already has).
    public func whisperModel(in dir: URL) -> URL {
        let own = dir.appendingPathComponent(whisperModelFile)
        let other = dir.appendingPathComponent(self == .personal ? "ggml-large-v3-turbo.bin" : "ggml-large-v3-turbo-q5_0.bin")
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        return !exists(own) && exists(other) ? other : own
    }
}

/// `<state>/lark-folder.json`: the MeetRecorder folder in the user's Lark Drive.
public struct LarkFolderInfo: Decodable, Equatable, Sendable {
    public var name: String
    public var url: String

    public init(name: String, url: String) {
        self.name = name
        self.url = url
    }

    public static func load(from stateDir: URL) -> LarkFolderInfo? {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("lark-folder.json")) else { return nil }
        return try? JSONDecoder().decode(LarkFolderInfo.self, from: data)
    }
}

/// What the "Simpan ke Lark Docs" card shows, decided from the setup, the Lark connection and the publish state.
public enum LarkSaveStatus: Equatable, Sendable {
    case needsTool                                               // lark-cli not installed
    case needsLogin(reason: String)
    case ready(account: String?, destination: String, note: String?)
    case saved(path: String, docURL: String, folderURL: String?, note: String?)

    public static let folderDestination = "Drive › MeetRecorder"
    public static let rootDestination = L("Drive (akar)")

    public static func resolve(larkCLIInstalled: Bool, connection: Connection?, publish: PublishState?) -> LarkSaveStatus {
        if let publish, let url = publish.doc_url, publish.hasDoc {
            if let saved = publish.folder {
                return .saved(path: "Drive › \(saved.name ?? "MeetRecorder")", docURL: url, folderURL: saved.url, note: nil)
            }
            let note = publish.folder_error != nil ? L("Folder MeetRecorder belum bisa dibuat, jadi doc ada di akar Drive.") : nil
            return .saved(path: rootDestination, docURL: url, folderURL: nil, note: note)
        }
        guard larkCLIInstalled else { return .needsTool }
        if connection?.state == .needsLogin { return .needsLogin(reason: L("Lark belum terhubung")) }
        let account = connection.flatMap { $0.account.isEmpty ? nil : $0.account }
        if connection?.missingScopes.contains("drive:drive") == true || connection?.detail.contains("drive:drive") == true {
            return .ready(account: account, destination: rootDestination,
                          note: L("Untuk menyimpan di folder MeetRecorder, hubungkan ulang Lark dan izinkan akses Drive."))
        }
        return .ready(account: account, destination: folderDestination, note: nil)
    }
}

/// Worker errors about Lark, in words a user can act on.
public enum LarkErrorText {
    public static func friendly(_ stderr: String) -> String {
        let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        if lower.contains("99991663") || lower.contains("99991668") || lower.contains("login again") || lower.contains("token expired") {
            return L("Login Lark kedaluwarsa. Hubungkan ulang di Pengaturan › Koneksi.")
        }
        if let range = text.range(of: #"izin Lark kurang: ([^(]+)"#, options: .regularExpression) {
            let scopes = text[range].replacingOccurrences(of: "izin Lark kurang: ", with: "").trimmingCharacters(in: .whitespaces)
            return L("Lark belum memberi izin yang dibutuhkan (\(scopes)). Hubungkan ulang dan setujui izinnya.")
        }
        if lower.contains("timed out") || lower.contains("connectionerror") || lower.contains("network") {
            return L("Tidak bisa menghubungi Lark. Cek internet lalu coba lagi.")
        }
        let last = text.split(separator: "\n").last.map(String.init) ?? text
        return last.replacingOccurrences(of: "gagal kirim: ", with: "")
    }
}
