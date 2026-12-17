import RecorderCore
import SwiftUI

/// Chips that wrap onto several centred rows.
struct FlowLayout: Layout {
    var spacing: CGFloat = 10
    var centered = true

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[Int]] {
        var rows: [[Int]] = [[]]
        var x: CGFloat = 0
        for (i, view) in subviews.enumerated() {
            let w = view.sizeThatFits(.unspecified).width
            if x + w > width, !rows[rows.count - 1].isEmpty { rows.append([]); x = 0 }
            rows[rows.count - 1].append(i)
            x += w + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(0, +) + CGFloat(max(subviews.count - 1, 0)) * spacing)
        let rows = rows(subviews, width: width)
        let heights = rows.map { $0.map { subviews[$0].sizeThatFits(.unspecified).height }.max() ?? 0 }
        return CGSize(width: width, height: heights.reduce(0, +) + CGFloat(max(rows.count - 1, 0)) * spacing)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            let sizes = row.map { subviews[$0].sizeThatFits(.unspecified) }
            let total = sizes.map(\.width).reduce(0, +) + CGFloat(max(row.count - 1, 0)) * spacing
            var x = bounds.minX + (centered ? (bounds.width - total) / 2 : 0)
            for (i, size) in zip(row, sizes) {
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += (sizes.map(\.height).max() ?? 0) + spacing
        }
    }
}

/// The question box at the bottom of Beranda and Perlu perhatian.
struct AskBox: View {
    @Binding var text: String
    let placeholder: String
    var busy = false
    var focusToken = 0
    let attach: () -> Void
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 6) {
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...4).font(.system(size: 15))
                .focused($focused).onSubmit(send)
                .frame(minHeight: 26)
            HStack {
                Button(action: attach) {
                    Image(systemName: "plus").font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.text)
                        .frame(width: 30, height: 30).contentShape(Circle())
                }
                .buttonStyle(.plain).help(L("Impor rekaman audio atau video")).accessibilityLabel(L("Impor rekaman"))
                Spacer()
                Button(action: send) {
                    Group {
                        if busy { ProgressView().controlSize(.small).tint(.white) } else { Image(systemName: "arrow.up").font(.system(size: 13, weight: .bold)) }
                    }
                    .foregroundStyle(.white).frame(width: 32, height: 32).background(Circle().fill(Theme.accentFill))
                }
                .buttonStyle(.plain).disabled(busy || text.trimmingCharacters(in: .whitespaces).isEmpty)
                .keyboardShortcut(.return, modifiers: [.command])
                .accessibilityLabel(L("Kirim pertanyaan"))
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Theme.input))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.borderStrong))
        .onChange(of: focusToken) { _, _ in focused = true }
    }

    private func send() {
        guard !busy, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        submit()
    }
}

