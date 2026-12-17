import RecorderCore
import SwiftUI

struct NameMenu: View {
    let current: String?
    let suggestions: [String]
    let disabled: Bool
    var placeholder = L("Pilih nama")
    let onPick: (String?) -> Void
    @State private var askingName = false
    @State private var typed = ""

    var body: some View {
        Menu(current ?? placeholder) {
            ForEach(suggestions, id: \.self) { name in
                Button(name) { onPick(name) }
            }
            if !suggestions.isEmpty { Divider() }
            Button("Ketik nama lain…") {
                typed = current ?? ""
                askingName = true
            }
            if current != nil {
                Button("Hapus nama", role: .destructive) { onPick(nil) }
            }
        }
        .fixedSize()
        .disabled(disabled)
        .sheet(isPresented: $askingName) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Nama pembicara").font(.headline)
                TextField("Nama", text: $typed).frame(width: 260).onSubmit(submit)
                HStack {
                    Spacer()
                    Button("Batal") { askingName = false }.keyboardShortcut(.cancelAction)
                    Button("Simpan", action: submit).keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
        }
    }

    private func submit() {
        onPick(typed)
        askingName = false
    }
}

struct OrphansSheet: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Suntingan yang tidak cocok lagi").font(.headline)
            Text("Setelah proses ulang, baris aslinya tidak ditemukan. Salin teksnya ke baris yang benar, lalu hapus dari sini.")
                .font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(Array(model.annotations.orphaned.enumerated()), id: \.offset) { index, edit in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Asli [\(Clock.timestamp(edit.anchor.start))]: \(edit.anchor.text)").font(.caption).foregroundStyle(.secondary)
                        Text(edit.text).textSelection(.enabled)
                        Button("Hapus", role: .destructive) { model.removeOrphan(at: index) }.controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(minHeight: 200)
            HStack { Spacer(); Button("Tutup") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(width: 480)
    }
}
