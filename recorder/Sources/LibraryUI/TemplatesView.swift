import RecorderCore
import SwiftUI

/// Settings → Template: summary formats per kind of meeting. Built-in ones are read-only (copy to change);
/// own templates can be added, edited and removed. Keywords in a meeting title pick the template automatically.
struct TemplatesView: View {
    @ObservedObject var model: LibraryModel
    @State private var selection: String?
    @State private var draft = Draft()
    @State private var saving = false

    struct Draft: Equatable {
        var id: String?
        var name = ""
        var keywords = ""
        var instructions = ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Template ringkasan").font(.headline)
            Text("Tiap jenis meeting bisa punya format ringkasan sendiri. Template dipilih otomatis bila salah satu kata kuncinya ada di judul meeting (template Anda diutamakan); bisa juga diganti per meeting di tab Ringkasan.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 12) {
                VStack(spacing: 6) {
                    List(selection: $selection) {
                        Section("Bawaan") { ForEach(model.templates.filter(\.builtin)) { Text($0.name).tag($0.id) } }
                        Section("Buatan Anda") {
                            ForEach(model.templates.filter { !$0.builtin }) { Text($0.name).tag($0.id) }
                            if !model.templates.contains(where: { !$0.builtin }) {
                                Text("Belum ada").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: 190)
                    Button {
                        selection = nil
                        draft = Draft(name: L("Template baru"), instructions: "- summary: …\n- decisions: …\n- action_items: …")
                    } label: { Label(L("Template baru"), systemImage: "plus") }
                }
                editor.frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .padding(16)
        .task { await model.loadTemplates() }
        .onChange(of: selection) { _, id in
            guard let t = model.templates.first(where: { $0.id == id }) else { return }
            draft = Draft(id: t.builtin ? nil : t.id, name: t.name, keywords: t.keywords.joined(separator: ", "),
                          instructions: t.instructions)
        }
    }

    private var selected: SummaryTemplate? { model.templates.first { $0.id == selection } }

    @ViewBuilder private var editor: some View {
        if let t = selected, t.builtin {
            VStack(alignment: .leading, spacing: 8) {
                Text(t.name).font(.title3.weight(.semibold))
                if !t.keywords.isEmpty { field(L("Kata kunci judul")) { Text(t.keywords.joined(separator: ", ")).textSelection(.enabled) } }
                field(L("Arahan untuk ringkasan")) {
                    Text(t.instructions.isEmpty ? L("Tanpa arahan tambahan: ringkasan umum.") : t.instructions)
                        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Button("Buat salinan untuk diubah") {
                    selection = nil
                    draft = Draft(name: L("\(t.name) (saya)"), keywords: t.keywords.joined(separator: ", "), instructions: t.instructions)
                }
            }
        } else if selection != nil || !draft.name.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                field(L("Nama")) { TextField(L("mis. Review desain"), text: $draft.name).textFieldStyle(.roundedBorder) }
                field(L("Kata kunci judul (pisahkan dengan koma)")) {
                    TextField("mis. desain, design review", text: $draft.keywords).textFieldStyle(.roundedBorder)
                }
                field(L("Arahan untuk ringkasan")) {
                    TextEditor(text: $draft.instructions)
                        .font(.system(.callout, design: .monospaced))
                        .frame(minHeight: 160)
                        .border(Color(nsColor: .separatorColor))
                }
                HStack {
                    if let id = draft.id {
                        Button("Hapus", role: .destructive) {
                            Task { await model.removeTemplate(id); selection = nil; draft = Draft() }
                        }
                    }
                    Spacer()
                    Button("Simpan") {
                        saving = true
                        Task {
                            if await model.saveTemplate(id: draft.id, name: draft.name, keywords: draft.keywords,
                                                        instructions: draft.instructions) {
                                selection = model.templates.last { !$0.builtin && $0.name == draft.name.trimmingCharacters(in: .whitespaces) }?.id
                            }
                            saving = false
                        }
                    }
                    .keyboardShortcut("s")
                    .disabled(saving || draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } else {
            Text("Pilih template di kiri untuk melihat isinya.").foregroundStyle(.secondary)
        }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            content()
        }
    }
}
