import RecorderCore
import SwiftUI

/// Settings → Persiapan: everything MeetRecorder needs on this Mac, each with a button that fixes it.
struct SetupView: View {
    @ObservedObject var model: LibraryModel
    @State private var name = ""

    private let groupTitles = ["alat": L("Alat"), "model": L("Model transkripsi"), "worker": L("Latar belakang"), "profil": L("Profil")]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                card(L("Aplikasi meeting")) {
                    DetectionView(model: model, compact: true).padding(10)
                }
                if let report = model.setup {
                    ForEach(report.groups, id: \.0) { group, items in
                        card(groupTitles[group] ?? group.capitalized) {
                            ForEach(items) { item in
                                SetupRow(item: item, model: model, name: $name)
                                if item.id != items.last?.id { Divider() }
                            }
                        }
                    }
                } else {
                    Text(model.checkingSetup ? L("Memeriksa Mac Anda…") : L("Belum dicek — tekan Cek ulang.")).foregroundStyle(.secondary)
                }
                card(L("Izin macOS")) { permissions }
                if let error = model.setupError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(16)
        }
        .onAppear {
            model.refreshPermissions()
            model.acceptShownDetectApps()
            Task { await model.refreshSetup() }
            name = model.setup?.items.first { $0.id == "profile" }?.detail ?? ""
        }
    }

    @ViewBuilder private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Persiapan").font(.headline)
                if let report = model.setup {
                    let ready = report.ready
                    Text(ready ? L("Semua kebutuhan wajib sudah siap.") : L("Selesaikan yang bertanda wajib agar app bisa merekam dan membuat transkrip."))
                        .font(.caption).foregroundStyle(ready ? .green : .orange)
                }
            }
            Spacer()
            if model.checkingSetup { ProgressView().controlSize(.small) }
            Button("Cek ulang") { Task { await model.refreshSetup() } }.disabled(model.checkingSetup)
        }
    }

    @ViewBuilder private var permissions: some View {
        PermissionRow(title: L("Mikrofon"), detail: L("Merekam suara Anda"), state: model.micPermission,
                      grant: { model.requestMicrophone() }, openSettings: { model.openPrivacyPane("Privacy_Microphone") })
        Divider()
        PermissionRow(title: L("Notifikasi"), detail: L("Menanyakan apakah meeting direkam"), state: model.notificationPermission,
                      grant: nil, openSettings: { model.openPrivacyPane("Privacy_Notifications") })
        Divider()
        PermissionRow(title: L("Kalender Apple"), detail: L("Judul dan peserta rapat dari Apple Calendar tanpa CLI tambahan"),
                      state: model.calendarPermission,
                      grant: { model.requestCalendar() }, openSettings: { model.openPrivacyPane("Privacy_Calendars") })
        Divider()
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "waveform.badge.mic").foregroundStyle(.secondary).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text("Rekam audio sistem").font(.body.weight(.semibold))
                Text("Suara peserta meeting. macOS menanyakannya saat rekaman pertama; kalau tertolak, aktifkan di Pengaturan Sistem.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Buka Pengaturan Sistem") { model.openPrivacyPane("Privacy_AudioCapture") }
        }
        .padding(10)
    }

    private func card<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            VStack(spacing: 0) { content() }
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        }
    }
}

struct SetupRow: View {
    let item: SetupItem
    @ObservedObject var model: LibraryModel
    @Binding var name: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: item.isOK ? "checkmark.circle.fill" : (item.required ? "xmark.octagon.fill" : "circle.dashed"))
                .foregroundStyle(item.isOK ? .green : (item.required ? .red : .gray)).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.body.weight(.semibold))
                    if item.required && !item.isOK { Text("wajib").font(.caption2).foregroundStyle(.red) }
                }
                Text(item.purpose).font(.caption).foregroundStyle(.secondary)
                if item.id.hasPrefix("model-"), model.setupBusy == item.id, let progress = model.modelProgress, progress.model == item.id.replacingOccurrences(of: "model-", with: "") {
                    ProgressView(value: progress.fraction).frame(maxWidth: 260)
                    Text("\(Int(progress.fraction * 100))%").font(.caption2).foregroundStyle(.secondary)
                } else {
                    Text(item.detail).font(.caption).foregroundStyle(item.isOK ? Color.secondary : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if item.id == "profile" { profileField }
            }
            Spacer()
            if let action = item.action, action.kind != .profile {
                if model.setupBusy == item.id {
                    ProgressView().controlSize(.small)
                } else {
                    Button(action.label) { model.runSetupAction(item) }.disabled(model.setupBusy != nil)
                }
            }
        }
        .padding(10)
    }

    @ViewBuilder private var profileField: some View {
        HStack {
            TextField("Nama lengkap", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            Button("Simpan") { Task { await model.saveUserName(name) } }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || name == item.detail)
        }
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let state: LibraryModel.PermissionState
    let grant: (() -> Void)?
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: state == .granted ? "checkmark.circle.fill" : (state == .denied ? "xmark.octagon.fill" : "questionmark.circle"))
                .foregroundStyle(state == .granted ? .green : (state == .denied ? .red : .gray)).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch state {
            case .granted: EmptyView()
            case .notDetermined where grant != nil: Button("Izinkan") { grant?() }
            default: Button("Buka Pengaturan Sistem", action: openSettings)
            }
        }
        .padding(10)
    }
}
