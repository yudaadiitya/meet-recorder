import RecorderCore
import SwiftUI
import UniformTypeIdentifiers

/// The glass sidebar: logo and quick icons on top, a rail of round buttons (Beranda, Perlu perhatian, Jadwal,
/// Semua action item) beside the meeting history grouped by day, and the account/settings avatar at the bottom.
/// The window's traffic lights sit over its top-left corner.
struct SidebarView: View {
    @ObservedObject var model: LibraryModel
    @State private var searching = false
    @State private var collapsed = false
    @FocusState private var searchFocused: Bool
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Color.clear.frame(height: 22)   // room for the traffic lights
            header
            if searching || !model.searchText.isEmpty { searchField }
            if let state = model.recording { StatusCard(state: state, actions: model.actions) }
            notices
            HStack(alignment: .top, spacing: 6) {
                rail
                if !collapsed { history }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 14).padding(.top, 4)
        .frame(width: collapsed ? 74 : 300)
        .frame(maxHeight: .infinity)
        .glassPanel()
        .animation(.easeOut(duration: 0.2), value: collapsed)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter { url in
                LibraryModel.importTypes.contains { type in UTType(filenameExtension: url.pathExtension)?.conforms(to: type) == true }
            }
            guard !files.isEmpty else { return false }
            Task { await model.importFiles(files) }
            return true
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 2) {
            BrandMark().frame(width: 30, height: 30).frame(width: 48)
                .accessibilityLabel("MeetRecorder")
            Spacer(minLength: 0)
            if !collapsed {
                iconButton("magnifyingglass", L("Cari judul atau isi transkrip")) {
                    searching.toggle()
                    if searching { searchFocused = true } else { model.searchText = "" }
                }
                iconButton("square.and.arrow.down", L("Impor rekaman")) { model.chooseFilesToImport() }
                    .disabled(model.importing != nil)
            }
            iconButton(collapsed ? "sidebar.left" : "sidebar.leading", collapsed ? L("Tampilkan riwayat") : L("Sembunyikan riwayat")) {
                collapsed.toggle()
            }
        }
    }

    private func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(Theme.text)
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help).accessibilityLabel(help)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.text3)
            TextField(L("Cari judul atau isi transkrip"), text: $model.searchText)
                .textFieldStyle(.plain).focused($searchFocused)
                .onExitCommand { model.searchText = ""; searching = false }
            if !model.searchText.isEmpty {
                Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.text3) }
                    .buttonStyle(.plain).accessibilityLabel(L("Hapus pencarian"))
            }
        }
        .padding(.horizontal, 10).frame(height: 32)
        .background(Capsule().fill(Theme.input))
        .overlay(Capsule().strokeBorder(Theme.borderStrong))
    }

    @ViewBuilder private var notices: some View {
        if model.ssdMissing {
            Label("Disk eksternal tidak terpasang — hanya sesi internal", systemImage: "externaldrive.badge.xmark")
                .font(.caption).foregroundStyle(Theme.text2).frame(maxWidth: .infinity, alignment: .leading)
        }
        if let importing = model.importing {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(importing).font(.caption).foregroundStyle(Theme.text2).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Rail

    private var rail: some View {
        VStack(spacing: 12) {
            RailButton(symbol: "sparkles", label: L("Beranda"), on: model.section == .home) { model.openHome() }
            RailButton(symbol: "lightbulb", label: L("Perlu perhatian"), on: model.section == .attention,
                       badge: model.attentionCount > 0 ? model.attentionCount : nil) { model.openAttention() }
            RailButton(symbol: "calendar", label: L("Jadwal"), on: model.section == .schedule) { model.openSchedule() }
            RailButton(symbol: "checkmark.circle", label: model.openActionItemCount > 0
                       ? L("Semua action item · \(model.openActionItemCount) belum selesai") : L("Semua action item"),
                       on: model.section == .actions) { model.openActionItems() }
            Spacer(minLength: 0)
            avatar
        }
        .frame(width: 48)
        .frame(maxHeight: .infinity)
    }

    private var avatar: some View {
        Button {
            model.showSettings(model.settingsAttentionTab ?? model.settingsTab)
        } label: {
            Text(String(AppDefaults.settings.userName?.first ?? "M").uppercased())
                .font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(LinearGradient(colors: [Color(red: 0.96, green: 0.76, blue: 0.55),
                                                                   Color(red: 0.79, green: 0.45, blue: 0.60)],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(Circle().strokeBorder(Theme.selectedBorder, lineWidth: 2))
                .overlay(alignment: .topTrailing) {
                    if model.settingsAttentionTab != nil { Circle().fill(.orange).frame(width: 10, height: 10) }
                }
        }
        .buttonStyle(.plain)
        .help(model.settingsAttentionSummary ?? L("Pengaturan: persiapan, koneksi akun, dan kosakata"))
        .accessibilityLabel(L("Pengaturan"))
    }

    // MARK: History

    private var orderedIDs: [String] { model.groups.flatMap { $0.meetings.map(\.id) } }

    private var history: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: []) {
                    ForEach(model.groups) { group in
                        Text(group.title).font(.system(size: 12)).foregroundStyle(Theme.text2)
                            .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 4)
                        ForEach(group.meetings) { meeting in
                            HistoryRow(meeting: meeting, snippet: model.searchHits?[meeting.id]?.snippet,
                                       selected: model.selectedID == meeting.id) { listFocused = true; model.openMeeting(meeting.id) }
                                .id(meeting.id)
                        }
                    }
                    if model.groups.isEmpty {
                        Text(model.searchHits == nil ? L("Belum ada rekaman") : L("Tidak ada yang cocok"))
                            .font(.callout).foregroundStyle(Theme.text2).padding(10)
                    }
                }
                .padding(.bottom, 8)
            }
            .scrollIndicators(.hidden)
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onKeyPress(.downArrow) { move(1); return .handled }
            .onKeyPress(.upArrow) { move(-1); return .handled }
            .onChange(of: model.selectedID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
            }
        }
    }

    private func move(_ step: Int) {
        let ids = orderedIDs
        guard !ids.isEmpty else { return }
        let index = model.selectedID.flatMap { ids.firstIndex(of: $0) }
        let next = index.map { min(max($0 + step, 0), ids.count - 1) } ?? 0
        model.openMeeting(ids[next])
    }
}

