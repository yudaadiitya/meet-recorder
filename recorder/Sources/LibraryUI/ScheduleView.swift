import RecorderCore
import SwiftUI

/// The start screen: this week as a strip, the chosen day as a compressed timeline (long gaps shrink to one line,
/// a red line marks now), and the chosen block in detail on the right. Recordings take their state from the
/// library (saved, to review, processing, recording); calendar events without a recording are upcoming or missed.
struct ScheduleView: View {
    @ObservedObject var model: LibraryModel
    @State private var picked: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let items = model.scheduleItems(on: model.scheduleDay, now: now)
            VStack(spacing: 0) {
                weekStrip(now: now)
                Divider()
                HStack(spacing: 0) {
                    ScrollView {
                        timeline(items, now: now)
                            .padding(.horizontal, 24).padding(.vertical, 16)
                    }
                    .frame(maxWidth: .infinity)
                    Divider()
                    detail(items.first { $0.id == selectedID(items, now: now) }, now: now)
                        .frame(width: 340)
                        .background(Theme.surface)
                }
            }
        }
        .onAppear {
            model.loadDay()
            Task { await model.refreshAgenda() }
        }
    }

    /// The picked block, else what matters most now: recording, then the first to review, then the next one.
    private func selectedID(_ items: [ScheduleItem], now: Date) -> String? {
        if let picked, items.contains(where: { $0.id == picked }) { return picked }
        return (items.first { $0.kind == .live } ?? items.first { $0.kind == .review }
                ?? items.first { $0.kind == .upcoming && $0.end > now } ?? items.first)?.id
    }

    // MARK: Week strip

    private func weekStrip(now: Date) -> some View {
        let cal = Calendar.current
        return HStack(spacing: 6) {
            Button { model.showDay(cal.date(byAdding: .day, value: -7, to: model.scheduleDay)!) } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless).help("Minggu sebelumnya")
            ForEach(model.weekDays(), id: \.self) { day in
                let on = cal.isDate(day, inSameDayAs: model.scheduleDay)
                let items = model.scheduleItems(on: day, now: now)
                Button { picked = nil; model.showDay(day) } label: {
                    VStack(spacing: 2) {
                        Text(Self.weekday.string(from: day)).font(.caption2.weight(.semibold))
                        Text("\(cal.component(.day, from: day))").font(.title3.weight(.bold)).monospacedDigit()
                        HStack(spacing: 3) {
                            ForEach(Array(items.prefix(4).enumerated()), id: \.offset) { _, item in
                                Circle().fill(on ? Theme.inverse : dotColor(item.kind)).frame(width: 5, height: 5)
                            }
                        }
                        .frame(height: 5)
                    }
                    .frame(width: 58).padding(.vertical, 6)
                    .foregroundStyle(on ? Theme.inverse : (cal.isDateInToday(day) ? Theme.accent : Theme.text))
                    .background(Capsule().fill(on ? Theme.text : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.longDay.string(from: day))
            }
            Button { model.showDay(cal.date(byAdding: .day, value: 7, to: model.scheduleDay)!) } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(.borderless).help("Minggu berikutnya")
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(dayLine(model.scheduleItems(on: model.scheduleDay, now: now))).font(.caption).foregroundStyle(Theme.text2)
                if let errors = model.agenda?.errors, !errors.isEmpty {
                    Text("Kalender tidak terbaca: \(errors.map { $0.components(separatedBy: ":")[0] }.joined(separator: ", "))")
                        .font(.caption2).foregroundStyle(Theme.warning)
                }
            }
            if !cal.isDateInToday(model.scheduleDay) {
                Button("Hari ini") { picked = nil; model.showDay(Date()) }.controlSize(.small)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
    }

    private func dayLine(_ items: [ScheduleItem]) -> String {
        let review = items.filter { $0.kind == .review }.count
        let live = items.contains { $0.kind == .live }
        var parts = [L("\(items.count) meeting")]
        if review > 0 { parts.append(L("\(review) perlu ditinjau")) }
        if live { parts.append(L("sedang merekam")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Timeline

    @ViewBuilder private func timeline(_ items: [ScheduleItem], now: Date) -> some View {
        if items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Tidak ada meeting di hari ini").font(.headline)
                Text(model.agenda == nil
                     ? "Kalender belum terbaca. Hubungkan Google atau Lark di Pengaturan › Koneksi supaya jadwal muncul di sini."
                     : "Rekaman manual tetap bisa dimulai dari ikon MeetRecorder di menu bar.")
                    .font(.callout).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 24)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Schedule.rows(items, now: now)) { row in
                    switch row {
                    case .gap(let from, let to, let containsNow):
                        gapRow(from: from, to: to, containsNow: containsNow, now: now)
                    case .item(let item):
                        blockRow(item, selected: item.id == selectedID(items, now: now), now: now)
                    }
                }
            }
        }
    }

    private func gapRow(from: Date, to: Date, containsNow: Bool, now: Date) -> some View {
        let minutes = to.timeIntervalSince(from) / 60
        let label = containsNow ? L("sekarang \(Clock.time.string(from: now))")
            : minutes >= 120 ? L("jeda \(Int(minutes / 60)) jam") : minutes >= 45 ? L("jeda \(Int(minutes)) menit") : ""
        return HStack(spacing: 12) {
            Text(Clock.time.string(from: from)).font(.caption2).monospacedDigit().foregroundStyle(Theme.text3).frame(width: 44, alignment: .leading)
            Rectangle().fill(containsNow ? Theme.danger : Theme.border).frame(height: containsNow ? 2 : 1)
            if !label.isEmpty {
                Text(label).font(.caption2.weight(containsNow ? .bold : .regular)).foregroundStyle(containsNow ? Theme.danger : Theme.text3)
            }
        }
        .frame(height: minutes > 60 ? 30 : max(16, minutes / 60 * 40))
    }

    private func blockRow(_ item: ScheduleItem, selected: Bool, now: Date) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(Clock.time.string(from: item.start)).font(.caption.weight(.semibold)).monospacedDigit()
                .frame(width: 44, alignment: .leading).padding(.top, 10)
            Button { picked = item.id } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(item.title).font(.body.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 8)
                        if item.kind == .live {
                            LiveBars(animate: !reduceMotion)
                            Text(Clock.timestamp(now.timeIntervalSince(item.start))).font(.caption.weight(.bold)).monospacedDigit()
                                .foregroundStyle(Theme.danger)
                        }
                        StateChip(kind: item.kind)
                    }
                    Text(meta(item)).font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
                    if let id = item.meetingID, let lanes = model.dayLanes[id], !lanes.isEmpty {
                        ShareBar(lanes: lanes)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: max(56, item.end.timeIntervalSince(item.start) / 60 * 1.6), alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(item.kind == .live ? Theme.dangerSubtle
                                                                     : item.kind == .upcoming ? Theme.bg : Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(selected ? Theme.accent : (item.kind == .upcoming ? Theme.borderStrong : Theme.border),
                                  style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: item.kind == .upcoming && !selected ? [4, 3] : [])))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .animation(.easeOut(duration: 0.15), value: selected)
        }
        .padding(.vertical, 4)
    }

    private func meta(_ item: ScheduleItem) -> String {
        let minutes = Int((item.end.timeIntervalSince(item.start) / 60).rounded())
        let span = L("\(Clock.time.string(from: item.start)) sampai \(Clock.time.string(from: item.end))")
        switch item.kind {
        case .saved: return L("\(span) · \(minutes) menit · tersimpan di Lark")
        case .review: return L("\(span) · \(minutes) menit · ringkasan siap")
        case .processing: return L("\(span) · \(minutes) menit · sedang diproses")
        case .failed: return L("\(span) · gagal diproses")
        case .live: return L("Mulai \(Clock.time.string(from: item.start)) · berhenti sendiri saat meeting selesai")
        case .upcoming: return L("\(span) · kartu rekam muncul saat meeting dimulai")
        case .notRecorded: return L("\(span) · tidak direkam")
        }
    }

    private func dotColor(_ kind: ScheduleItem.Kind) -> Color {
        switch kind {
        case .review: return Theme.accent
        case .live, .failed: return Theme.danger
        case .saved: return Theme.success
        default: return Theme.borderStrong
        }
    }

    // MARK: Detail panel

    @ViewBuilder private func detail(_ item: ScheduleItem?, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let item {
                VStack(alignment: .leading, spacing: 8) {
                    Text(kicker(item.kind)).font(.caption.weight(.semibold)).foregroundStyle(kickerColor(item.kind))
                    Text(item.title).font(.title3.weight(.bold)).fixedSize(horizontal: false, vertical: true)
                    Text(meta(item)).font(.caption).foregroundStyle(Theme.text2).fixedSize(horizontal: false, vertical: true)
                    if let id = item.meetingID, let lanes = model.dayLanes[id], !lanes.isEmpty {
                        MiniLanes(lanes: lanes, length: max(item.end.timeIntervalSince(item.start), lanes.flatMap(\.spans).map(\.upperBound).max() ?? 1))
                    }
                    if let id = item.meetingID, let summary = model.daySummaries[id], summary.isOK {
                        ForEach(Array(summary.summary.prefix(3).enumerated()), id: \.offset) { index, point in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(point).font(.callout).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                if let t = summary.pointTime(index) { PlayChip(seconds: t) { model.openMeeting(id, at: t) } }
                            }
                        }
                    }
                    action(item)
                }
                .id(item.id)
                .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
            }
            Spacer(minLength: 0)
            dueToday
        }
        .padding(20)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: item?.id)
    }

    @ViewBuilder private func action(_ item: ScheduleItem) -> some View {
        switch item.kind {
        case .review:
            if let id = item.meetingID { primary(L("Tinjau dan simpan")) { model.openMeeting(id) } }
        case .saved, .processing, .failed:
            if let id = item.meetingID { secondary(L("Buka meeting")) { model.openMeeting(id) } }
        case .live:
            secondary(L("Hentikan rekaman")) { model.actions.stop() }
        case .upcoming, .notRecorded:
            if let previous = model.meetings.first(where: { $0.title.caseInsensitiveCompare(item.title) == .orderedSame && $0.startedAt < item.start }) {
                secondary(L("Buka meeting sebelumnya (\(Clock.longDate.string(from: previous.startedAt)))")) { model.openMeeting(previous.id) }
            }
        }
    }

    private func primary(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(Capsule().fill(Theme.accentFill))
        }
        .buttonStyle(.plain).padding(.top, 4)
    }

    private func secondary(_ title: String, _ run: @escaping () -> Void) -> some View {
        Button(title, action: run).padding(.top, 4)
    }

    private var dueToday: some View {
        let cal = Calendar.current
        let due = model.boardItems.filter { entry in
            guard !entry.item.done, let date = ActionItemBoard.dueDate(entry.item) else { return false }
            return date < cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        }.prefix(4)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Jatuh tempo hari ini").font(.callout.weight(.bold))
                Spacer()
                Button("Semua") { model.openActionItems() }.buttonStyle(.link).font(.caption)
            }
            if due.isEmpty {
                Text("Tidak ada action item yang jatuh tempo.").font(.caption).foregroundStyle(Theme.text2)
            }
            ForEach(Array(due)) { entry in
                HStack(alignment: .top, spacing: 8) {
                    Toggle("", isOn: Binding(get: { entry.item.done }, set: { model.setDone($0, for: entry) }))
                        .toggleStyle(.checkbox).labelsHidden()
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.item.title).font(.callout.weight(.semibold)).lineLimit(2)
                        Text(ActionItemBoard.bucket(entry.item) == .overdue ? "Lewat tenggat \(entry.item.due ?? "")" : "Hari ini")
                            .font(.caption2).foregroundStyle(ActionItemBoard.bucket(entry.item) == .overdue ? Theme.danger : Theme.text2)
                    }
                }
            }
        }
    }

    private func kicker(_ kind: ScheduleItem.Kind) -> String {
        switch kind {
        case .saved: return L("Tersimpan di Lark")
        case .review: return L("Ringkasan siap, perlu ditinjau")
        case .processing: return L("Sedang diproses")
        case .failed: return L("Gagal diproses")
        case .live: return L("Sedang merekam")
        case .upcoming: return L("Nanti")
        case .notRecorded: return L("Tidak direkam")
        }
    }

    private func kickerColor(_ kind: ScheduleItem.Kind) -> Color {
        switch kind {
        case .saved: return Theme.success
        case .review: return Theme.accent
        case .live, .failed: return Theme.danger
        default: return Theme.text2
        }
    }

    static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = AppLanguage.dateLocale
        f.dateFormat = "EEE"
        return f
    }()

    static let longDay: DateFormatter = {
        let f = DateFormatter()
        f.locale = AppLanguage.dateLocale
        f.dateFormat = "EEEE, d MMMM"
        return f
    }()
}

