import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import RecorderCore

/// What the sidebar status card shows; fed by the app from `RecordingCoordinator`.
public struct RecordingState: Equatable {
    public enum Phase: Equatable { case awaitingConsent, recording }
    public let phase: Phase
    public let app: String
    public let visibility: Visibility?
    public let startedAt: Date

    public init(phase: Phase, app: String, visibility: Visibility?, startedAt: Date) {
        self.phase = phase
        self.app = app
        self.visibility = visibility
        self.startedAt = startedAt
    }
}

public struct RecordingActions {
    public var consent: (ConsentAnswer) -> Void
    public var stop: () -> Void

    public init(consent: @escaping (ConsentAnswer) -> Void, stop: @escaping () -> Void) {
        self.consent = consent
        self.stop = stop
    }
}

@MainActor
public final class LibraryModel: ObservableObject {
    @Published public private(set) var meetings: [MeetingSummary] = []
    @Published public var selectedID: String? {
        didSet {
            if selectedID != nil { showActionItems = false; showSchedule = false; showAttention = false }
            if selectedID != oldValue {
                voiceSuggestions = []   // never show (or accept) another meeting's suggestions
                voiceGeneration += 1
                Task { await loadSelected() }
            }
        }
    }
    /// The detail area shows "Semua action item" instead of a meeting.
    @Published public var showActionItems = false
    /// Light / dark / follow macOS, for every window of the app.
    @Published public var appearance = AppearanceMode.saved {
        didSet { appearance.apply() }
    }
    /// The detail area shows "Perlu perhatian".
    @Published public var showAttention = false
    /// The detail area shows the week schedule (Jadwal). With nothing else chosen the start screen is Beranda.
    @Published public var showSchedule = false
    @Published public private(set) var agenda: Agenda?
    @Published public var scheduleDay = Calendar.current.startOfDay(for: Date())
    /// Speaker lanes of the meetings on the visible day, by meeting id (loaded on demand, small files).
    @Published public private(set) var dayLanes: [String: [SpeakerLane]] = [:]
    @Published public private(set) var daySummaries: [String: SummaryDoc] = [:]
    private var pendingSeek: Double?
    private var agendaFetchedAt: Date?
    @Published public private(set) var boardItems: [BoardItem] = []
    @Published public private(set) var doc: TranscriptDoc?
    @Published public private(set) var annotations = Annotations()
    @Published public var searchText = "" {
        didSet { updateSearch() }
    }
    @Published public private(set) var searchHits: [String: SearchHit]?
    @Published public private(set) var busy = false
    @Published public private(set) var busyLabel: String?
    @Published public private(set) var summary: SummaryDoc?
    @Published public private(set) var publish: PublishState?
    @Published public private(set) var annotationsModified: Date?
    @Published public private(set) var lark: LarkSettings?
    @Published public var alert: String?
    /// "Tanya tentang meeting Anda" (Beranda): the last question, its answer, and whether one is being worked on.
    @Published public internal(set) var asked: String?
    @Published public internal(set) var askReply: AskReply?
    @Published public internal(set) var askError: String?
    @Published public internal(set) var asking = false
    /// "Tulis follow-up" (Perlu perhatian): the draft for one action item.
    @Published public internal(set) var draft: FollowUpDraft?
    /// Names suggested by voice for the open meeting (worker voices.py); shown until confirmed or turned down.
    @Published public internal(set) var voiceSuggestions: [VoiceSuggestion] = []
    /// Settings › Kenali suara: whether it is on, and the people who have a voiceprint.
    @Published public internal(set) var voiceSuggest = AppDefaults.settings.voiceSuggest ?? (AppDefaults.edition == .full)
    @Published public internal(set) var voicePeople: [VoicePerson] = []
    /// Bumped on every voice-suggest request and meeting change; only the latest answer is shown.
    var voiceGeneration = 0
    @Published public var recording: RecordingState?
    /// Which tab the center pane shows ("Transkrip" / "Ringkasan").
    @Published public var showSummary = true   // narrow window: summary first
    @Published public private(set) var connections: Connections?
    @Published public private(set) var checkingConnections = false
    @Published public private(set) var connectionsError: String?
    @Published public var settingsTab: SettingsTab = .vocabulary
    @Published public var larkSaveError: String?
    @Published public private(set) var larkFolder: LarkFolderInfo?
    @Published public private(set) var setup: SetupReport?
    @Published public private(set) var checkingSetup = false
    @Published public private(set) var setupBusy: String?
    @Published public private(set) var setupError: String?
    @Published public private(set) var modelProgress: ModelProgress?
    @Published public private(set) var routineRules: [RoutineRuleInfo] = []
    @Published public private(set) var routineResolve: RoutineResolve?
    @Published public private(set) var routineBusy = false
    @Published public private(set) var detectApps: [String] = AppDefaults.detectApps
    @Published public private(set) var importing: String?
    @Published public private(set) var templates: [SummaryTemplate] = []
    @Published public private(set) var summaryEngine = AppDefaults.settings.summaryEngine
    @Published public private(set) var apiModel = AppDefaults.settings.apiModel
    @Published public private(set) var openaiBaseURL = AppDefaults.settings.openaiBaseURL
    @Published public private(set) var openaiModel = AppDefaults.settings.openaiModel
    @Published public private(set) var redact = AppDefaults.settings.redact
    @Published public private(set) var autoSaveLark = AppDefaults.settings.autoSaveLark
    @Published public private(set) var summaryLanguage = AppDefaults.settings.summaryLanguage
    @Published public private(set) var sttLanguage = AppDefaults.settings.effectiveSTTLanguage(edition: AppDefaults.edition)
    @Published public private(set) var detectConfirmed = AppDefaults.settings.detectConfirmed
    @Published public private(set) var micPermission: PermissionState = .unknown
    @Published public private(set) var notificationPermission: PermissionState = .unknown
    @Published public private(set) var calendarPermission: PermissionState = .unknown

