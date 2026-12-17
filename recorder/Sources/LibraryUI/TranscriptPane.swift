import AppKit
import RecorderCore
import SwiftUI

struct TranscriptPane: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var player: AudioPlayerModel
    @State private var editingID: Int?
    @State private var draft = ""
    @State private var draftSpeaker = ""
    @State private var showOrphans = false

    var body: some View {
        if let meeting = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                header(meeting)
                if model.doc != nil {
                    SpeakerLanesCard(model: model, player: player)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                    GeometryReader { geo in
                        if geo.size.width >= 820 {
                            // Wide: summary and transcript side by side, the transcript following the player.
                            HStack(spacing: 0) {
                                SummaryPane(model: model, meeting: meeting, onPlay: seekOrPlay)
                                    .frame(width: geo.size.width * 0.52)
                                Divider()
                                VStack(alignment: .leading, spacing: 0) {
                                    Text("Transkrip").font(.headline).padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
                                    transcript
                                }
                            }
                        } else {
                            narrow(meeting)
                        }
                    }
                } else {
                    PlayerBar(player: player).padding(.horizontal, 16).padding(.bottom, 10)
                    Divider()
                    if model.showSummary {
                        SummaryPane(model: model, meeting: meeting, onPlay: seekOrPlay)
                    } else {
                        StageMessage(meeting: meeting)
                    }
                }
            }
        } else {
            ContentUnavailableView("Pilih meeting", systemImage: "waveform",
                                   description: Text("Pilih meeting di daftar kiri. Rekaman muncul di sini setelah meeting selesai."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func seekOrPlay(_ seconds: Double) {
        if player.available {
            player.play(from: seconds)
        } else {
            player.seek(to: seconds)
            if model.doc != nil {
                model.showSummary = false
            }
        }
    }

    /// Narrow window: one column at a time.
    @ViewBuilder private func narrow(_ meeting: MeetingSummary) -> some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.showSummary) {
                Text("Ringkasan").tag(true)
                Text("Transkrip").tag(false)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .padding(.bottom, 8)
            Divider()
            if model.showSummary {
                SummaryPane(model: model, meeting: meeting, onPlay: seekOrPlay)
            } else {
                transcript
            }
        }
    }

    private func header(_ meeting: MeetingSummary) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.title).font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.text)
                let end = meeting.endedAt.map { "–" + Clock.time.string(from: $0) } ?? ""
                Text("\(Clock.longDate.string(from: meeting.startedAt)) · \(Clock.time.string(from: meeting.startedAt))\(end) · \(meeting.app)")
                    .font(.caption)
                    .foregroundStyle(Theme.text2)
            }
            Spacer()
            if let notice = model.copiedNotice { Text(notice).font(.caption).foregroundStyle(Theme.success) }
            if let label = model.busyLabel {
                ProgressView().controlSize(.small)
                Text(label).font(.caption).foregroundStyle(Theme.text2)
            }
            reprocessButton(meeting)
            if meeting.stage == .transcribed { exportMenu }
            moreMenu(meeting)
        }
        .padding(16)
        .sheet(isPresented: $showOrphans) { OrphansSheet(model: model) }
    }

    /// What used to live in the inspector: unmatched edits after a reprocess, the session folder and its id.
    private func moreMenu(_ meeting: MeetingSummary) -> some View {
        let orphans = model.annotations.orphaned.count
        return Menu {
            if orphans > 0 {
                Button("⚠︎ \(orphans) suntingan tidak cocok setelah proses ulang · Lihat") { showOrphans = true }
                Divider()
            }
            Button("Buka di Finder") { model.revealInFinder() }
            Button("Salin ID sesi") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(meeting.id, forType: .string)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .semibold))
                .overlay(alignment: .topTrailing) { if orphans > 0 { Circle().fill(.orange).frame(width: 9, height: 9).offset(x: 8, y: -6) } }
        }
        .menuStyle(.button).buttonStyle(.glassRound).menuIndicator(.hidden).fixedSize()
        .help(orphans > 0 ? L("\(orphans) suntingan tidak cocok setelah proses ulang") : L("Lainnya"))
        .accessibilityLabel(L("Lainnya"))
    }

    /// Transcribe the recording again (new vocabulary, a failed run); names and edits are carried over.
    private func reprocessButton(_ meeting: MeetingSummary) -> some View {
        Button {
            Task { await model.reprocess() }
        } label: {
            Label("Proses ulang", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.glass)
        .disabled(model.busy || meeting.stage == .recording || meeting.stage == .awaitingConsent
                  || meeting.stage == .processing)
        .help("Buat ulang transkrip dari rekaman, mis. setelah menambah kosakata. Nama pembicara dan suntingan tetap dipakai.")
    }

    private var exportMenu: some View {
        Menu {
            Section("Ringkasan + transkrip") {
                Button("PDF…") { model.exportMeeting(format: "pdf", includeTranscript: true) }
                Button("Word (.docx)…") { model.exportMeeting(format: "docx", includeTranscript: true) }
                Button("Markdown…") { model.exportMeeting(format: "md", includeTranscript: true) }
            }
            Section("Ringkasan saja") {
                Button("PDF…") { model.exportMeeting(format: "pdf", includeTranscript: false) }
                Button("Word (.docx)…") { model.exportMeeting(format: "docx", includeTranscript: false) }
                Button("Salin ke clipboard (Markdown)") { model.copySummaryMarkdown() }
            }
        } label: {
            Label("Ekspor", systemImage: "square.and.arrow.up")
        }
        .menuStyle(.button).buttonStyle(.glass).menuIndicator(.hidden)
        .fixedSize()
        .help("Simpan meeting ini sebagai PDF, Word, atau Markdown")
    }

    private var currentLineID: Int? {
        guard player.isPlaying || player.currentTime > 0 else { return nil }
        return model.lines.last(where: { $0.start <= player.currentTime + 0.05 })?.id
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.lines) { line in
                        LineRow(line: line,
                                isCurrent: line.id == currentLineID,
                                isEditing: editingID == line.id,
                                editable: !model.busy,
                                draft: $draft,
                                draftSpeaker: $draftSpeaker,
                                speakerChoices: model.doc?.labels ?? [],
                                displayName: { model.annotations.speakers[$0] ?? $0 },
                                onPlay: { player.play(from: line.start) },
                                onOffRecord: { model.setOffRecord($0, lineID: line.id) },
                                onBeginEdit: { begin(line) },
                                onSave: save,
                                onCancel: { editingID = nil })
                            .id(line.id)
                    }
                }
                .padding(12)
            }
            .onAppear {
                guard let id = currentLineID, editingID == nil else { return }
                proxy.scrollTo(id, anchor: .center)
            }
            .onChange(of: currentLineID) { _, id in
                guard let id, editingID == nil else { return }
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func begin(_ line: DisplayLine) {
        draft = line.text
        draftSpeaker = line.label
        editingID = line.id
    }

    private func save() {
        guard let id = editingID else { return }
        model.saveEdit(lineID: id, text: draft.trimmingCharacters(in: .whitespacesAndNewlines), speaker: draftSpeaker)
        editingID = nil
    }
}

