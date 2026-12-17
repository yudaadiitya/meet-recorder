import RecorderCore
import SwiftUI

/// Settings → Koneksi: let Claude Code, Codex or another MCP client read the meeting library (read-only).
struct MCPCard: View {
    @ObservedObject var model: LibraryModel
    @State private var includePrivate = false
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Akses dari agen AI (MCP)").font(.subheadline.weight(.semibold))
            Text("Agen seperti Claude Code atau Codex bisa membaca daftar meeting, ringkasan, transkrip, dan action item Anda (hanya baca), misalnya untuk menjawab \u{201C}apa keputusan soal X minggu lalu?\u{201D}. Isinya ikut dikirim ke penyedia AI agen tersebut saat dipakai.")
                .font(.caption).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            Toggle("Sertakan meeting privat", isOn: $includePrivate).toggleStyle(.checkbox).font(.caption)
            HStack {
                Button("Hubungkan ke Claude Code") { model.registerMCP(client: "claude", includePrivate: includePrivate) }
                Button("Hubungkan ke Codex") { model.registerMCP(client: "codex", includePrivate: includePrivate) }
                Button(copied ? L("Tersalin") : L("Salin konfigurasi")) {
                    model.copyMCPConfig(includePrivate: includePrivate)
                    copied = true
                }
                .help("JSON mcpServers untuk Claude Desktop, Cursor, dan app lain")
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border))
        .onChange(of: includePrivate) { _, _ in copied = false }
    }
}