/// The logo: a dotted disc.
struct BrandMark: View {
    var body: some View {
        Canvas { context, size in
            let scale = size.width / 28
            func dot(_ x: Double, _ y: Double, _ r: Double) {
                context.fill(Path(ellipseIn: CGRect(x: (x - r) * scale, y: (y - r) * scale, width: 2 * r * scale, height: 2 * r * scale)),
                             with: .foreground)
            }
            dot(14, 14, 2.2)
            for i in 0..<6 { let a = Double(i) * .pi / 3; dot(14 + 5 * cos(a), 14 + 5 * sin(a), 1.7) }
            for i in 0..<12 { let a = Double(i) * .pi / 6; dot(14 + 10 * cos(a), 14 + 10 * sin(a), 1.3) }
        }
        .foregroundStyle(Theme.text)
        .accessibilityHidden(true)
    }
}

struct HistoryRow: View {
    let meeting: MeetingSummary
    let snippet: String?
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(meeting.title).font(.system(size: 14, weight: selected ? .semibold : .regular)).lineLimit(1)
                    if meeting.visibility == .privat { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(Theme.text3) }
                }
                HStack(spacing: 4) {
                    Text("\(Clock.time.string(from: meeting.startedAt)) · \(Clock.minutes(meeting.duration))")
                    stageBadge
                    outboxBadge
                }
                .font(.caption).foregroundStyle(Theme.text3).lineLimit(1)
                if let snippet { Text(snippet).font(.caption2).foregroundStyle(Theme.text3).lineLimit(2) }
            }
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(selected ? Theme.selected : (hovering ? Theme.hover : Color.clear)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Theme.selectedBorder : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var outboxBadge: some View {
        switch meeting.outbox {
        case .summaryReady: Label("ringkasan", systemImage: "text.badge.checkmark")
        case .summaryFailed: Label("ringkasan gagal", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
        case .saved: Label("di Lark", systemImage: "doc.text")
        case .sent: Label("terkirim", systemImage: "paperplane")
        case .acked: Label("Hermes ✓", systemImage: "checkmark.bubble").foregroundStyle(Theme.success)
        case .none: EmptyView()
        }
    }

    @ViewBuilder private var stageBadge: some View {
        switch meeting.stage {
        case .processing: Label("memproses", systemImage: "hourglass").labelStyle(.titleAndIcon)
        case .queued: Text("· antri")
        case .failed: Label("gagal", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
        case .recording: Label("merekam", systemImage: "record.circle").foregroundStyle(Theme.danger)
        case .awaitingConsent: Text("· menunggu persetujuan")
        case .unreadable: Label("tidak terbaca", systemImage: "exclamationmark.triangle").foregroundStyle(Theme.warning)
        case .transcribed: EmptyView()
        }
    }
}

struct StatusCard: View {
    let state: RecordingState
    let actions: RecordingActions

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 6) {
                switch state.phase {
                case .awaitingConsent:
                    Label("Meeting terdeteksi · \(state.app)", systemImage: "record.circle")
                        .font(.headline)
                    Text("Ditampung sejak \(Clock.time.string(from: state.startedAt)) · \(Clock.timestamp(context.date.timeIntervalSince(state.startedAt)))")
                        .font(.caption)
                        .foregroundStyle(Theme.text2)
                    HStack(spacing: 6) {
                        Button("Rekam (tim)") { actions.consent(.team) }
                            .buttonStyle(GlassButtonStyle(kind: .primary, height: 28))
                        Button("Privat") { actions.consent(.privat) }.buttonStyle(GlassButtonStyle(kind: .secondary, height: 28))
                        Button("Tidak") { actions.consent(.skip) }.buttonStyle(GlassButtonStyle(kind: .secondary, height: 28))
                    }
                case .recording:
                    HStack(spacing: 8) {
                        OrbView(state: .listening, size: 26).frame(width: 34, height: 34)
                        Text("Merekam (\(state.visibility?.rawValue ?? "?")) · \(Clock.timestamp(context.date.timeIntervalSince(state.startedAt)))")
                            .font(.headline).foregroundStyle(Theme.danger)
                    }
                    Button("Hentikan") { actions.stop() }.buttonStyle(GlassButtonStyle(kind: .secondary, height: 28))
                }
            }
            .foregroundStyle(Theme.text)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(radius: 14)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(state.phase == .recording ? Theme.danger.opacity(0.7) : Color.orange.opacity(0.7)))
        }
    }
}