struct StateChip: View {
    let kind: ScheduleItem.Kind

    var body: some View {
        let (text, fg, bg): (String, Color, Color) = switch kind {
        case .saved: (L("Tersimpan"), Theme.success, Theme.successSubtle)
        case .review: (L("Perlu ditinjau"), Theme.accent, Theme.accentSubtle)
        case .processing: (L("Diproses"), Theme.text2, Theme.hover)
        case .failed: (L("Gagal"), Theme.danger, Theme.dangerSubtle)
        case .live: (L("Merekam"), Theme.danger, Theme.dangerSubtle)
        case .upcoming: (L("Nanti"), Theme.text2, Theme.hover)
        case .notRecorded: (L("Tidak direkam"), Theme.text3, Theme.hover)
        }
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(fg)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Capsule().fill(bg))
    }
}

/// Who talked how much: one thin bar split by speaker share.
struct ShareBar: View {
    let lanes: [SpeakerLane]

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 1) {
                ForEach(lanes) { lane in
                    Rectangle().fill(SpeakerColor.color(for: lane.label))
                        .frame(width: max(2, geo.size.width * lane.share - 1))
                }
            }
        }
        .frame(height: 4)
        .clipShape(Capsule())
        .accessibilityLabel(lanes.map { L("\($0.name) \(Int(($0.share * 100).rounded())) persen") }.joined(separator: ", "))
    }
}