struct LineRow: View {
    let line: DisplayLine
    let isCurrent: Bool
    let isEditing: Bool
    let editable: Bool
    @Binding var draft: String
    @Binding var draftSpeaker: String
    let speakerChoices: [String]
    let displayName: (String) -> String
    let onPlay: () -> Void
    let onOffRecord: (Bool) -> Void
    let onBeginEdit: () -> Void
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(line.speaker).fontWeight(.semibold).foregroundStyle(SpeakerColor.color(for: line.label))
                Text(Clock.timestamp(line.start)).font(.caption).monospacedDigit().foregroundStyle(Theme.text2)
                if line.edited {
                    Label("disunting", systemImage: "pencil").font(.caption2).foregroundStyle(Theme.warning)
                }
                if line.offRecord {
                    Label("tidak dikirim ke AI", systemImage: "eye.slash").font(.caption2).foregroundStyle(.purple)
                }
            }
            if isEditing {
                TextField("Teks", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...8)
                    .onSubmit(onSave)
                    .onExitCommand(perform: onCancel)
                HStack {
                    Picker("Pembicara", selection: $draftSpeaker) {
                        ForEach(speakerChoices, id: \.self) { label in
                            Text(label == displayName(label) ? label : "\(displayName(label)) (\(label))").tag(label)
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Text("⏎ simpan · esc batal").font(.caption).foregroundStyle(Theme.text2)
                    Button("Batal", action: onCancel)
                    Button("Simpan", action: onSave).keyboardShortcut(.defaultAction)
                }
                .controlSize(.small)
            } else {
                Text(line.text).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(line.offRecord ? Theme.text2 : Theme.text)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(isCurrent ? Theme.cyanSubtle : .clear))
        .animation(.easeOut(duration: 0.2), value: isCurrent)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(isEditing ? Theme.accent : .clear, lineWidth: 2))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if editable && !isEditing { onBeginEdit() } }
        .onTapGesture { if !isEditing { onPlay() } }
        .contextMenu {
            Button("Putar dari sini", action: onPlay)
            if editable {
                Button("Edit baris", action: onBeginEdit)
                Divider()
                if line.offRecord {
                    Button("Kirim lagi ke AI saat meringkas") { onOffRecord(false) }
                } else {
                    Button("Off the record: jangan kirim ke AI") { onOffRecord(true) }
                }
            }
        }
        .help(editable ? L("Klik: putar dari sini · Klik dua kali: edit · Klik kanan: off the record") : L("Sedang diproses ulang"))
    }
}