    public let player = AudioPlayerModel()
    public let vocabularyURL: URL
    public var actions: RecordingActions
    public var openSettings: () -> Void = {}
    /// Worker state folder (lark.json, connections.json, login scripts); overridable for snapshots.
    public var stateDir: URL = AppDefaults.stateDir
    private var loginStartedAt: Date?
    private var setupTerminalStartedAt: Date?
    private var progressTimer: Timer?

    private var roots: () -> [URL]
    let worker: WorkerRunning
    private var timer: Timer?
    private var loadedFingerprint: String?
    private var texts: [String: String] = [:]
    private var textFingerprints: [String: String] = [:]
    private var renderTask: Task<Void, Never>?

    public init(roots: @escaping () -> [URL], worker: WorkerRunning, vocabularyURL: URL, actions: RecordingActions) {
        self.roots = roots
        self.worker = worker
        self.vocabularyURL = vocabularyURL
        self.actions = actions
    }

    // MARK: - Refresh

    /// Snapshot/testing: read sessions from other folders.
    public func overrideRoots(_ urls: [URL]) {
        roots = { urls }
        meetings = []
    }

    public func start() {
        loadConnections()
        loadSetup()
        loadRoutineRules()
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    public func stopRefreshing() {
        timer?.invalidate()
        timer = nil
    }

    /// Cheap: only stats files of unchanged sessions (see LibraryScanner fingerprints).
    public func refresh() {
        let fresh = LibraryScanner.scan(roots: roots(), previous: meetings)
        if fresh != meetings {
            meetings = fresh
            loadBoard()   // summaries change with the sessions (cheap: one small file per meeting)
            if showSchedule { loadDay() }
        }
        if let selected, selected.fingerprint != loadedFingerprint, !busy {
            Task { await loadSelected() }
        }
        indexTexts()
    }

    public var ssdMissing: Bool { AppDefaults.externalDiskMissing }

    public var selected: MeetingSummary? { meetings.first { $0.id == selectedID } }

    public var groups: [DayGroup] {
        let visible = searchHits.map { hits in meetings.filter { hits[$0.id] != nil } } ?? meetings
        return LibraryGrouping.byDay(visible)
    }

    public var lines: [DisplayLine] { doc.map { annotations.displayLines($0) } ?? [] }

    public func wordCount(for label: String) -> Int {
        lines.filter { $0.label == label }.reduce(0) { $0 + $1.text.split(separator: " ").count }
    }

    /// Calendar invitees first, then names already used in this meeting.
    public var nameSuggestions: [String] {
        var names = doc?.attendees ?? []
        for name in annotations.speakers.values where !names.contains(name) { names.append(name) }
        return names
    }

    public func loadSelected() async {
        guard let meeting = selected else {
            doc = nil
            annotations = Annotations()
            summary = nil
            publish = nil
            player.stop()
            return
        }
        let dir = meeting.dir
        let state = stateDir
        let loaded = await Task.detached(priority: .userInitiated) {
            () -> (TranscriptDoc?, Annotations, SummaryDoc?, PublishState?, Date?, LarkSettings?) in
            (try? TranscriptDoc.load(from: dir), (try? AnnotationStore.load(from: dir)) ?? Annotations(),
             SummaryStore.load(from: dir), PublishState.load(from: dir), AnnotationStore.modified(in: dir),
             LarkSettings.load(from: state))
        }.value
        guard selectedID == meeting.id else { return }
        doc = loaded.0
        annotations = loaded.1
        summary = loaded.2
        publish = loaded.3
        annotationsModified = loaded.4
        lark = loaded.5
        loadedFingerprint = meeting.fingerprint
        Task { await loadVoiceSuggestions() }
        await player.load(dir)
        if let t = pendingSeek, selectedID == meeting.id {
            pendingSeek = nil
            player.play(from: t)
        }
    }

    // MARK: - Search

    private func indexTexts() {
        let pending = meetings.filter { $0.stage == .transcribed && textFingerprints[$0.id] != $0.fingerprint }
        guard !pending.isEmpty else { return }
        Task.detached(priority: .utility) { [pending] in
            var loaded: [(String, String, String)] = []
            for meeting in pending {
                if let doc = try? TranscriptDoc.load(from: meeting.dir) {
                    loaded.append((meeting.id, meeting.fingerprint, doc.segments.map(\.text).joined(separator: " ")))
                }
            }
            let results = loaded
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (id, fingerprint, text) in results {
                    self.texts[id] = text
                    self.textFingerprints[id] = fingerprint
                }
                self.updateSearch()
            }
        }
    }

