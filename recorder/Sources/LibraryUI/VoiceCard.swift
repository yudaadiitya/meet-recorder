import RecorderCore
import SwiftUI

/// Settings › Koneksi: recognise participants by voice. Suggestions only; voiceprints stay on this Mac.
struct VoiceCard: View {
    @ObservedObject var model: LibraryModel
    @State private var confirmDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { model.voiceSuggest }, set: { on in Task { await model.setVoiceSuggest(on) } })) {
                Text("Kenali suara peserta").font(.subheadline.weight(.semibold))
            }
            .toggleStyle(.switch)
            Text("Setelah Anda memberi nama pembicara sekali, suaranya dikenali di meeting berikutnya dan namanya disarankan. Nama baru tersimpan setelah Anda menekan ✓. Sidik suara (ciri angka, bukan rekaman) hanya disimpan di Mac ini, tidak dikirim ke AI atau Lark. Sidik suara termasuk data biometrik: beri tahu rekan Anda.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.voiceSuggest || !model.voicePeople.isEmpty {
                if model.voicePeople.isEmpty {
                    Text("Belum ada sidik suara. Beri nama pembicara di sebuah meeting untuk memulai.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(model.voicePeople) { person in
                            HStack {
                                Text(person.name).strikethrough(person.forgotten).foregroundStyle(person.forgotten ? .secondary : .primary)
                                Text("\(person.meetings) meeting").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button(person.forgotten ? L("Izinkan lagi") : L("Lupakan")) {
                                    Task { await model.forgetVoice(person, forget: !person.forgotten) }
                                }
                                .controlSize(.small)
                            }
                            .padding(.vertical, 4)
                            if person.id != model.voicePeople.last?.id { Divider() }
                        }
                    }
                }
                HStack {
                    Spacer()
                    Button("Hapus semua data suara…", role: .destructive) { confirmDelete = true }.controlSize(.small)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        .task { await model.loadVoicePeople() }
        .confirmationDialog(L("Hapus semua sidik suara?"), isPresented: $confirmDelete) {
            Button("Hapus dan matikan", role: .destructive) { Task { await model.forgetAllVoices() } }
            Button("Batal", role: .cancel) {}
        } message: {
            Text("Semua sidik suara di semua meeting dihapus dan fitur ini dimatikan. Nama yang sudah Anda beri di transkrip tetap ada.")
        }
    }
}