struct PlayerBar: View {
    @ObservedObject var player: AudioPlayerModel

    var body: some View {
        HStack(spacing: 8) {
            Button {
                player.toggle()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.space, modifiers: [])
            Text(Clock.timestamp(player.currentTime)).monospacedDigit().foregroundStyle(Theme.text2)
            Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }),
                   in: 0...max(player.duration, 1))
            Text(Clock.timestamp(player.duration)).monospacedDigit().foregroundStyle(Theme.text2)
            Picker("", selection: $player.rate) {
                Text("1×").tag(Float(1))
                Text("1,5×").tag(Float(1.5))
                Text("2×").tag(Float(2))
            }
            .labelsHidden()
            .fixedSize()
        }
        .font(.caption)
        .disabled(!player.available)
        .overlay(alignment: .leading) {
            if !player.available {
                Text("Audio tidak tersedia").font(.caption).foregroundStyle(Theme.text2).padding(.leading, 28)
            }
        }
    }
}

struct StageMessage: View {
    let meeting: MeetingSummary

    var body: some View {
        VStack(spacing: 8) {
            switch meeting.stage {
            case .processing:
                ProgressView()
                Text("Transkrip sedang diproses…")
            case .failed:
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(Theme.warning)
                Text("Pemrosesan gagal")
                if let error = meeting.error { Text(error).font(.caption).foregroundStyle(Theme.text2).textSelection(.enabled) }
            case .recording, .awaitingConsent:
                Image(systemName: "record.circle").font(.largeTitle).foregroundStyle(Theme.danger)
                Text("Meeting masih berlangsung")
            case .unreadable:
                Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(Theme.warning)
                Text("Data sesi tidak terbaca")
            case .queued, .transcribed:
                Image(systemName: "clock").font(.largeTitle).foregroundStyle(Theme.text2)
                Text("Menunggu worker memproses transkrip")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Theme.text2)
    }
}
