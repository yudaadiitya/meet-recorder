import RecorderCore
import SwiftUI

public enum SettingsTab: Hashable, Sendable {
    case setup, detection, routines, templates, vocabulary, connections, appearance
}

/// Settings window: vocabulary editor + account connections.
public struct SettingsView: View {
    let url: URL
    @ObservedObject var model: LibraryModel

    public init(url: URL, model: LibraryModel) {
        self.url = url
        self.model = model
    }

    public var body: some View {
        TabView(selection: $model.settingsTab) {
            SetupView(model: model)
                .tabItem { Label("Persiapan", systemImage: "checklist") }
                .tag(SettingsTab.setup)
            DetectionView(model: model)
                .tabItem { Label("Deteksi", systemImage: "waveform.badge.magnifyingglass") }
                .tag(SettingsTab.detection)
            if model.edition == .full {
                RoutinesView(model: model)
                    .tabItem { Label("Doc rutin", systemImage: "doc.badge.gearshape") }
                    .tag(SettingsTab.routines)
            }
            TemplatesView(model: model)
                .tabItem { Label("Template", systemImage: "doc.text.below.ecg") }
                .tag(SettingsTab.templates)
            VocabularyEditor(url: url)
                .tabItem { Label("Kosakata", systemImage: "text.book.closed") }
                .tag(SettingsTab.vocabulary)
            ConnectionsView(model: model)
                .tabItem { Label("Koneksi", systemImage: "person.badge.key") }
                .tag(SettingsTab.connections)
            AppearanceView(model: model)
                .tabItem { Label("Tampilan", systemImage: "circle.lefthalf.filled") }
                .tag(SettingsTab.appearance)
        }
        .padding(12)
        .frame(minWidth: 600, minHeight: 520)
    }
}

/// Editor for worker/vocabulary.txt (used by the next transcript and by "Proses ulang").
struct VocabularyEditor: View {
    let url: URL
    @State private var text = ""
    @State private var loadedModified: Date?
    @State private var message = ""
    @State private var confirmOverwrite = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Kosakata").font(.headline)
            Text("Satu istilah per baris (nama produk, fitur, anggota tim). Koreksi salah dengar: `Istilah <= salah1, salah2`. Baris diawali # diabaikan. Berlaku untuk transkrip berikutnya dan saat Proses ulang.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .border(Color(nsColor: .separatorColor))
            HStack {
                Text(message).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Muat ulang", action: load)
                Button("Simpan") { save(force: false) }.keyboardShortcut("s")
            }
        }
        .padding(16)
        .onAppear(perform: load)
        .confirmationDialog("vocabulary.txt berubah di disk sejak dibuka.", isPresented: $confirmOverwrite) {
            Button("Timpa dengan versi ini", role: .destructive) { save(force: true) }
            Button("Batal", role: .cancel) {}
        }
    }

    private var modifiedOnDisk: Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func load() {
        text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        loadedModified = modifiedOnDisk
        message = url.path
    }

    private func save(force: Bool) {
        guard force || modifiedOnDisk == loadedModified else {
            confirmOverwrite = true
            return
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            loadedModified = modifiedOnDisk
            message = L("Tersimpan \(Clock.time.string(from: Date()))")
        } catch {
            message = L("Gagal menyimpan: \(error.localizedDescription)")
        }
    }
}
