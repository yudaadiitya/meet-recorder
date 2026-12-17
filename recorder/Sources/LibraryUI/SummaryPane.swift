import RecorderCore
import SwiftUI

/// "Ringkasan" tab: review the Claude summary + action items, then send to Lark / mention Hermes.
struct SummaryPane: View {
    @ObservedObject var model: LibraryModel
    let meeting: MeetingSummary
    let onPlay: (Double) -> Void
    @State private var confirmSend = false
    @State private var writeRoutine = true
    @State private var showSent = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let label = model.busyLabel {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text(label) }
                        .foregroundStyle(Theme.text2)
                }
                content
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(sendQuestion, isPresented: $confirmSend, titleVisibility: .visible) {
            Button("Kirim") { Task { await model.send(routine: routineChosen) } }
            Button("Batal", role: .cancel) {}
        } message: {
            Text(sendExplanation)
        }
    }

    @ViewBuilder private var content: some View {
        if meeting.stage != .transcribed {
            Text("Ringkasan dibuat setelah transkrip selesai.").foregroundStyle(Theme.text2)
        } else if let summary = model.summary, summary.isOK {
            okContent(summary)
        } else if let summary = model.summary {
            failure(summary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Ringkasan belum dibuat. Worker membuatnya otomatis setelah transkrip selesai.")
                    .foregroundStyle(Theme.text2)
                Button("Buat ringkasan sekarang") { Task { await model.regenerateSummary() } }.disabled(model.busy)
            }
        }
    }

    private func failure(_ summary: SummaryDoc) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if summary.status == "auth_expired" {
                Label(model.summaryEngine == "api" ? L("API key Anthropic belum ada atau ditolak")
                      : model.summaryEngine == "codex" ? L("Codex CLI belum login") : L("Login Claude CLI kedaluwarsa"),
                      systemImage: "key").font(.headline).foregroundStyle(Theme.warning)
                Text("Buka Pengaturan › Koneksi, perbaiki di bagian Mesin ringkasan, lalu klik Buat ulang.")
            } else {
                Label("Ringkasan gagal dibuat", systemImage: "exclamationmark.triangle").font(.headline).foregroundStyle(Theme.warning)
                if let error = summary.error { Text(error).font(.caption).foregroundStyle(Theme.text2).textSelection(.enabled) }
            }
            Button("Buat ulang ringkasan") { Task { await model.regenerateSummary() } }.disabled(model.busy)
        }
    }

    @ViewBuilder private func okContent(_ summary: SummaryDoc) -> some View {
        if model.summaryIsStale {
            HStack {
                Label("Transkrip sudah dikoreksi setelah ringkasan ini dibuat.", systemImage: "exclamationmark.circle")
                Spacer()
                Button("Buat ulang") { Task { await model.regenerateSummary() } }.disabled(model.busy)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.warning.opacity(0.16)))
        }
        Text(summary.title ?? L("Ringkasan")).font(.title3).bold()
        templateRow(summary)
        privacyRow(summary)
        section(L("Ringkasan")) {
            ForEach(Array(summary.summary.enumerated()), id: \.offset) { index, point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(point).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let t = summary.pointTime(index) { PlayChip(seconds: t) { onPlay(t) } }
                }
            }
        }
        if !summary.chapters.isEmpty {
            section(L("Bab")) {
                ForEach(Array(summary.chapters.enumerated()), id: \.offset) { _, chapter in
                    ChapterRow(chapter: chapter, onPlay: onPlay)
                }
            }
        }
        section(L("Keputusan")) {
            if summary.decisions.isEmpty { Text("Tidak ada.").foregroundStyle(Theme.text2) }
            ForEach(Array(summary.decisions.enumerated()), id: \.offset) { _, point in Text("• " + point) }
        }
        section(L("Action items")) {
            if summary.actionItems.isEmpty { Text("Tidak ada action item.").foregroundStyle(Theme.text2) }
            ForEach(summary.actionItems) { item in
                ActionItemRow(item: item, editable: !model.busy && !(model.publish?.hasDoc ?? false),
                              onChange: { change in model.updateActionItem(item.id, change) }, onPlay: onPlay)
            }
            Text(model.edition == .personal ? L("Bisa diedit sampai disimpan ke Lark.") : L("Centang = ikut dikirim ke Hermes. Bisa diedit sampai disimpan atau dikirim ke Lark.")).font(.caption).foregroundStyle(Theme.text2)
        }
        if let routine = summary.routine, model.edition == .full {
            RoutineSectionView(model: model, routine: routine, publish: model.publish, onPlayNone: {})
        }
        Divider()
        sendSection
        HStack {
            Spacer()
            Text("\(summary.model ?? "claude") · \(summary.generatedAt ?? "")").font(.caption2).foregroundStyle(.tertiary)
            Button("Buat ulang ringkasan") { Task { await model.regenerateSummary() } }
                .controlSize(.small)
                .disabled(model.busy || (model.publish?.hasDoc ?? false))
        }
    }

    /// Which template shaped this summary; picking another one remakes the summary with it.
    @ViewBuilder private func templateRow(_ summary: SummaryDoc) -> some View {
        let current = summary.template.map { $0.auto ? "auto" : $0.id } ?? "auto"
        HStack(spacing: 8) {
            Picker("Template", selection: Binding(get: { current }, set: { value in
                guard value != current else { return }
                Task { await model.regenerateSummary(template: value) }
            })) {
                Text("Otomatis dari judul").tag("auto")
                Divider()
                ForEach(model.templates) { Text($0.name).tag($0.id) }
            }
            .fixedSize()
            .disabled(model.busy || (model.publish?.hasDoc ?? false) || model.templates.isEmpty)
            if let ref = summary.template, ref.auto {
                Text("→ \(ref.name)").font(.caption).foregroundStyle(Theme.text2)
            }
        }
        .help("Format ringkasan per jenis meeting. Mengganti template membuat ulang ringkasan. Atur di Pengaturan › Template.")
        .task { if model.templates.isEmpty { await model.loadTemplates() } }
    }

    /// How much stayed on this Mac, with a look at exactly what the engine received.
    @ViewBuilder private func privacyRow(_ summary: SummaryDoc) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").foregroundStyle(Theme.text2)
            Text(privacyText(summary.privacy)).font(.caption).foregroundStyle(Theme.text2)
            Button("Lihat yang dikirim ke AI") { showSent = true }
                .buttonStyle(.link).font(.caption)
                .disabled(SentPrompt.load(from: meeting.dir) == nil)
        }
        .sheet(isPresented: $showSent) { SentPromptView(sent: SentPrompt.load(from: meeting.dir), close: { showSent = false }) }
    }

    private func privacyText(_ privacy: SummaryPrivacy?) -> String {
        guard let privacy else { return L("Dibuat sebelum fitur penyamaran") }
        var parts: [String] = []
        parts.append(privacy.masking ? (privacy.redacted == 0 ? L("Tidak ada data sensitif terdeteksi")
                                                               : L("\(privacy.redacted) data disamarkan"))
                                     : L("Penyamaran mati"))
        if privacy.skippedLines > 0 { parts.append(L("\(privacy.skippedLines) baris off the record tidak dikirim")) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var sendSection: some View {
        if let state = model.publish, state.sent {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("Terkirim ke Lark", systemImage: "paperplane.fill").foregroundStyle(Theme.success)
                    Button("Buka doc") { model.openDoc() }.buttonStyle(.link)
                }
                routineStatus(state)
                if let ack = state.ack {
                    HStack {
                        Label("\(model.lark?.hermes_name ?? "Hermes") membalas \(ack.at ?? "")", systemImage: "checkmark.bubble")
                        // After a Hermes skill update, the same meeting can be handed over again (no duplicate tasks:
                        // the skill dedupes on meetrec:<id>#A<n>).
                        Button("Mention ulang") { Task { await model.send(again: true) } }
                            .controlSize(.small)
                            .disabled(model.busy)
                    }
                    if let preview = ack.preview { Text(preview).font(.caption).foregroundStyle(Theme.text2).lineLimit(3) }
                } else {
                    HStack {
                        Label("Menunggu balasan \(model.lark?.hermes_name ?? "Hermes")…", systemImage: "clock")
                            .foregroundStyle(Theme.text2)
                        Button("Mention ulang") { Task { await model.send(again: true) } }
                            .controlSize(.small)
                            .disabled(model.busy)
                    }
                }
            }
        } else if model.edition == .personal || model.lark == nil {
            // Shared build (or no Hermes set up): saving to the user's own Lark Docs is the whole story.
            LarkSaveCard(model: model, meeting: meeting)
        } else if let state = model.publish, state.savedOnly {
            VStack(alignment: .leading, spacing: 8) {
                LarkSaveCard(model: model, meeting: meeting)
                Text("Belum dikirim ke \(model.lark?.hermes_name ?? "Hermes").").font(.caption).foregroundStyle(Theme.text2)
                routineToggle
                hermesButton(L("Kirim ke Hermes…"))
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                routineToggle
                hermesButton(L("Kirim ke Lark + Hermes…"))
                LarkSaveCard(model: model, meeting: meeting)
            }
        }
    }

    @ViewBuilder private var routineToggle: some View {
        if let routine = model.summary?.routine, routine.writable, meeting.visibility == .tim {
            Toggle("Tulis juga ke doc \(routine.rule) (\(routine.docTitle) · \(routine.dateHeading)) saat dikirim ke Hermes", isOn: $writeRoutine)
        }
    }

    private func hermesButton(_ label: String) -> some View {
        Button {
            confirmSend = true
        } label: {
            Label(label, systemImage: "paperplane")
        }
        .buttonStyle(.glassPrimary)
        // Once the doc exists the summary can't be rebuilt, so a later correction must not block sending it.
        .disabled(model.busy || model.larkNeedsLogin || (model.summaryIsStale && !(model.publish?.hasDoc ?? false)))
    }

    private var routineChosen: Bool {
        guard let routine = model.summary?.routine else { return false }
        return writeRoutine && routine.writable && meeting.visibility == .tim
    }

    @ViewBuilder private func routineStatus(_ state: PublishState) -> some View {
        if let routine = model.summary?.routine, meeting.visibility == .tim {
            let written = state.routine?.written?.count ?? 0
            let pending = routine.sections.flatMap { s in s.items.filter { $0.include && !state.wasWritten(category: s.category, text: $0.text) } }.count
            HStack {
                if written > 0 {
                    Label("\(written) catatan di doc \(routine.rule)", systemImage: "doc.append").foregroundStyle(Theme.success)
                    Button("Buka doc \(routine.rule)") { model.openRoutineDoc() }.buttonStyle(.link)
                }
                if pending > 0 && routine.canEdit {
                    Button("Tulis \(pending) catatan ke doc \(routine.rule)") { Task { await model.writeRoutine() } }
                        .controlSize(.small)
                        .disabled(model.busy)
                }
            }
            if let error = state.routine?.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warning)
            }
        }
    }

    private var sendQuestion: String { L("Kirim ke grup \(model.lark?.chat_name ?? "Lark")?") }

    private var sendExplanation: String {
        let hermes = model.lark?.hermes_name ?? "Hermes"
        let kept = model.summary?.actionItems.filter(\.include).count ?? 0
        let existing = model.publish?.hasDoc ?? false
        if meeting.visibility == .privat {
            return (existing ? L("Doc yang sudah ada tetap hanya untuk Anda (privat, judul netral). ") : L("Doc dibuat hanya untuk Anda (privat, judul netral). "))
                + L("\(hermes) di-mention di grup tanpa judul meeting, dengan \(kept) action item.")
        }
        var text = (existing ? L("Doc yang sudah Anda simpan dibagikan ke grup (bisa dilihat anggota). ") : L("Doc dibuat dan dibagikan ke grup (bisa dilihat anggota). "))
            + L("\(hermes) di-mention untuk memproses \(kept) action item.")
        if routineChosen, let routine = model.summary?.routine {
            let notes = routine.sections.flatMap(\.items).filter(\.include).count
            text += L(" \(notes) catatan 🤖 ditambahkan ke doc \(routine.rule) \(routine.docTitle), blok \(routine.dateHeading).")
        }
        return text
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }
}

