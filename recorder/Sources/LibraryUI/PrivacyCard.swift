import RecorderCore
import SwiftUI

/// Settings → Koneksi: mask sensitive data before summarising, and the user's own secret words.
struct PrivacyCard: View {
    @ObservedObject var model: LibraryModel
    @State private var words = ""
    @State private var saved = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { model.redact }, set: { on in Task { await model.setRedact(on) } })) {
                Text("Samarkan data sensitif sebelum dikirim ke AI").font(.subheadline.weight(.semibold))
            }
            .toggleStyle(.switch)
            Text("Email, nomor telepon, NIK/NPWP, nomor rekening/kartu, link, dan kata rahasia di bawah diganti kode (mis. [EMAIL_1]) sebelum transkrip dikirim, lalu dikembalikan ke data asli di Mac ini. Baris transkrip bisa juga ditandai off the record lewat klik kanan.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.redact {
                Text("Kata rahasia (satu per baris: nama klien, proyek, nilai kontrak)").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $words)
                    .font(.system(.callout, design: .monospaced))
                    .frame(height: 80)
                    .border(Color(nsColor: .separatorColor))
                HStack {
                    Text(saved).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Simpan kata rahasia", action: save).controlSize(.small).disabled(words == loaded)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        .onAppear { words = loaded }
    }

    /// The user's lines, without the explanatory comment the worker puts at the top of the file.
    private var loaded: String {
        let text = (try? String(contentsOf: model.secretWordsURL, encoding: .utf8)) ?? ""
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("#") }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        let header = L("# Kata rahasia: tidak pernah dikirim ke mesin ringkasan (diganti kode, dikembalikan di Mac Anda).\n")
            + L("# Satu kata atau frasa per baris, mis. nama klien, nama proyek, nilai kontrak. Baris diawali # diabaikan.\n")
        do {
            try FileManager.default.createDirectory(at: model.secretWordsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (header + words.trimmingCharacters(in: .whitespacesAndNewlines) + "\n").write(to: model.secretWordsURL, atomically: true, encoding: .utf8)
            words = loaded
            saved = L("Tersimpan · berlaku untuk ringkasan berikutnya")
        } catch {
            saved = L("Gagal menyimpan: \(error.localizedDescription)")
        }
    }
}

/// Exactly what the engine received for this summary (after masking and leaving out off-the-record lines).
struct SentPromptView: View {
    let sent: SentPrompt?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Yang dikirim ke AI").font(.headline)
                Spacer()
                Button("Tutup", action: close).keyboardShortcut(.cancelAction)
            }
            if let sent {
                Text([sent.model.map { L("Mesin: \($0)") }, sent.template.map { L("Template: \($0)") }, sent.generatedAt]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Instruksi").font(.caption.weight(.semibold))
                        Text(sent.system).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        Divider()
                        Text("Transkrip (setelah disamarkan)").font(.caption.weight(.semibold))
                        Text(sent.prompt).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Belum ada catatan pengiriman untuk ringkasan ini (dibuat sebelum fitur ini ada). Buat ulang ringkasan untuk melihatnya.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 640, height: 520)
    }
}