/// Small read-only speaker lanes for the detail panel.
struct MiniLanes: View {
    let lanes: [SpeakerLane]
    let length: Double

    var body: some View {
        VStack(spacing: 4) {
            ForEach(lanes.prefix(5)) { lane in
                HStack(spacing: 8) {
                    Text(lane.name).font(.caption2.weight(.semibold)).foregroundStyle(SpeakerColor.color(for: lane.label))
                        .lineLimit(1).frame(width: 64, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.hover)
                            ForEach(Array(lane.spans.enumerated()), id: \.offset) { _, span in
                                RoundedRectangle(cornerRadius: 2).fill(SpeakerColor.color(for: lane.label))
                                    .frame(width: max(1.5, geo.size.width * (span.upperBound - span.lowerBound) / length))
                                    .offset(x: geo.size.width * span.lowerBound / length)
                            }
                        }
                    }
                    .frame(height: 6)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bg))
    }
}

/// A recording in progress: the brand gradient bars moving (a real state, so the motion carries meaning).
struct LiveBars: View {
    let animate: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 12, paused: !animate)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<7, id: \.self) { i in
                    Capsule().fill(Theme.brandGradient)
                        .frame(width: 3, height: animate ? 6 + 10 * abs(sin(t * 3 + Double(i) * 0.7)) : 10)
                }
            }
            .frame(height: 16)
        }
        .accessibilityHidden(true)
    }
}