/// Beranda: a greeting, what is worth doing now, today's meetings, and a box to ask about any meeting.
struct HomeView: View {
    @ObservedObject var model: LibraryModel
    @State private var question = ""
    @State private var focusToken = 0
    @State private var orb: OrbState = .idle

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            content(now: context.date)
        }
        .onAppear { model.loadBoard(); Task { await model.refreshAgenda() } }
        .onChange(of: model.asking) { _, busy in
            if busy { orb = .thinking } else {
                orb = model.askReply != nil ? .done : .idle
                Task { try? await Task.sleep(for: .seconds(2)); if orb == .done { orb = .idle } }
            }
        }
    }

    private func content(now: Date) -> some View {
        let today = model.scheduleItems(on: now, now: now)
        return VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 22) {
                    OrbView(state: orb, size: 84).padding(.top, 36)
                    greeting(today: today, now: now)
                    chips(today: today, now: now)
                    answer
                    if !today.isEmpty { todayList(today, now: now) }
                }
                .frame(maxWidth: 780).frame(maxWidth: .infinity)
                .padding(.horizontal, 40).padding(.bottom, 16)
            }
            AskBox(text: $question, placeholder: L("Tanya tentang meeting Anda"), busy: model.asking, focusToken: focusToken,
                   attach: { model.chooseFilesToImport() }, submit: { ask() })
                .frame(maxWidth: 780).padding(.horizontal, 40).padding(.bottom, 20)
        }
    }

    // MARK: Pieces

    private func greeting(today: [ScheduleItem], now: Date) -> some View {
        let hour = Calendar.current.component(.hour, from: now)
        let hello = hour < 11 ? L("Selamat pagi") : hour < 15 ? L("Selamat siang") : hour < 19 ? L("Selamat sore") : L("Selamat malam")
        var parts: [String] = []
        parts.append(today.isEmpty ? L("Belum ada meeting hari ini") : L("\(today.count) meeting hari ini"))
        if model.attentionCount > 0 { parts.append(L("\(model.attentionCount) hal perlu perhatian")) }
        return VStack(spacing: 6) {
            Text(hello).font(.system(size: 28, weight: .medium)).foregroundStyle(Theme.text)
            Text(parts.joined(separator: " · ")).font(.system(size: 16)).foregroundStyle(Theme.text2)
        }
        .multilineTextAlignment(.center)
    }

    private func chips(today: [ScheduleItem], now: Date) -> some View {
        let next = model.scheduleItems(on: now, now: now).first { $0.kind == .upcoming && $0.end > now }
        return FlowLayout(spacing: 10) {
            chip(L("Yang perlu saya follow-up"), "lightbulb", Theme.cyan) { model.openAttention() }
            chip(L("Ringkas minggu ini"), "text.alignleft", Theme.warning) {
                question = L("Ringkas meeting minggu ini: apa yang diputuskan dan apa yang belum selesai?")
                ask(days: 7)
            }
            chip(L("Siapkan meeting berikutnya"), "calendar.badge.clock", Theme.accent, enabled: next != nil) {
                guard let next else { return }
                question = L("Saya akan ikut meeting \"\(next.title)\". Apa yang perlu saya ingat dari meeting sebelumnya yang terkait, termasuk tugas yang belum selesai?")
                ask()
            }
            .help(next == nil ? L("Tidak ada meeting terjadwal berikutnya hari ini") : "")
            chip(L("Cari keputusan"), "magnifyingglass", Theme.success) {
                question = L("Apa yang diputuskan soal ")
                focusToken += 1
            }
        }
        .frame(maxWidth: 720)
    }

    private func chip(_ title: String, _ symbol: String, _ tint: Color, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(tint)
                Text(title).font(.system(size: 14))
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 16).frame(height: 40)
            .background(Capsule().fill(Theme.surface))
            .overlay(Capsule().strokeBorder(Theme.borderStrong))
            .clipShape(Capsule())
            .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain).disabled(!enabled || model.asking)
    }

    @ViewBuilder private var answer: some View {
        if let asked = model.asked {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Text(asked).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button { model.clearAsk() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(Theme.text2).help(L("Tutup jawaban"))
                        .accessibilityLabel(L("Tutup jawaban"))
                }
                if model.asking {
                    ThinkingLine(L("Membaca meeting terkait…"), then: L("Menyusun jawaban…"))
                } else if let reply = model.askReply {
                    Text(reply.answer).font(.system(size: 15)).foregroundStyle(Theme.text).lineSpacing(3)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    if !reply.sources.isEmpty {
                        FlowLayoutLeading {
                            ForEach(reply.sources) { source in
                                Button { model.openMeeting(source.id) } label: {
                                    Label("\(source.title) · \(source.date)", systemImage: "doc.text")
                                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.cyan)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(Capsule().fill(Theme.cyanSubtle))
                                }
                                .buttonStyle(.plain).help(source.note)
                            }
                        }
                    }
                } else if let error = model.askError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(Theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).glassCard(radius: 18)
        }
    }

    private func todayList(_ items: [ScheduleItem], now: Date) -> some View {
        let nextID = items.first { $0.kind == .upcoming && $0.end > now }?.id
        return VStack(alignment: .leading, spacing: 8) {
            Text("Hari ini").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text2).padding(.leading, 4)
            ForEach(items) { item in
                let active = item.id == nextID || item.kind == .live
                Button {
                    if let id = item.meetingID { model.openMeeting(id) } else { model.openSchedule() }
                } label: {
                    HStack(spacing: 14) {
                        Text(Clock.time.string(from: item.start)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                            .frame(width: 56, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(Self.detail(item)).font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        pill(item, isNext: item.id == nextID)
                    }
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassCard(radius: 16, active: active)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private static func detail(_ item: ScheduleItem) -> String {
        let minutes = Int(item.end.timeIntervalSince(item.start) / 60)
        switch item.kind {
        case .saved: return L("\(minutes) menit · ringkasan siap")
        case .review: return L("\(minutes) menit · siap ditinjau")
        case .processing: return L("Sedang diproses")
        case .failed: return L("Pemrosesan gagal")
        case .live: return L("Sedang direkam")
        case .upcoming: return L("\(minutes) menit · akan direkam otomatis bila terdeteksi")
        case .notRecorded: return L("Tidak direkam")
        }
    }

    @ViewBuilder private func pill(_ item: ScheduleItem, isNext: Bool) -> some View {
        switch item.kind {
        case .saved: tag(L("Selesai"), Theme.successSubtle, Theme.success)
        case .review: tag(L("Tinjau"), Theme.accentSubtle, Theme.accent)
        case .processing: tag(L("Memproses"), Theme.surface, Theme.text2)
        case .failed: tag(L("Gagal"), Theme.dangerSubtle, Theme.danger)
        case .live: tag(L("Merekam"), Theme.dangerSubtle, Theme.danger)
        case .upcoming: isNext ? AnyView(solidTag(L("Berikutnya"))) : AnyView(tag(L("Terjadwal"), Theme.surface, Theme.text2))
        case .notRecorded: tag(L("Tidak direkam"), Theme.surface, Theme.text3)
        }
    }

    private func tag(_ text: String, _ fill: Color, _ fg: Color) -> AnyView {
        AnyView(Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(fg)
            .padding(.horizontal, 10).padding(.vertical, 4).background(Capsule().fill(fill)))
    }

    private func solidTag(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 10).padding(.vertical, 4).background(Capsule().fill(Theme.accentFill))
    }

    private func ask(days: Int = 60) {
        let q = question
        question = ""
        Task { await model.ask(q, days: days) }
    }
}

/// Left-aligned wrapping row (source chips under an answer).
struct FlowLayoutLeading<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) { content }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One or two honest phases of real work ("Membaca meeting terkait…", then "Menyusun jawaban…" after a few seconds), with a
/// light sweep. The sweep stops when "reduce motion" is on.
struct ThinkingLine: View {
    let first: String
    var then: String?
    @State private var started = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ first: String, then: String? = nil) {
        self.first = first
        self.then = then
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
            let elapsed = context.date.timeIntervalSince(started)
            let text = (then != nil && elapsed >= 5) ? then! : first
            let sweep = reduceMotion ? 0.5 : (elapsed * 0.55).truncatingRemainder(dividingBy: 1)
            Text(text).font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text2)
                .overlay {
                    LinearGradient(stops: [.init(color: .clear, location: max(sweep - 0.25, 0)), .init(color: Theme.text, location: sweep),
                                           .init(color: .clear, location: min(sweep + 0.25, 1))], startPoint: .leading, endPoint: .trailing)
                        .mask(Text(text).font(.system(size: 15, weight: .medium)))
                }
        }
        .onAppear { started = Date() }
        .accessibilityLabel(first)
    }
}
