import RecorderCore
import SwiftUI

/// Settings → Koneksi: is each account the app needs signed in? L("Hubungkan") opens Terminal for the login.
struct ConnectionsView: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        ScrollView { content }
            .onAppear { model.checkConnectionsIfStale() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Koneksi").font(.headline)
                Spacer()
                if model.checkingConnections {
                    ProgressView().controlSize(.small)
                } else if let checked = model.connections?.checkedDate {
                    Text("Dicek \(Clock.time.string(from: checked))").font(.caption).foregroundStyle(.secondary)
                }
                Button("Cek sekarang") { Task { await model.checkConnections() } }
                    .disabled(model.checkingConnections)
            }
            Text("Akun yang dipakai MeetRecorder. Login dilakukan di Terminal dan browser Anda; app tidak pernah menyimpan password.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SummaryEngineCard(model: model)
            PrivacyCard(model: model)
            VoiceCard(model: model)
            if let connections = model.connections {
                VStack(spacing: 0) {
                    ForEach(connections.items) { item in
                        ConnectionRow(item: item, busy: model.checkingConnections) { model.connect(item) }
                        if item.id == "lark" { larkFolderRow }
                        if item.id != connections.items.last?.id { Divider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
            } else {
                Text(model.checkingConnections ? L("Memeriksa akun…") : L("Belum dicek — tekan Cek sekarang."))
                    .foregroundStyle(.secondary)
            }
            MCPCard(model: model)
            if let error = model.connectionsError {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(16)
    }
}

extension ConnectionsView {
    /// Where meeting docs go in Lark, with a shortcut to the folder.
    @ViewBuilder var larkFolderRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 22)
            if let folder = model.larkFolder {
                Text("Catatan meeting disimpan di **Drive › \(folder.name)**").font(.caption)
                Spacer()
                Button("Buka folder") { model.openLarkFolder() }.controlSize(.small)
            } else {
                Text("Catatan meeting akan disimpan di **Drive › MeetRecorder** (folder dibuat saat penyimpanan pertama).")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        if model.edition == .full { autoSaveRow }
    }

    /// Full edition: each new meeting lands in Lark by itself, as a private doc only.
    var autoSaveRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: Binding(get: { model.autoSaveLark }, set: { on in Task { await model.setAutoSaveLark(on) } })) {
                Text("Simpan otomatis setiap meeting ke Lark").font(.caption.weight(.semibold))
            }
            .toggleStyle(.switch).controlSize(.small)
            Text("Begitu ringkasan selesai, catatan dan transkrip disimpan sebagai doc pribadi. Tidak dibagikan ke grup, Hermes tidak di-mention, tidak ada task yang dibuat. Berlaku untuk meeting setelah ini dinyalakan.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 40).padding(.horizontal, 10).padding(.bottom, 10)
    }
}

struct ConnectionRow: View {
    let item: Connection
    let busy: Bool
    let connect: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.body.weight(.semibold))
                Text(item.purpose).font(.caption).foregroundStyle(.secondary)
                if !item.account.isEmpty { Text(item.account).font(.caption) }
                Text(item.detail).font(.caption).foregroundStyle(item.state == .ok ? Color.secondary : color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if let label = buttonLabel {
                Button(label, action: connect).disabled(busy)
            }
        }
        .padding(10)
    }

    private var buttonLabel: String? {
        guard !item.loginCommand.isEmpty else { return nil }
        return switch item.state {
        case .needsLogin: L("Hubungkan")
        case .warning: L("Login ulang")
        case .ok, .unknown: nil
        }
    }

    private var icon: String {
        switch item.state {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .needsLogin: "xmark.octagon.fill"
        case .unknown: "questionmark.circle"
        }
    }

    private var color: Color {
        switch item.state {
        case .ok: .green
        case .warning: .orange
        case .needsLogin: .red
        case .unknown: .gray
        }
    }
}
