import RecorderCore
import SwiftUI

/// Which apps count as a meeting when they start using the microphone. Used in Settings → Deteksi and, compact,
/// as the first-run step in Persiapan.
struct DetectionView: View {
    @ObservedObject var model: LibraryModel
    var compact = false

    private var installed: [MeetingApp] { MeetingAppCatalog.installed(AppDefaults.isInstalled) }
    private var custom: [String] { model.detectApps.filter { id in !MeetingAppCatalog.all.contains { $0.id == id } } }
    private var defaultBrowser: String? { AppDefaults.defaultBrowserBundleID.flatMap { MeetingAppCatalog.app(forBundleID: $0)?.id ?? $0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !compact {
                Text("Aplikasi meeting").font(.headline)
            }
            Text("MeetRecorder menanyakan apakah meeting direkam saat salah satu aplikasi yang dicentang mulai memakai mikrofon. Untuk Google Meet atau meeting lain di web, centang browser yang Anda pakai.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            list
            HStack {
                Button { model.addCustomDetectApp() } label: { Label("Tambah aplikasi lain…", systemImage: "plus") }
                Spacer()
                if compact && !model.detectConfirmed {
                    Button("Pakai pilihan ini") { Task { await model.confirmDetect() } }.buttonStyle(.borderedProminent)
                        .disabled(model.detectApps.isEmpty)
                }
            }
            if model.detectionNeedsRestart && model.detectConfirmed {
                HStack {
                    Label("Berlaku setelah MeetRecorder dibuka ulang.", systemImage: "arrow.clockwise").font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Buka ulang sekarang") { model.relaunch() }.disabled(model.recording != nil)
                }
            }
            if !compact {
                Text("Arc dan Lark sudah diuji pada meeting sungguhan; aplikasi lain memakai pengenal resminya dan bisa dicoba.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(compact ? 0 : 16)
    }

    private var list: some View {
        VStack(spacing: 0) {
            let rows: [(id: String, name: String, note: String?)] =
                installed.map { ($0.id, $0.name, $0.id == defaultBrowser ? "browser default" : ($0.verified ? nil : L("belum diuji"))) }
                + custom.map { ($0, AppDefaults.appName(bundleID: $0) ?? $0, "ditambahkan") }
            if rows.isEmpty {
                Text("Tidak ada browser atau aplikasi meeting yang dikenali — pakai Tambah aplikasi lain.")
                    .font(.caption).foregroundStyle(.secondary).padding(10)
            }
            ForEach(rows, id: \.id) { row in
                HStack {
                    Toggle(isOn: Binding(get: { model.detectApps.contains(row.id) },
                                         set: { value in Task { await model.setDetect(row.id, value) } })) {
                        Text(row.name)
                    }
                    if let note = row.note { Text(note).font(.caption2).foregroundStyle(.secondary) }
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                if row.id != rows.last?.id { Divider() }
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
    }
}