    private func updateSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchHits = nil
            return
        }
        let hits = LibrarySearch.run(query, meetings: meetings, texts: texts)
        searchHits = Dictionary(hits.map { ($0.meetingID, $0) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: - Corrections

    public func saveEdit(lineID: Int, text: String, speaker: String) {
        guard let segment = doc?.segments.first(where: { $0.id == lineID }) else { return }
        mutateAnnotations { $0.upsertEdit(for: segment, text: text, speaker: speaker) }
    }

    public func setOffRecord(_ off: Bool, lineID: Int) {
        guard let segment = doc?.segments.first(where: { $0.id == lineID }) else { return }
        mutateAnnotations { $0.setOffRecord(off, for: segment) }
    }

    public func setName(_ name: String?, for label: String) {
        setName(name, for: [label])
    }

    /// One write for several labels (a voice the diarizer split in two), then one refresh of the voice suggestions:
    /// a new name is a new voiceprint (or one fewer), so the open meeting's suggestions may change.
    @discardableResult
    public func setName(_ name: String?, for labels: [String]) -> Bool {
        guard selected != nil, !busy else { return false }
        mutateAnnotations { annotations in labels.forEach { annotations.setName(name, for: $0) } }
        Task { await loadVoiceSuggestions() }
        return true
    }

    public func removeOrphan(at index: Int) {
        mutateAnnotations { $0.removeOrphan(at: index) }
    }

    private func mutateAnnotations(_ change: (inout Annotations) -> Void) {
        guard let dir = selected?.dir, !busy else { return }
        do {
            annotations = try AnnotationStore.update(in: dir, change)
            annotationsModified = AnnotationStore.modified(in: dir)
            scheduleRender(dir)
        } catch {
            alert = L("Gagal menyimpan koreksi: \(error.localizedDescription)")
        }
    }

    /// Keep transcript.md in sync (debounced). If the worker is busy, its own run renders anyway.
    private func scheduleRender(_ dir: URL) {
        renderTask?.cancel()
        renderTask = Task { [worker] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            _ = await worker.run(["render", dir.path])
        }
    }

    // MARK: - Actions

    public func reprocess() async {
        guard let meeting = selected else { return }
        await runWorker(L("Memproses ulang transkrip…"), ["transcribe", "--force", meeting.dir.path], failure: L("Proses ulang gagal"))
    }

    // MARK: - Summary & sending (stage 2)

    public var summaryIsStale: Bool { summary?.isStale(annotationsModified: annotationsModified) ?? false }

    /// `template`: an id, "auto" (from the title), or nil = keep this meeting's current choice.
    public func regenerateSummary(template: String? = nil) async {
        guard let meeting = selected else { return }
        let engine = ["codex": "Codex", "api": "API Anthropic", "openai_compat": openaiModel][summaryEngine] ?? "Claude"  // product names
        await runWorker(L("Membuat ringkasan dengan \(engine)…"),
                        ["summarize", meeting.dir.path] + (template.map { ["--template", $0] } ?? []),
                        failure: L("Ringkasan gagal"))
    }

    // MARK: - MCP (agents reading the meeting library)

    public func mcpLaunch(includePrivate: Bool) -> MCPLaunch {
        MCPLaunch(uv: AppDefaults.uvBinary.path, project: AppDefaults.workerProject.path,
                  venv: AppDefaults.workerEnvironment?.path, edition: AppDefaults.edition.rawValue, includePrivate: includePrivate)
    }

    /// Opens Terminal running `claude mcp add …` or `codex mcp add …`.
    public func registerMCP(client: String, includePrivate: Bool) {
        let launch = mcpLaunch(includePrivate: includePrivate)
        let (title, command) = client == "codex" ? ("Codex", launch.codex) : ("Claude Code", launch.claudeCode)
        do {
            NSWorkspace.shared.open(try TerminalScript.write(id: "mcp-\(client)", title: L("Menghubungkan MeetRecorder ke \(title)"),
                                                             command: command + " && echo '" + L("Terhubung. Buka sesi baru di \(title).") + "'",
                                                             in: stateDir))
        } catch {
            alert = L("Gagal membuka Terminal: \(error.localizedDescription)")
        }
    }

    public func copyMCPConfig(includePrivate: Bool) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(mcpLaunch(includePrivate: includePrivate).json, forType: .string)
    }

    // MARK: - Summary templates

    public func loadTemplates() async {
        _ = await worker.run(["templates-list"])
        reloadTemplatesFromDisk()
    }

    public func reloadTemplatesFromDisk() {
        templates = SummaryTemplateCatalog.load(from: stateDir)
    }

    /// Add (id nil) or change one of the user's own templates.
    public func saveTemplate(id: String?, name: String, keywords: String, instructions: String) async -> Bool {
        let result = await worker.run(["template-set", "--name", name, "--keywords", keywords, "--instructions", instructions]
                                      + (id.map { ["--id", $0] } ?? []))
        if result.exitCode != 0 { alert = L("Template tidak tersimpan: \(result.stderrTail)") }
        await loadTemplates()
        return result.exitCode == 0
    }

    public func removeTemplate(_ id: String) async {
        _ = await worker.run(["template-remove", "--id", id])
        await loadTemplates()
    }

    public func updateActionItem(_ id: String, _ change: @escaping (inout ActionItem) -> Void) {
        guard let dir = selected?.dir, !busy else { return }
        do {
            summary = try SummaryStore.updateItems(in: dir) { items in
                if let index = items.firstIndex(where: { $0.id == id }) { change(&items[index]) }
            }
        } catch {
            alert = L("Gagal menyimpan action item: \(error.localizedDescription)")
        }
    }

    public func send(again: Bool = false, routine: Bool = false) async {
        guard let meeting = selected else { return }
        let args = ["publish", meeting.dir.path] + (again ? ["--again"] : []) + (routine ? ["--routine"] : [])
        await runWorker(again ? L("Mention ulang…") : L("Mengirim ke Lark…"), args, failure: L("Kirim ke Lark gagal"))
    }

    /// "Simpan ke Lark (pribadi)": create the private doc only; no group share, Hermes is not mentioned.
    public func savePersonal() async {
        guard let meeting = selected, !busy else { return }
        busy = true
        busyLabel = L("Menyimpan ke Lark…")
        let result = await worker.run(["publish", meeting.dir.path, "--personal"])
        busy = false
        busyLabel = nil
        larkSaveError = result.exitCode == 0 ? nil : LarkErrorText.friendly(result.stderrTail)
        larkFolder = LarkFolderInfo.load(from: stateDir)
        loadedFingerprint = nil
        refresh()
        await loadSelected()
    }

    public var edition: Edition { AppDefaults.edition }

    /// What the "Simpan ke Lark Docs" card shows for the selected meeting.
    public var larkSaveStatus: LarkSaveStatus {
        let installed = setup?.items.first { $0.id == "lark-cli" }?.isOK ?? true
        return LarkSaveStatus.resolve(larkCLIInstalled: installed,
                                      connection: connections?.items.first { $0.id == "lark" }, publish: publish)
    }

    public func connectLark() {
        if let lark = connections?.items.first(where: { $0.id == "lark" }) { connect(lark) } else { showSettings(.connections) }
    }

    public func openLarkFolder() {
        let link = publish?.folder?.url ?? larkFolder?.url
        guard let link, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Append (not-yet-written) notes to the team's running doc, e.g. after the PIC created today's block.
    public func writeRoutine() async {
        guard let meeting = selected else { return }
        await runWorker(L("Menulis ke doc \(summary?.routine?.rule ?? L("rutin"))…"), ["routine-write", meeting.dir.path],
                        failure: L("Menulis ke doc rutin gagal"))
    }

    public func updateRoutineItem(section: Int, item: Int, _ change: @escaping (inout RoutineItem) -> Void) {
        guard let dir = selected?.dir, !busy else { return }
        do {
            summary = try SummaryStore.updateRoutine(in: dir) { sections in
                guard sections.indices.contains(section), sections[section].items.indices.contains(item) else { return }
                change(&sections[section].items[item])
            }
        } catch {
            alert = L("Gagal menyimpan catatan doc rutin: \(error.localizedDescription)")
        }
    }

    public func openRoutineDoc() {
        guard let link = publish?.routine?.doc_url ?? summary?.routine?.docURL, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    public func openDoc() {
        guard let link = publish?.doc_url, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    private func runWorker(_ label: String, _ arguments: [String], failure: String) async {
        guard selected != nil, !busy else { return }
        busy = true
        busyLabel = label
        renderTask?.cancel()
        let result = await worker.run(arguments)
        busy = false
        busyLabel = nil
        if result.isBusy {
            alert = L("Worker sedang sibuk memproses meeting lain. Coba lagi sebentar.")
        } else if result.exitCode != 0 {
            alert = L("\(failure):\n\(LarkErrorText.friendly(result.stderrTail))")
        }
        loadedFingerprint = nil
        refresh()
        await loadSelected()  // the worker may have rewritten annotations/summary/published
    }

    // MARK: - All action items

    public func openActionItems() {
        selectedID = nil
        showSchedule = false
        showAttention = false
        showActionItems = true
        loadBoard()
    }

    // MARK: - Beranda and Perlu perhatian

    public enum Section: Equatable, Sendable { case home, attention, schedule, actions, meeting }

    public var section: Section {
        if selectedID != nil { return .meeting }
        if showActionItems { return .actions }
        if showAttention { return .attention }
        if showSchedule { return .schedule }
        return .home
    }

    public func openHome() {
        selectedID = nil
        showActionItems = false
        showSchedule = false
        showAttention = false
        loadBoard()
        Task { await refreshAgenda() }
    }

    public func openAttention() {
        selectedID = nil
        showActionItems = false
        showSchedule = false
        showAttention = true
        loadBoard()
    }

    /// Open action items by level, for "Perlu perhatian".
    public var attention: [AttentionLevel: [BoardItem]] { Attention.grouped(boardItems) }
    public var attentionCount: Int { attention.values.reduce(0) { $0 + $1.count } }

    // MARK: - Schedule (week strip + compressed day timeline)

    public func openSchedule() {
        selectedID = nil
        showActionItems = false
        showAttention = false
        showSchedule = true
        loadBoard()
        Task { await refreshAgenda() }
        loadDay()
    }

    /// Open a meeting and play from `seconds` once its audio is loaded.
    public func openMeeting(_ id: String, at seconds: Double) {
        pendingSeek = seconds
        openMeeting(id)
    }

    public func weekDays() -> [Date] {
        let cal = Calendar.current
        let weekday = (cal.component(.weekday, from: scheduleDay) + 5) % 7   // Monday = 0
        let monday = cal.date(byAdding: .day, value: -weekday, to: scheduleDay)!
        return (0..<7).map { cal.date(byAdding: .day, value: $0, to: monday)! }
    }

    public func showDay(_ day: Date) {
        let weekBefore = weekDays().first
        scheduleDay = Calendar.current.startOfDay(for: day)
        loadDay()
        if weekDays().first != weekBefore { agendaFetchedAt = nil; Task { await refreshAgenda() } }
    }

    public func scheduleItems(on day: Date, now: Date = Date()) -> [ScheduleItem] {
        Schedule.items(day: day, agenda: agenda, meetings: meetings, recordingSince: recording?.startedAt, now: now)
    }

    /// Calendar for the visible week, at most every 10 minutes (syncs Apple Calendar via EventKit, then asks worker).
    public func refreshAgenda(force: Bool = false) async {
        agenda = Agenda.load(from: stateDir)
        if !force, let at = agendaFetchedAt, Date().timeIntervalSince(at) < 600 { return }
        agendaFetchedAt = Date()
        let cal = Calendar.current
        let weekStart = weekDays()[0]
        if let from = cal.date(byAdding: .day, value: -7, to: weekStart),
           let to = cal.date(byAdding: .day, value: 14, to: weekStart) {
            AppleCalendar.sync(to: stateDir, from: from, to: to)
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        _ = await worker.run(["agenda", "--start", f.string(from: weekStart), "--days", "7"])
        agenda = Agenda.load(from: stateDir)
    }

    /// Lanes and summaries for the recordings on the visible day.
    public func loadDay() {
        let ids = Set(scheduleItems(on: scheduleDay).compactMap(\.meetingID))
        let dirs = meetings.filter { ids.contains($0.id) }.map { ($0.id, $0.dir) }
        Task {
            let loaded = await Task.detached(priority: .utility) { () -> [(String, [SpeakerLane], SummaryDoc?)] in
                dirs.map { id, dir in
                    let lines = (try? TranscriptDoc.load(from: dir)).map {
                        ((try? AnnotationStore.load(from: dir)) ?? Annotations()).displayLines($0)
                    } ?? []
                    return (id, SpeakerLanes.build(lines), SummaryStore.load(from: dir))
                }
            }.value
            dayLanes = Dictionary(uniqueKeysWithValues: loaded.map { ($0.0, $0.1) })
            daySummaries = Dictionary(uniqueKeysWithValues: loaded.compactMap { e in e.2.map { (e.0, $0) } })
        }
    }

    public func loadBoard() {
        boardItems = ActionItemBoard.sorted(ActionItemBoard.collect(meetings))
    }

    public var openActionItemCount: Int { boardItems.filter { !$0.item.done }.count }

    public func setDone(_ done: Bool, for entry: BoardItem) {
        do {
            let updated = try SummaryStore.updateItems(in: entry.meetingDir) { items in
                if let i = items.firstIndex(where: { $0.id == entry.item.id }) { items[i].done = done }
            }
            if selected?.dir == entry.meetingDir { summary = updated }
            loadBoard()
        } catch {
            alert = L("Gagal menyimpan: \(error.localizedDescription)")
        }
    }

    public func openMeeting(_ id: String) {
        showActionItems = false
        selectedID = id
    }

    // MARK: - Export

    /// Markdown / Word through the worker; PDF is the worker's HTML laid out on A4 pages here.
    public func exportMeeting(format: String, includeTranscript: Bool) {
        guard let meeting = selected else { return }
        let ext = ["md": "md", "docx": "docx", "pdf": "pdf"][format] ?? format
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.fileName(meeting.title, date: meeting.startedAt) + "." + ext
        panel.canCreateDirectories = true
        panel.message = includeTranscript ? L("Ringkasan, action item, dan transkrip") : L("Ringkasan dan action item")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let args = ["export", meeting.dir.path, "--format", format == "pdf" ? "html" : format,
                        "--out", format == "pdf" ? Self.tempHTML.path : url.path] + (includeTranscript ? [] : ["--no-transcript"])
            let result = await worker.run(args)
            guard result.exitCode == 0 else { alert = L("Ekspor gagal: \(result.stderrTail)"); return }
            if format == "pdf" {
                do { try PDFExport.write(html: Self.tempHTML, to: url) } catch {
                    alert = L("PDF gagal dibuat: \(error.localizedDescription)")
                    return
                }
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// The summary and action items as Markdown on the clipboard (for chat, email, Notion…).
    public func copySummaryMarkdown() {
        guard let meeting = selected else { return }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetrecorder-copy.md")
        Task {
            let result = await worker.run(["export", meeting.dir.path, "--format", "md", "--out", out.path, "--no-transcript"])
            guard result.exitCode == 0, let text = try? String(contentsOf: out, encoding: .utf8) else {
                alert = L("Gagal menyalin: \(result.stderrTail)")
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copiedNotice = L("Ringkasan tersalin")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copiedNotice = nil
        }
    }

    @Published public private(set) var copiedNotice: String?

    private static var tempHTML: URL { FileManager.default.temporaryDirectory.appendingPathComponent("meetrecorder-export.html") }

    static func fileName(_ title: String, date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let clean = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: "-")
        return "\(f.string(from: date)) \(clean)".trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Import (audio/video recorded elsewhere)

    public static let importTypes: [UTType] = [.audio, .movie, .mpeg4Movie, .quickTimeMovie, .mp3, .wav, .mpeg4Audio, .aiff]

    /// File picker with a Tim/Privat choice, then `importFiles`.
    public func chooseFilesToImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.importTypes
        panel.allowsMultipleSelection = true
        panel.prompt = L("Impor")
        panel.message = L("Pilih rekaman audio atau video (Zoom, Voice Memos, rekaman HP, …). File aslinya tidak diubah.")
        let visibility = NSPopUpButton(frame: .zero, pullsDown: false)
        visibility.addItems(withTitles: [L("Tim"), L("Privat")])
        let label = NSTextField(labelWithString: L("Visibilitas:"))
        let row = NSStackView(views: [label, visibility])
        row.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        panel.accessoryView = row
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let choice = visibility.indexOfSelectedItem == 1 ? "privat" : "tim"
        Task { await importFiles(panel.urls, visibility: choice) }
    }

    /// Each file becomes a session; the worker then transcribes it like a recording (and summarises it).
    public func importFiles(_ urls: [URL], visibility: String = "tim") async {
        guard importing == nil else { return }
        var failed: [String] = []
        for (n, url) in urls.enumerated() {
            importing = urls.count > 1 ? L("Mengimpor \(n + 1) dari \(urls.count)…") : L("Mengimpor \(url.lastPathComponent)…")
            let result = await worker.run(["import", url.path, "--visibility", visibility])
            if result.exitCode != 0 { failed.append("\(url.lastPathComponent): \(result.stderrTail)") }
            refresh()
        }
        if !failed.isEmpty { alert = L("Gagal mengimpor:\n") + failed.joined(separator: "\n") }
        guard failed.count < urls.count else { importing = nil; return }
        importing = L("Membuat transkrip…")
        _ = await worker.run(["run-once"])   // the background worker would pick it up within a minute anyway
        importing = nil
        refresh()
    }

    public func revealInFinder() {
        guard let dir = selected?.dir else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: - Connections (Claude / Lark / Google)

    /// Lark is signed out (unknown or never checked = assume usable, the worker will say if not).
    public var larkNeedsLogin: Bool {
        connections?.items.first { $0.id == "lark" }?.state == .needsLogin
    }

    public func showSettings(_ tab: SettingsTab) {
        settingsTab = tab
        openSettings()
    }

    public func loadConnections() {
        connections = Connections.load(from: stateDir)
        larkFolder = LarkFolderInfo.load(from: stateDir)
    }

    /// Runs `meetworker connections` (real calls, a few seconds). Does not lock the rest of the window.
    public func checkConnections() async {
        guard !checkingConnections else { return }
        if !AppDefaults.uvInstalled && worker is UVWorkerRunner {
            connectionsError = L("Selesaikan dulu langkah uv di Pengaturan › Persiapan, lalu tekan Cek ulang.")
            return
        }
        checkingConnections = true
        let result = await worker.run(["connections"])
        checkingConnections = false
        loadConnections()
        connectionsError = result.exitCode == 0 ? nil : L("Pengecekan gagal (kode \(result.exitCode)): \(result.stderrTail)")
    }

    public func checkConnectionsIfStale() {
        let stale = connections?.checkedDate.map { Date().timeIntervalSince($0) > 300 } ?? true
        if stale { Task { await checkConnections() } }
    }

    /// Opens Terminal on the login command; the app re-checks when the user comes back.
    public func connect(_ connection: Connection) {
        do {
            NSWorkspace.shared.open(try LoginScript.write(for: connection, in: stateDir))
            loginStartedAt = Date()
        } catch {
            alert = L("Gagal membuka Terminal untuk login \(connection.name): \(error.localizedDescription)")
        }
    }

    public func appDidBecomeActive() {
        refreshPermissions()
        if let started = setupTerminalStartedAt, Date().timeIntervalSince(started) < 1800 {
            setupTerminalStartedAt = nil
            Task { await refreshSetup() }
        }
        guard let started = loginStartedAt, Date().timeIntervalSince(started) < 900 else { return }
        loginStartedAt = nil
        Task { await checkConnections() }
    }

    // MARK: - Setup (tools, models, background worker, profile)

    /// The sidebar dot: something needs doing in Settings, and which tab to open for it.
    public var settingsAttentionTab: SettingsTab? {
        if setup.map({ !$0.ready }) ?? false || !detectConfirmed { return .setup }
        if connections?.needsAttention == true { return .connections }
        return nil
    }

    public var settingsAttentionSummary: String? {
        let blocking = (setup?.blocking.map(\.name) ?? []) + (detectConfirmed ? [] : [L("Aplikasi meeting")])
        if !blocking.isEmpty { return L("Persiapan belum selesai: ") + blocking.joined(separator: ", ") }
        return connections?.attentionSummary
    }

    public func loadSetup() {
        setup = SetupReport.load(from: stateDir)
        modelProgress = ModelProgress.load(from: stateDir)
    }

    public func refreshSetup() async {
        guard !checkingSetup else { return }
        if !AppDefaults.uvInstalled && worker is UVWorkerRunner {
            setup = SetupReport.uvMissing(brew: AppDefaults.brewBinary)
            setupError = nil
            return
        }
        checkingSetup = true
        let result = await worker.run(["setup-status"])
        checkingSetup = false
        loadSetup()
        setupError = result.exitCode == 0 ? nil : L("Pengecekan gagal (kode \(result.exitCode)): \(result.stderrTail)")
    }

    public func runSetupAction(_ item: SetupItem) {
        guard let action = item.action, setupBusy == nil else { return }
        switch action.kind {
        case .terminal:
            guard let command = action.command else { return }
            do {
                NSWorkspace.shared.open(try TerminalScript.write(id: "setup-\(item.id)", title: L("Memasang \(item.name)"),
                                                                 command: command, in: stateDir))
                setupTerminalStartedAt = Date()
            } catch {
                alert = L("Gagal membuka Terminal untuk \(item.name): \(error.localizedDescription)")
            }
        case .worker:
            guard let args = action.workerArgs else { return }
            Task { await runSetupWorker(item, args) }
        case .profile:
            break   // the row has its own text field
        }
    }

    private func runSetupWorker(_ item: SetupItem, _ args: [String]) async {
        setupBusy = item.id
        setupError = nil
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.modelProgress = ModelProgress.load(from: self?.stateDir ?? AppDefaults.stateDir) }
        }
        let result = await worker.run(args)
        progressTimer?.invalidate()
        progressTimer = nil
        setupBusy = nil
        if result.exitCode != 0 { setupError = L("\(item.name) gagal (kode \(result.exitCode)): \(result.stderrTail)") }
        await refreshSetup()
    }

    public func saveUserName(_ name: String) async {
        let result = await worker.run(["settings-set", "--user-name", name])
        if result.exitCode != 0 { setupError = L("Nama tidak tersimpan: \(result.stderrTail)") }
        await refreshSetup()
    }

    // MARK: - macOS permissions

    public enum PermissionState: Sendable { case unknown, granted, denied, notDetermined }

    public func refreshPermissions() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micPermission = .granted
        case .denied, .restricted: micPermission = .denied
        case .notDetermined: micPermission = .notDetermined
        @unknown default: micPermission = .unknown
        }
        calendarPermission = switch AppleCalendar.access {
        case .granted: .granted
        case .denied: .denied
        case .notDetermined: .notDetermined
        case .unknown: .unknown
        }
        guard Bundle.main.bundleIdentifier != nil else { return }   // UNUserNotificationCenter needs an app bundle
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state: PermissionState = switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: .granted
            case .denied: .denied
            case .notDetermined: .notDetermined
            @unknown default: .unknown
            }
            Task { @MainActor [weak self] in self?.notificationPermission = state }
        }
    }

    public func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            Task { @MainActor [weak self] in self?.refreshPermissions() }
        }
    }

    public func requestCalendar() {
        Task {
            _ = await AppleCalendar.requestAccess()
            refreshPermissions()
            if calendarPermission == .granted {
                await refreshAgenda(force: true)
            }
        }
    }

    public func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(url) }
    }

    // MARK: - Meeting apps to detect

    /// Ticked apps differ from what the running app was started with (the detector reads them at launch).
    public var detectionNeedsRestart: Bool { Set(detectApps) != Set(AppDefaults.detectApps) }

    // MARK: - Summary engine (Claude CLI / Codex CLI / own Anthropic API key)

    /// Snapshots only: show another engine without saving it.
    public func previewSummaryEngine(_ engine: String) { summaryEngine = engine }

    public func setSummaryEngine(_ engine: String) async {
        guard engine != summaryEngine else { return }
        let previous = summaryEngine
        summaryEngine = engine
        let result = await worker.run(["settings-set", "--summary-engine", engine])
        if result.exitCode != 0 {
            summaryEngine = previous
            alert = L("Mesin ringkasan tidak tersimpan: \(result.stderrTail)")
            return
        }
        await checkConnections()
    }

    public func setRedact(_ on: Bool) async {
        let previous = redact
        redact = on
        let result = await worker.run(["settings-set", "--redact", on ? "on" : "off"])
        if result.exitCode != 0 { redact = previous; alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)") }
    }

    /// Full edition only: the background worker saves each new meeting to a private Lark doc (no group, no Hermes).
    public func setAutoSaveLark(_ on: Bool) async {
        let previous = autoSaveLark
        autoSaveLark = on
        let result = await worker.run(["settings-set", "--auto-save-lark", on ? "on" : "off"])
        if result.exitCode != 0 { autoSaveLark = previous; alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)") }
    }

    /// The background worker has no window to ask: it reads the chosen UI language from settings.json.
    public func saveUILanguage(_ language: AppLanguage) async {
        _ = await worker.run(["settings-set", "--ui-language", language.rawValue])
    }

    public func setSummaryLanguage(_ language: String) async {
        guard language != summaryLanguage else { return }
        let previous = summaryLanguage
        summaryLanguage = language
        let result = await worker.run(["settings-set", "--summary-language", language])
        if result.exitCode != 0 { summaryLanguage = previous; alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)") }
    }

    public func setSTTLanguage(_ language: String) async {
        guard language != sttLanguage else { return }
        let previous = sttLanguage
        sttLanguage = language
        let result = await worker.run(["settings-set", "--stt-language", language])
        if result.exitCode != 0 { sttLanguage = previous; alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)") }
    }

    public func setOpenAIConfig(baseURL: String, model: String) async -> Bool {
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanURL.isEmpty, !cleanModel.isEmpty else { return false }
        let result = await worker.run(["settings-set", "--openai-base-url", cleanURL, "--openai-model", cleanModel])
        if result.exitCode == 0 {
            openaiBaseURL = cleanURL
            openaiModel = cleanModel
            await checkConnections()
            return true
        }
        alert = L("Pengaturan tidak tersimpan: \(result.stderrTail)")
        return false
    }

    public func saveOpenAIAPIKey(_ key: String) async -> Bool {
        let result = await worker.run(["openai-key-set"], input: key.trimmingCharacters(in: .whitespacesAndNewlines))
        if result.exitCode != 0 {
            alert = L("API key tidak tersimpan: \(result.stderrTail)")
            return false
        }
        await checkConnections()
        return true
    }

    public func deleteOpenAIAPIKey() async {
        _ = await worker.run(["openai-key-delete"])
        await checkConnections()
    }

    public var secretWordsURL: URL { stateDir.appendingPathComponent("secret-words.txt") }

    public func setAPIModel(_ model: String) async {
        guard model != apiModel else { return }
        let result = await worker.run(["settings-set", "--api-model", model])
        if result.exitCode == 0 { apiModel = model; await checkConnections() } else {
            alert = L("Model tidak tersimpan: \(result.stderrTail)")
        }
    }

    /// The key goes to the worker on stdin and from there into the Keychain; it is never kept in the app.
    public func saveAPIKey(_ key: String) async -> Bool {
        let result = await worker.run(["api-key-set"], input: key.trimmingCharacters(in: .whitespacesAndNewlines))
        if result.exitCode != 0 {
            alert = L("API key tidak tersimpan: \(result.stderrTail)")
            return false
        }
        await checkConnections()
        return true
    }

    public func deleteAPIKey() async {
        _ = await worker.run(["api-key-delete"])
        await checkConnections()
    }

    public func setDetect(_ id: String, _ on: Bool) async {
        var apps = detectApps.filter { $0 != id }
        if on { apps.append(id) }
        let catalog = MeetingAppCatalog.all.map(\.id)
        // Catalog apps in catalog order, then apps added by bundle id.
        await saveDetect(catalog.filter { apps.contains($0) } + apps.filter { !catalog.contains($0) })
    }

    /// "Pakai pilihan ini" in the first-run step: keep the suggestion as the user's choice.
    public func confirmDetect() async {
        await saveDetect(detectApps)
    }

    /// Any other app: pick it in /Applications; it is stored by bundle id.
    public func addCustomDetectApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.prompt = L("Tambahkan")
        panel.message = L("Pilih aplikasi yang Anda pakai untuk meeting (browser atau aplikasi video call).")
        guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
        let known = MeetingAppCatalog.app(forBundleID: id)?.id ?? id
        Task { await setDetect(known, true) }
    }

    /// The first time Persiapan is shown, the checked apps (already in use) count as the choice: the user saw them
    /// and can change them any time, so the list does not stay "wajib" until a button is pressed.
    public func acceptShownDetectApps() {
        guard !detectConfirmed, !detectApps.isEmpty else { return }
        Task { await saveDetect(detectApps) }
    }

    private func saveDetect(_ apps: [String]) async {
        detectApps = apps
        let result = await worker.run(["settings-set", "--detect-apps", apps.joined(separator: ",")])
        if result.exitCode != 0 {
            alert = L("Pengaturan deteksi tidak tersimpan: \(result.stderrTail)")
        } else {
            detectConfirmed = true
        }
    }

    /// Start a fresh copy of the app (installed builds only) and quit this one.
    public func relaunch() {
        let path = Bundle.main.bundlePath
        guard path.hasSuffix(".app"), recording == nil else {
            alert = recording == nil ? L("Buka ulang manual: keluar dari MeetRecorder lalu buka lagi.") : L("Sedang merekam — selesaikan rekaman dulu.")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", path]
        try? process.run()
        NSApp.terminate(nil)
    }

    // MARK: - Recurring-meeting doc rules (one rule per recurring meeting)

    public func loadRoutineRules() {
        routineRules = RoutineRules.load(from: stateDir)
    }

    /// Ask the worker which wiki space and folder a pasted doc link belongs to.
    public func resolveRoutineLink(_ url: String) async {
        routineBusy = true
        routineResolve = nil
        let result = await worker.run(["routine-resolve", "--url", url])
        routineBusy = false
        routineResolve = result.exitCode == 0 ? RoutineResolve.load(from: stateDir)
            : RoutineResolve(ok: false, error: result.stderrTail)
    }

    public func saveRoutineRule(name: String, matchTitle: String, titleFormat: String, dateFormat: String, linkCategory: String) async {
        guard let resolved = routineResolve, resolved.ok, let space = resolved.spaceID else { return }
        routineBusy = true
        let args = ["routine-setup", "--name", name, "--match-title", matchTitle, "--wiki-space-id", space,
                    "--wiki-parent-node", resolved.parentNode ?? "", "--doc-title-format", titleFormat,
                    "--date-format", dateFormat, "--link-category", linkCategory]
        let result = await worker.run(args)
        routineBusy = false
        if result.exitCode != 0 { alert = L("Aturan tidak tersimpan: \(result.stderrTail)") } else { routineResolve = nil }
        loadRoutineRules()
    }

    public func removeRoutineRule(_ name: String) async {
        _ = await worker.run(["routine-remove", "--name", name])
        loadRoutineRules()
    }

    // MARK: - Meeting banner

    /// Title of the calendar event happening now (for the "Meeting terdeteksi" prompt); nil when unknown.
    public func currentMeetingTitle(app: String) async -> String? {
        let result = await worker.run(["now-meeting", "--app", app])
        guard result.exitCode == 0,
              let data = try? Data(contentsOf: stateDir.appendingPathComponent("now-meeting.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = object["title"] as? String, !title.isEmpty else { return nil }
        return title
    }
}
