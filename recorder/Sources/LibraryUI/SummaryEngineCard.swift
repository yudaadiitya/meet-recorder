import RecorderCore
import SwiftUI

/// Settings → Koneksi: who writes the summaries. A CLI the user is already signed in to (Claude, Codex), or their own
/// Anthropic API key (billed per use). The key is handed to the worker, which keeps it in the Keychain.
struct SummaryEngineCard: View {
    @ObservedObject var model: LibraryModel
    @State private var key = ""
    @State private var openaiURL = ""
    @State private var openaiModel = ""
    @State private var openaiKey = ""
    @State private var saving = false

    private static let engines = [
        ("claude", "Claude CLI"),
        ("codex", "Codex CLI"),
        ("api", L("Anthropic API")),
        ("openai_compat", L("OpenAI / Ollama")),
    ]
    private static let apiModels = [("claude-sonnet-5-5", L("Sonnet 5.5 — seimbang (± Rp1.000/meeting)")),
                                    ("claude-haiku-5-5", L("Haiku 5.5 — paling hemat")),
                                    ("claude-opus-5-5", L("Opus 5.5 — paling teliti"))]
    private static let presets: [(String, String, String)] = [
        ("Ollama", "http://localhost:11434/v1", "llama3.1"),
        ("LM Studio", "http://localhost:1234/v1", "local-model"),
        ("OpenAI", "https://api.openai.com/v1", "gpt-4o-mini"),
        ("OpenRouter", "https://openrouter.ai/api/v1", "anthropic/claude-sonnet-4"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Mesin ringkasan").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("", selection: Binding(get: { model.summaryEngine },
                                              set: { value in Task { await model.setSummaryEngine(value) } })) {
                    ForEach(Self.engines, id: \.0) { Text($0.1).tag($0.0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 440)
            }
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.summaryEngine == "api" { apiFields }
            if model.summaryEngine == "openai_compat" { openaiFields }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        .onAppear {
            openaiURL = model.openaiBaseURL
            openaiModel = model.openaiModel
        }
    }

    private var explanation: String {
        switch model.summaryEngine {
        case "codex": L("Memakai Codex CLI dengan akun ChatGPT/OpenAI Anda. Status login ada di baris pertama di bawah.")
        case "api": L("Memakai API key Anthropic Anda sendiri; biaya ditagih per pemakaian ke akun API Anda. Key disimpan di Keychain Mac, tidak di file.")
        case "openai_compat": L("Memakai server OpenAI-compatible: Ollama / LM Studio lokal (gratis & 100% offline, tanpa API key) atau OpenAI / OpenRouter.")
        default: L("Memakai Claude CLI dengan langganan Claude Anda (Pro/Max/Team). Tanpa biaya per meeting.")
        }
    }

    @ViewBuilder private var apiFields: some View {
        HStack {
            SecureField("sk-ant-…", text: $key).textFieldStyle(.roundedBorder)
            Button("Simpan key") {
                saving = true
                Task {
                    if await model.saveAPIKey(key) { key = "" }
                    saving = false
                }
            }
            .disabled(saving || !key.trimmingCharacters(in: .whitespaces).hasPrefix("sk-ant-"))
            Button("Hapus") { Task { await model.deleteAPIKey() } }
        }
        Picker("Model", selection: Binding(get: { model.apiModel }, set: { value in Task { await model.setAPIModel(value) } })) {
            ForEach(Self.apiModels, id: \.0) { Text($0.1).tag($0.0) }
        }
        .frame(maxWidth: 420)
        Link("Buat API key di console.anthropic.com", destination: URL(string: "https://console.anthropic.com/settings/keys")!)
            .font(.caption)
    }

    @ViewBuilder private var openaiFields: some View {
        HStack(spacing: 6) {
            Text("Preset:").font(.caption).foregroundStyle(.secondary)
            ForEach(Self.presets, id: \.0) { preset in
                Button(preset.0) {
                    openaiURL = preset.1
                    openaiModel = preset.2
                }
                .controlSize(.small)
            }
        }
        HStack {
            TextField("", text: $openaiURL, prompt: Text(verbatim: "http://localhost:11434/v1")).textFieldStyle(.roundedBorder)
            TextField("", text: $openaiModel, prompt: Text(verbatim: "llama3.1")).textFieldStyle(.roundedBorder).frame(maxWidth: 180)
            Button("Simpan") {
                saving = true
                Task {
                    _ = await model.setOpenAIConfig(baseURL: openaiURL, model: openaiModel)
                    saving = false
                }
            }
            .disabled(saving || openaiURL.trimmingCharacters(in: .whitespaces).isEmpty || openaiModel.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        HStack {
            SecureField(L("API key (opsional untuk Ollama lokal)"), text: $openaiKey).textFieldStyle(.roundedBorder)
            Button("Simpan key") {
                saving = true
                Task {
                    if await model.saveOpenAIAPIKey(openaiKey) { openaiKey = "" }
                    saving = false
                }
            }
            .disabled(saving || openaiKey.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Hapus") { Task { await model.deleteOpenAIAPIKey() } }
        }
    }
}
