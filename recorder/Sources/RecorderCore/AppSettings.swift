import Foundation

/// `~/Library/Application Support/MeetRecorder/settings.json`, written by `meetworker settings-set`
/// (the worker is the only writer). Missing or broken file = defaults, so the app always starts.
public struct AppSettings: Equatable, Sendable {
    public static let defaultApps = ["arc", "lark"]

    public var userName: String?
    public var externalSessionsDir: URL?
    public var modelsDir: URL?
    public var retentionDays: Int
    public var workerDir: URL?
    public var detectApps: [String]
    /// The user chose the meeting apps (first-run step in Persiapan).
    public var detectConfirmed: Bool
    /// Who writes the summaries: claude | codex | api | openai_compat (Ollama / LM Studio / OpenAI / OpenRouter).
    public var summaryEngine: String
    public var apiModel: String
    public var openaiBaseURL: String
    public var openaiModel: String
    /// Mask sensitive data before the transcript goes to the summary engine.
    public var redact: Bool
    /// Language of AI-written summaries: "id" or "en".
    public var summaryLanguage: String
    /// Whisper transcription language ("auto", "id", "en", ...); nil = edition default ("id" in full, "auto" in personal).
    public var sttLanguage: String?
    /// Full edition: every new meeting's notes go to a private Lark doc right after the summary.
    public var autoSaveLark: Bool
    /// Suggest participant names by voice; nil = the edition's default (on in the full edition).
    public var voiceSuggest: Bool?

    public init(userName: String? = nil, externalSessionsDir: URL? = nil, modelsDir: URL? = nil, retentionDays: Int = 30,
                workerDir: URL? = nil, detectApps: [String] = AppSettings.defaultApps, detectConfirmed: Bool = false,
                summaryEngine: String = "claude", apiModel: String = "claude-sonnet-5-5",
                openaiBaseURL: String = "http://localhost:11434/v1", openaiModel: String = "llama3.1",
                redact: Bool = true, summaryLanguage: String = "id", sttLanguage: String? = nil,
                autoSaveLark: Bool = false, voiceSuggest: Bool? = nil) {
        self.userName = userName
        self.externalSessionsDir = externalSessionsDir
        self.modelsDir = modelsDir
        self.retentionDays = retentionDays
        self.workerDir = workerDir
        self.detectApps = detectApps
        self.detectConfirmed = detectConfirmed
        self.summaryEngine = summaryEngine
        self.apiModel = apiModel
        self.openaiBaseURL = openaiBaseURL
        self.openaiModel = openaiModel
        self.redact = redact
        self.summaryLanguage = summaryLanguage
        self.sttLanguage = sttLanguage
        self.autoSaveLark = autoSaveLark
        self.voiceSuggest = voiceSuggest
    }

    public func effectiveSTTLanguage(edition: Edition) -> String {
        if let sttLanguage, !sttLanguage.isEmpty { return sttLanguage }
        return edition == .full ? "id" : "auto"
    }

    private struct File: Decodable {
        var schema: String?
        var user_name: String?
        var external_sessions_dir: String?
        var models_dir: String?
        var retention_days: Int?
        var worker_dir: String?
        var detect_apps: [String]?
        var detect_confirmed: Bool?
        var summary_engine: String?
        var api_model: String?
        var openai_base_url: String?
        var openai_model: String?
        var redact: Bool?
        var summary_language: String?
        var stt_language: String?
        var auto_save_lark: Bool?
        var voice_suggest: Bool?
    }

    public static func load(from stateDir: URL) -> AppSettings {
        guard let data = try? Data(contentsOf: stateDir.appendingPathComponent("settings.json")),
              let file = try? JSONDecoder().decode(File.self, from: data), file.schema == "meetrec.settings.v1"
        else { return AppSettings() }
        func url(_ path: String?) -> URL? { path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } }
        let name = file.user_name?.trimmingCharacters(in: .whitespaces)
        let baseURL = file.openai_base_url?.trimmingCharacters(in: .whitespaces)
        let openModel = file.openai_model?.trimmingCharacters(in: .whitespaces)
        let stt = file.stt_language?.trimmingCharacters(in: .whitespaces)
        return AppSettings(userName: name?.isEmpty == false ? name : nil, externalSessionsDir: url(file.external_sessions_dir),
                           modelsDir: url(file.models_dir), retentionDays: file.retention_days ?? 30,
                           workerDir: url(file.worker_dir), detectApps: file.detect_apps ?? defaultApps,
                           detectConfirmed: file.detect_confirmed ?? false,
                           summaryEngine: file.summary_engine ?? "claude", apiModel: file.api_model ?? "claude-sonnet-5-5",
                           openaiBaseURL: baseURL?.isEmpty == false ? baseURL! : "http://localhost:11434/v1",
                           openaiModel: openModel?.isEmpty == false ? openModel! : "llama3.1",
                           redact: file.redact ?? true, summaryLanguage: file.summary_language ?? "id",
                           sttLanguage: stt?.isEmpty == false ? stt : nil,
                           autoSaveLark: file.auto_save_lark ?? false, voiceSuggest: file.voice_suggest)
    }

    /// The mount point to test before using the external folder: /Volumes/<name>, else the folder's parent.
    public var externalVolume: URL? {
        guard let external = externalSessionsDir else { return nil }
        let parts = external.pathComponents
        if parts.count >= 3, parts[1] == "Volumes" { return URL(fileURLWithPath: "/Volumes/" + parts[2]) }
        return external.deletingLastPathComponent()
    }

    /// Where new recordings go: the external disk while it is mounted, otherwise the internal folder.
    public func recordingRoot(internalRoot: URL, isMounted: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        if let external = externalSessionsDir, let volume = externalVolume, isMounted(volume) { return external }
        return internalRoot
    }

    public func sessionRoots(internalRoot: URL) -> [URL] {
        (externalSessionsDir.map { [$0] } ?? []) + [internalRoot]
    }
}
