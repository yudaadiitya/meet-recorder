import RecorderCore
import SwiftUI

/// Settings → Doc rutin: meetings that have their own running doc (one doc per month, one block per day).
struct RoutinesView: View {
    @ObservedObject var model: LibraryModel
    @State private var name = ""
    @State private var matchTitle = ""
    @State private var link = ""
    @State private var titleFormat = "{month} {year}"
    @State private var dateFormat = "%d/%m/%Y"
    @State private var linkCategory = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Doc rutin").font(.headline)
                Text("Untuk meeting yang catatannya ditulis di satu doc bersama (misalnya stand-up mingguan), ringkasan per kategori ikut ditambahkan ke doc itu dengan awalan 🤖. App hanya menambah di akhir tiap kategori pada blok tanggal yang sudah ada; tidak pernah menghapus atau membuat blok tanggal.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                existing
                form
            }
            .padding(16)
        }
        .onAppear { model.loadRoutineRules() }
    }

    @ViewBuilder private var existing: some View {
        if model.routineRules.isEmpty {
            Text("Belum ada aturan.").foregroundStyle(.secondary)
        } else {
            VStack(spacing: 0) {
                ForEach(model.routineRules) { rule in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.name).font(.body.weight(.semibold))
                            Text("Judul kalender memuat “\(rule.matchTitle)”").font(.caption).foregroundStyle(.secondary)
                            Text("Judul doc \(rule.docTitleFormat) · tanggal \(rule.dateFormat)").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Hapus", role: .destructive) { Task { await model.removeRoutineRule(rule.name) } }
                    }
                    .padding(10)
                    if rule.id != model.routineRules.last?.id { Divider() }
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(nsColor: .separatorColor)))
        }
    }

    @ViewBuilder private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tambah atau ganti aturan").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            TextField("Nama (mis. Stand-up)", text: $name).textFieldStyle(.roundedBorder)
            TextField("Judul kalender memuat… (mis. Weekly Stand-up)", text: $matchTitle).textFieldStyle(.roundedBorder)
            HStack {
                TextField("Tempel tautan doc bulan ini dari wiki Lark", text: $link).textFieldStyle(.roundedBorder)
                Button("Periksa") {
                    Task {
                        await model.resolveRoutineLink(link)
                        if let suggestion = model.routineResolve?.suggestedTitleFormat { titleFormat = suggestion }
                    }
                }
                .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || model.routineBusy)
            }
            if model.routineBusy { ProgressView().controlSize(.small) }
            if let answer = model.routineResolve {
                if answer.ok {
                    Label("Doc “\(answer.title ?? "")” ditemukan; doc bulanan lain dicari di folder yang sama.", systemImage: "checkmark.circle.fill")
                        .font(.caption).foregroundStyle(.green)
                } else {
                    Label(answer.error ?? L("Gagal memeriksa tautan."), systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
                }
            }
            DisclosureGroup("Format lanjutan") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Format judul doc bulanan", text: $titleFormat).textFieldStyle(.roundedBorder)
                    Text("{month} = nama bulan Indonesia, {year} = tahun. Contoh: “Oktober 2026”.").font(.caption2).foregroundStyle(.secondary)
                    TextField("Format judul tanggal", text: $dateFormat).textFieldStyle(.roundedBorder)
                    Text("%d/%m/%Y menghasilkan 05/10/2026.").font(.caption2).foregroundStyle(.secondary)
                    TextField("Kategori untuk tautan catatan lengkap (kosong = tidak ada)", text: $linkCategory).textFieldStyle(.roundedBorder)
                }
                .padding(.top, 4)
            }
            HStack {
                Spacer()
                Button("Simpan aturan") {
                    Task {
                        await model.saveRoutineRule(name: name.trimmingCharacters(in: .whitespaces),
                                                    matchTitle: matchTitle.trimmingCharacters(in: .whitespaces),
                                                    titleFormat: titleFormat, dateFormat: dateFormat, linkCategory: linkCategory)
                        if model.routineResolve == nil { name = ""; matchTitle = ""; link = "" }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || matchTitle.trimmingCharacters(in: .whitespaces).isEmpty
                          || model.routineResolve?.ok != true || model.routineBusy)
            }
        }
    }
}