struct ChapterRow: View {
    let chapter: Chapter
    let onPlay: (Double) -> Void

    var body: some View {
        Button {
            if let seconds = chapter.startSeconds { onPlay(seconds) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(chapter.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !chapter.start.isEmpty {
                        HStack(spacing: 4) {
                            if chapter.startSeconds != nil {
                                Image(systemName: "play.fill").font(.system(size: 7))
                            }
                            Text(verbatim: chapter.end.isEmpty ? chapter.start : "\(chapter.start)–\(chapter.end)")
                                .monospacedDigit()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.cyan)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Theme.cyanSubtle))
                    }
                }
                if !chapter.summary.isEmpty {
                    Text(chapter.summary)
                        .font(.caption)
                        .foregroundStyle(Theme.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(radius: 12)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(chapter.startSeconds == nil)
        .help(chapter.startSeconds.map { L("Putar dari \(Clock.timestamp($0))") } ?? "")
    }
}

struct ActionItemRow: View {
    let item: ActionItem
    let editable: Bool
    let onChange: (@escaping (inout ActionItem) -> Void) -> Void
    let onPlay: (Double) -> Void
    @State private var title = ""
    @State private var owner = ""
    @State private var due = ""

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(get: { item.include }, set: { value in onChange { $0.include = value } }))
                .labelsHidden()
                .toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 4) {
                TextField("Tugas", text: $title)
                    .textFieldStyle(.plain)
                    .font(.body.weight(.medium))
                    .onSubmit { commit() }
                HStack(spacing: 8) {
                    Picker("", selection: Binding(get: { item.target }, set: { value in onChange { $0.target = value } })) {
                        Text("sprint").tag("sprint")
                        Text("pribadi").tag("pribadi")
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("untuk siapa", text: $owner).frame(width: 130).onSubmit { commit() }
                    TextField("tenggat YYYY-MM-DD", text: $due).frame(width: 150).onSubmit { commit() }
                }
                .controlSize(.small)
                if !item.evidence.quote.isEmpty {
                    Button {
                        if let seconds = item.evidence.seconds { onPlay(seconds) }
                    } label: {
                        Text("▶︎ \(item.evidence.at) “\(item.evidence.quote)”").font(.caption).foregroundStyle(Theme.text2)
                            .lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.surface))
        .opacity(item.include ? 1 : 0.55)
        .disabled(!editable)
        .onAppear(perform: syncFields)
        .onChange(of: item) { _, _ in syncFields() }
        .onDisappear(perform: commit)
    }

    private func syncFields() {
        title = item.title
        owner = item.mentionedOwner ?? ""
        due = item.due ?? ""
    }

    private func commit() {
        let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let newOwner = owner.trimmingCharacters(in: .whitespacesAndNewlines)
        let newDue = due.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newTitle != item.title || newOwner != (item.mentionedOwner ?? "") || newDue != (item.due ?? "") else { return }
        onChange { edited in
            if !newTitle.isEmpty { edited.title = newTitle }
            edited.mentionedOwner = newOwner.isEmpty ? nil : newOwner
            edited.due = newDue.isEmpty ? nil : newDue
        }
    }
}


/// "Untuk doc <rule>": per-category notes Claude proposed for the team's running doc.
struct RoutineSectionView: View {
    @ObservedObject var model: LibraryModel
    let routine: RoutineInfo
    let publish: PublishState?
    let onPlayNone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Untuk doc \(routine.rule)").font(.headline)
                Text("\(routine.docTitle) · \(routine.dateHeading)").foregroundStyle(Theme.text2)
                Spacer()
                if routine.docURL != nil { Button("Buka doc") { model.openRoutineDoc() }.buttonStyle(.link) }
            }
            if let error = routine.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.warning)
            } else if !routine.canEdit {
                Label("Akun Anda tidak punya hak edit di doc ini.", systemImage: "lock").font(.caption).foregroundStyle(Theme.warning)
            } else if !routine.dayExists {
                Label("Blok \(routine.dateHeading) belum ada di doc. Biasanya PIC yang membuatnya; tulis setelah blok itu ada.",
                      systemImage: "calendar.badge.exclamationmark").font(.caption).foregroundStyle(Theme.warning)
            }
            if routine.sections.isEmpty {
                Text("Tidak ada catatan untuk kategori doc ini.").foregroundStyle(Theme.text2)
            }
            ForEach(Array(routine.sections.enumerated()), id: \.offset) { sectionIndex, section in
                Text(section.category).font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(Array(section.items.enumerated()), id: \.offset) { itemIndex, item in
                    RoutineItemRow(item: item,
                                   written: publish?.wasWritten(category: section.category, text: item.text) ?? false,
                                   editable: !model.busy,
                                   onChange: { change in model.updateRoutineItem(section: sectionIndex, item: itemIndex, change) })
                }
            }
            Text("🤖 ditambahkan di akhir tiap kategori pada blok tanggal itu. Isi tim tidak diubah; yang sudah tertulis tidak ditulis ulang.")
                .font(.caption).foregroundStyle(Theme.text2)
        }
    }
}

struct RoutineItemRow: View {
    let item: RoutineItem
    let written: Bool
    let editable: Bool
    let onChange: (@escaping (inout RoutineItem) -> Void) -> Void
    @State private var text = ""

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if written {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success).help("Sudah ada di doc")
                Text(item.text).foregroundStyle(Theme.text2)
            } else {
                Toggle("", isOn: Binding(get: { item.include }, set: { value in onChange { $0.include = value } }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                TextField("Catatan", text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .onSubmit(commit)
                    .opacity(item.include ? 1 : 0.5)
            }
        }
        .disabled(!editable || written)
        .onAppear { text = item.text }
        .onChange(of: item) { _, new in text = new.text }
        .onDisappear(perform: commit)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !written, !trimmed.isEmpty, trimmed != item.text else { return }
        onChange { $0.text = trimmed }
    }
}
