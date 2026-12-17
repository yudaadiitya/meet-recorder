import AppKit
import RecorderCore
import SwiftUI

/// "Perlu perhatian": the open action items of every meeting by level, each with what to do about it. "Tulis follow-up"
/// has the summary engine draft a short message you copy; nothing is sent from here.
struct AttentionView: View {
    @ObservedObject var model: LibraryModel
    @State private var tab: AttentionLevel?
    @State private var question = ""
    @State private var copied = false

    private var groups: [AttentionLevel: [BoardItem]] { model.attention }
    private var current: AttentionLevel {
        if let tab, !(groups[tab] ?? []).isEmpty || model.attentionCount == 0 { return tab }
        return AttentionLevel.allCases.first { !(groups[$0] ?? []).isEmpty } ?? .high
    }

    var body: some View {
        GeometryReader { geo in
            // Wide: the draft sits beside the cards. Narrow: it floats over them.
            let wide = geo.size.width >= 820
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    main
                    if wide, let draft = model.draft { draftPanel(draft).transition(.move(edge: .trailing).combined(with: .opacity)) }
                }
                if !wide, let draft = model.draft {
                    draftPanel(draft).shadow(color: .black.opacity(0.25), radius: 20).transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
        }
        .animation(.easeOut(duration: 0.25), value: model.draft != nil)
        .onAppear { model.loadBoard() }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 14) {
                header
                if model.attentionCount == 0 { empty } else { tabs; cards }
                Spacer(minLength: 0)
                AskBox(text: $question, placeholder: L("Tanya lanjutan, mis. siapa yang belum mengirim file?"), busy: false,
                       attach: { model.chooseFilesToImport() }, submit: ask)
            }
            .padding(.horizontal, 22).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    // MARK: Header, tabs

    private var header: some View {
        HStack(spacing: 12) {
            OrbView(state: model.draft?.busy == true ? .thinking : .idle, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text("Yang perlu perhatian Anda").font(.system(size: 20, weight: .semibold)).foregroundStyle(Theme.text)
                Text(model.attentionCount == 0 ? L("Semua beres.") : L("\(model.attentionCount) tugas belum selesai dari meeting Anda"))
                    .font(.caption).foregroundStyle(Theme.text2)
            }
            Spacer()
        }
    }

    private var tabs: some View {
        HStack(spacing: 8) {
            ForEach(AttentionLevel.allCases, id: \.self) { level in
                let on = current == level
                Button { tab = level } label: {
                    Text("\(level.title) · \((groups[level] ?? []).count)").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(on ? Theme.inverse : Theme.text)
                        .padding(.horizontal, 14).frame(height: 30)
                        .background(Capsule().fill(on ? Theme.text : Theme.surface))
                        .overlay(Capsule().strokeBorder(Theme.borderStrong))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            OrbView(state: .done, size: 96)
            Text("Tidak ada tugas yang menunggu").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.text)
            Text("Tugas dari ringkasan meeting muncul di sini sampai Anda menandainya selesai.")
                .font(.callout).foregroundStyle(Theme.text2).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.top, 60)
    }

    // MARK: Cards

    private var cards: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(groups[current] ?? []) { entry in card(entry) }
            }
            .padding(.bottom, 4)
        }
        .scrollIndicators(.hidden)
    }

    private func card(_ entry: BoardItem) -> some View {
        let named = !(entry.item.mentionedOwner ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        let mine = entry.item.target == "pribadi"
        let owner = ActionItemBoard.owner(entry.item)
        let seconds = SpeakerLanes.seconds(entry.item.evidence.at)
        let open = model.draft?.itemID == entry.id
        let avatar = Text(named ? Attention.initial(owner) : (mine ? Attention.initial(owner) : "?"))
            .font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(Circle().fill(named || mine ? Self.color(for: owner) : Theme.text3))
            .accessibilityHidden(true)
        let info = VStack(alignment: .leading, spacing: 4) {
            Text(owner).font(.system(size: 14, weight: .semibold))
            Text(entry.item.title).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            FlowLayout(spacing: 6, centered: false) {
                Text(entry.meetingTitle).lineLimit(1)
                if let seconds { PlayChip(seconds: seconds) { model.openMeeting(entry.meetingID, at: seconds) } }
                if let due = entry.item.due {
                    Text("tenggat \(due)")
                        .foregroundStyle(ActionItemBoard.bucket(entry.item) == .overdue ? Theme.danger : Theme.text3)
                }
            }
            .font(.caption).foregroundStyle(Theme.text3)
        }
        .foregroundStyle(Theme.text)
        let actions = HStack(spacing: 8) {
            if !mine {
                Button("Tulis follow-up") { Task { await model.draftFollowUp(for: entry) } }
                    .buttonStyle(.glassPrimary).disabled(model.draft?.busy == true)
            }
            if let seconds {
                Button("Putar bagian") { model.openMeeting(entry.meetingID, at: seconds) }.buttonStyle(.glass)
            }
            Button { model.setDone(true, for: entry) } label: {
                Image(systemName: "checkmark.circle").font(.system(size: 18)).foregroundStyle(Theme.text2)
            }
            .buttonStyle(.plain).help(L("Tandai selesai")).accessibilityLabel(L("Tandai selesai"))
        }
        .fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) { avatar; info.frame(maxWidth: .infinity, alignment: .leading); actions }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 14) { avatar; info.frame(maxWidth: .infinity, alignment: .leading) }
                actions.padding(.leading, 52)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .glassCard(radius: 18, active: open)
    }

    private static func color(for owner: String) -> Color {
        Theme.speakers[abs(owner.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) }) % Theme.speakers.count]
    }

    // MARK: Draft panel

    private func draftPanel(_ draft: FollowUpDraft) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(draft.owner.isEmpty ? L("Draf follow-up") : L("Follow-up ke \(draft.owner)")).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer()
                Button { model.closeDraft() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.text)
                        .frame(width: 28, height: 28).background(Circle().strokeBorder(Theme.borderStrong))
                }
                .buttonStyle(.plain).help(L("Tutup draf")).accessibilityLabel(L("Tutup draf"))
            }
            if draft.busy && draft.text.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ThinkingLine(L("Menulis draf follow-up…"))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(14).glassCard(radius: 16)
            } else {
                TextEditor(text: Binding(get: { model.draft?.text ?? "" }, set: { model.draft?.text = $0 }))
                    .font(.system(size: 14)).scrollContentBackground(.hidden).foregroundStyle(Theme.text)
                    .padding(10).frame(maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.input))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.border))
                    .disabled(draft.busy)
                    .opacity(draft.busy ? 0.5 : 1)
            }
            if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Draf ini tidak dikirim otomatis. Salin, lalu tempel di chat Anda.").font(.caption).foregroundStyle(Theme.text2)
            HStack {
                Button("Ulang tulis") { copied = false; redraft() }.buttonStyle(.glass).disabled(draft.busy || draft.text.isEmpty)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(draft.text, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? L("Tersalin") : L("Salin"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.glassPrimary).disabled(draft.busy || draft.text.isEmpty)
            }
        }
        .padding(18).frame(width: 340).frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.sheet))
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.border))
        .padding(.trailing, 14).padding(.vertical, 14)
        .onChange(of: draft.itemID) { _, _ in copied = false }
    }

    private func redraft() {
        guard let id = model.draft?.itemID, let entry = model.boardItems.first(where: { $0.id == id }) else { return }
        Task { await model.draftFollowUp(for: entry, again: true) }
    }

    private func ask() {
        let q = question
        question = ""
        model.openHome()
        Task { await model.ask(q) }
    }
}
