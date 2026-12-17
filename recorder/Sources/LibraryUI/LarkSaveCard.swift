import RecorderCore
import SwiftUI

/// "Simpan ke Lark Docs": one card that says what will happen, what is missing, and where the doc ends up.
struct LarkSaveCard: View {
    @ObservedObject var model: LibraryModel
    let meeting: MeetingSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.larkSaveStatus {
            case .needsTool:
                title(L("Simpan ke Lark Docs"), icon: "doc.text")
                explanation
                HStack {
                    Button("Pasang Lark CLI…") { model.showSettings(.setup) }.buttonStyle(.glassPrimary)
                    Text("Satu kali saja, lewat Pengaturan › Persiapan.").font(.caption).foregroundStyle(Theme.text2)
                }
            case .needsLogin(let reason):
                title(L("Simpan ke Lark Docs"), icon: "doc.text")
                explanation
                HStack {
                    Button("Hubungkan Lark") { model.connectLark() }.buttonStyle(.glassPrimary)
                    Text("\(reason). Terminal akan terbuka; login di browser, lalu kembali ke sini.")
                        .font(.caption).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                }
            case .ready(let account, let destination, let note):
                title(L("Simpan ke Lark Docs"), icon: "doc.text")
                Text(markdown(account.map { L("Akan dibuat di **\(destination)** atas nama **\($0)**. Hanya Anda yang bisa melihatnya.") }
                              ?? L("Akan dibuat di **\(destination)**. Hanya Anda yang bisa melihatnya.")))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                if let note { noteLabel(note, action: L("Hubungkan ulang")) { model.connectLark() } }
                HStack {
                    Button {
                        Task { await model.savePersonal() }
                    } label: {
                        Label("Simpan ke Lark", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.glassPrimary)
                    .disabled(model.busy || model.summaryIsStale)
                    if model.summaryIsStale {
                        Text("Buat ulang ringkasan dulu supaya koreksi ikut tersimpan.").font(.caption).foregroundStyle(Theme.text2)
                    }
                }
            case .saved(let path, let docURL, let folderURL, let note):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
                    Text("Tersimpan di Lark").font(.headline)
                    if let when = savedAt { Text("· \(when)").foregroundStyle(Theme.text2) }
                }
                Label {
                    Text("\(path) › \(docTitle)").font(.callout).textSelection(.enabled)
                } icon: { Image(systemName: "folder") }
                Label("Hanya Anda yang bisa melihat. Bagikan sendiri dari Lark kalau perlu.", systemImage: "lock")
                    .font(.caption).foregroundStyle(Theme.text2)
                if let note { noteLabel(note, action: nil, perform: nil) }
                HStack {
                    Button("Buka doc") { if let url = URL(string: docURL) { NSWorkspace.shared.open(url) } }
                        .buttonStyle(.glassPrimary)
                    if folderURL != nil { Button("Buka folder MeetRecorder") { model.openLarkFolder() } }
                }
            }
            if let error = model.larkSaveError {
                noteLabel(error, action: L("Hubungkan ulang")) { model.connectLark() }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.border))
    }

    /// Bold parts inside text built at runtime (string interpolation is not parsed as markdown).
    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }

    private func title(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.headline)
    }

    private var explanation: some View {
        Text("Ringkasan, keputusan, action item, dan transkrip disimpan sebagai doc di Lark **milik Anda sendiri**, di folder **Drive › MeetRecorder**. Tidak dibagikan ke siapa pun.")
            .font(.callout).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
    }

    private func noteLabel(_ text: String, action: String?, perform: (() -> Void)?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warning)
                .fixedSize(horizontal: false, vertical: true)
            if let action, let perform { Button(action, action: perform).controlSize(.small) }
        }
    }

    private var docTitle: String {
        let started = meeting.startedAt
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        let stamp = formatter.string(from: started)
        return meeting.visibility == .privat ? L("Catatan meeting \(stamp)") : L("[Meeting] \(meeting.title) — \(stamp)")
    }

    private var savedAt: String? {
        guard let created = model.publish?.created_at, let date = ISO8601DateFormatter().date(from: created) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "id_ID")
        formatter.dateFormat = "d MMM yyyy HH:mm"
        return formatter.string(from: date)
    }
}
