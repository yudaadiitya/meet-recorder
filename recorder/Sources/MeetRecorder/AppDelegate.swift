import AppKit
@preconcurrency import AudioCapture
import LibraryUI
import RecorderCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var library: LibraryModel!
    private var libraryWindow: LibraryWindowController!
    private var timer: Timer?
    private var detector: MeetingDetector!
    private var endWatcher: RecordingEndWatcher!
    private var watchedSession: String?
    private var capture: DualTrackCapture!
    /// Latest recording problem (silent track, reconnect), shown in the menu while recording.
    private var captureWarning: String?
    private let captions = LiveCaptionsController()
    private var coordinator: RecordingCoordinator!
    private let notifier = ConsentNotifier()

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppearanceMode.saved.apply()   // before any window or the meeting card is shown
        library = LibraryModel(
            roots: { AppDefaults.sessionRoots },
            worker: UVWorkerRunner(uv: AppDefaults.uvBinary, project: AppDefaults.workerProject,
                                   environment: AppDefaults.workerEnvironment),
            vocabularyURL: AppDefaults.vocabularyURL,
            actions: RecordingActions(consent: { [weak self] in self?.answerPending($0) },
                                      stop: { [weak self] in self?.coordinator.stopManual() }))
        libraryWindow = LibraryWindowController(model: library)
        if let index = CommandLine.arguments.firstIndex(of: "--selftest-capture"), CommandLine.arguments.count > index + 2 {
            runCaptureSelfTest(dir: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                               seconds: Double(CommandLine.arguments[index + 2]) ?? 12,
                               onlyAfplay: CommandLine.arguments.contains("--afplay"),
                               followAll: CommandLine.arguments.contains("--follow-all"))
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--selftest-captions"), CommandLine.arguments.count > index + 2 {
            let out = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let test = DualTrackCapture(matcher: BundleMatcher(bundlePrefixes: [], pathFragments: []), ownPID: getpid(), voiceProcessing: false)
            captions.selfTest(capture: test, sessionDir: out.deletingLastPathComponent().appendingPathComponent("captions-session"),
                              seconds: Double(CommandLine.arguments[index + 2]) ?? 40, out: out)
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot-captions"), CommandLine.arguments.count > index + 1 {
            do { try LiveCaptionsController.snapshot(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])); exit(0) } catch { exit(1) }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot-consent"), CommandLine.arguments.count > index + 1 {
            let rest = Array(CommandLine.arguments[(index + 1)...])
            do {
                try ConsentBanner.snapshot(appName: rest.count > 1 ? rest[1] : "Arc", title: rest.count > 2 ? rest[2] : nil,
                                           to: URL(fileURLWithPath: rest[0]))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
                exit(1)
            }
        }
        // `--export-pdf <in.html> <out.pdf>`: the PDF export path, for checking the layout without clicking.
        if let index = CommandLine.arguments.firstIndex(of: "--export-pdf"), CommandLine.arguments.count > index + 2 {
            let args = CommandLine.arguments
            do { try PDFExport.write(html: URL(fileURLWithPath: args[index + 1]), to: URL(fileURLWithPath: args[index + 2])); exit(0) }
            catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
        }
        if let index = CommandLine.arguments.firstIndex(of: "--snapshot") {
            runSnapshot(arguments: Array(CommandLine.arguments[(index + 1)...]))
            return
        }

        let matcher = AppDefaults.matcher
        detector = MeetingDetector(matcher: matcher, ownPID: getpid(), config: AppDefaults.detector)
        endWatcher = RecordingEndWatcher(matcher: AppDefaults.endMatcher, ownPID: getpid(),
                                         stopAfterSeconds: AppDefaults.detector.stopAfterSeconds)
        capture = DualTrackCapture(matcher: matcher, ownPID: getpid(), voiceProcessing: AppDefaults.micVoiceProcessing)
        capture.onError = { [weak self] message in self?.notifier.notifyError(message) }
        capture.onWarning = { [weak self] message in
            guard let self else { return }
            self.captureWarning = message
            self.notifier.notifyError(message)
            self.rebuildMenu()
        }
        capture.onNotice = { [weak self] message in self?.notifier.notifyError(message) }
        capture.onRecovered = { [weak self] in
            self?.captureWarning = nil
            self?.notifier.notifyError(L("Suara terekam lagi."))
            self?.rebuildMenu()
        }
        let store = SessionStore(rootProvider: { AppDefaults.recordingRoot })
        store.recoverOrphans(in: AppDefaults.sessionRoots)
        coordinator = RecordingCoordinator(store: store, capture: capture, prompter: notifier)
        // Single onChange closure fans out to the menu and the library window.
        coordinator.onChange = { [weak self] in
            self?.rebuildMenu()
            self?.syncLibraryRecordingState()
        }
        notifier.onAnswer = { [weak self] answer, sessionID in self?.coordinator.handleConsent(answer, sessionID: sessionID) }
        notifier.setUp()
        captions.model.onClose = { [weak self] in self?.toggleCaptions() }
        notifier.titleLookup = { [weak self] app in await self?.library.currentMeetingTitle(app: app) }
        if CommandLine.arguments.contains("--demo-consent") {   // look at the prompt without starting a meeting
            notifier.askConsent(sessionID: "demo", appLabel: "arc")
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { NSApp.terminate(nil) }
        }
        library.loadConnections()
        Task { await library.checkConnections() }   // so a login problem shows before it breaks a summary or Kirim
        library.loadSetup()
        library.refreshPermissions()
        Task {   // first run (or something went missing): open the setup checklist
            await library.refreshSetup()
            if library.setup?.ready == false || !library.detectConfirmed { library.showSettings(.setup) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.library.appDidBecomeActive() }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rebuildMenu()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard let snapshots = try? CoreAudioProcessList.snapshot() else { return }
        let now = Date().timeIntervalSince1970
        if let event = detector.update(snapshots, now: now) {
            let wasRecording = coordinator.current?.meta.status == .recording
            coordinator.handle(event)
            if event == .meetingEnded && wasRecording && coordinator.current == nil { notifyAutoStop(app: nil) }
        }
        if let session = coordinator.current {
            if watchedSession != session.meta.id { endWatcher.reset(); watchedSession = session.meta.id }
            if let app = endWatcher.update(snapshots, now: now), coordinator.stopBecauseCallEnded() { notifyAutoStop(app: app) }
        } else {
            watchedSession = nil
        }
        capture.refreshTargets(snapshots)
    }

    private func notifyAutoStop(app: String?) {
        let name = app.flatMap { id in MeetingAppCatalog.all.first { $0.id == id }?.name }
        notifier.notifyError(name.map { L("Meeting di \($0) sudah selesai, rekaman dihentikan otomatis dan sedang diproses.") }
                             ?? L("Meeting sudah selesai, rekaman dihentikan otomatis dan sedang diproses."))
    }

    private func rebuildMenu() {
        let session = coordinator.current
        let status: String
        switch session?.meta.status {
        case .awaitingConsent?: status = L("Menunggu persetujuan…")
        case .recording?: status = L("Merekam (\(session?.meta.visibility?.rawValue ?? "?"))")
        default: status = L("Siaga")
        }
        let symbol: String, tint: NSColor?
        switch session?.meta.status {
        case .awaitingConsent?: (symbol, tint) = ("questionmark.circle.fill", .systemOrange)
        case .recording? where captureWarning != nil: (symbol, tint) = ("exclamationmark.triangle.fill", .systemOrange)
        case .recording?: (symbol, tint) = ("record.circle.fill", .systemRed)
        default: (symbol, tint) = ("waveform", nil)
        }
        if let button = statusItem.button, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "MeetRecorder: \(status)") {
            button.image = image
            button.contentTintColor = tint
            button.title = ""
        }

        if session == nil { captureWarning = nil }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        if let captureWarning {
            let warning = NSMenuItem(title: "⚠︎ " + captureWarning, action: nil, keyEquivalent: "")
            warning.toolTip = captureWarning
            menu.addItem(warning)
        }
        menu.addItem(.separator())
        menu.addItem(item(L("Buka MeetRecorder…"), #selector(openLibrary)))
        menu.addItem(.separator())
        if session == nil {
            menu.addItem(item(L("Rekam sekarang (tim)"), #selector(startTeam)))
            menu.addItem(item(L("Rekam sekarang (privat)"), #selector(startPrivate)))
        } else if session?.meta.status == .awaitingConsent {
            // Fallback when the notification was suppressed (e.g. notifications not allowed).
            menu.addItem(item(L("Rekam (tim)"), #selector(consentTeam)))
            menu.addItem(item(L("Rekam (privat)"), #selector(consentPrivate)))
            menu.addItem(item(L("Tidak"), #selector(consentSkip)))
        } else {
            let live = item(captions.isRunning ? L("Tutup teks live") : L("Teks live (dan terjemahan)"), #selector(toggleCaptions))
            live.state = captions.isRunning ? .on : .off
            menu.addItem(live)
            menu.addItem(item(L("Hentikan rekaman"), #selector(stopRecording)))
        }
        menu.addItem(item(L("Impor rekaman…"), #selector(importRecording)))
        menu.addItem(item(L("Buka folder rekaman"), #selector(openFolder)))
        menu.addItem(.separator())
        menu.addItem(item(L("Keluar"), #selector(quit)))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func openLibrary() { libraryWindow.show() }

    @objc private func importRecording() {
        libraryWindow.show()
        library.chooseFilesToImport()
    }

    private func syncLibraryRecordingState() {
        guard let meta = coordinator.current?.meta else {
            library.recording = nil
            if captions.isRunning { captions.stop(capture: capture) }   // the recording ended
            return
        }
        let phase: RecordingState.Phase = meta.status == .awaitingConsent ? .awaitingConsent : .recording
        library.recording = RecordingState(phase: phase, app: meta.app, visibility: meta.visibility, startedAt: meta.startedAt)
        library.refresh()
    }

    /// `MeetRecorder --selftest-capture <dir> <seconds>`: record with the app's own permissions, simulate a device
    /// change halfway, write a log next to the files, quit.
    private func runCaptureSelfTest(dir: URL, seconds: Double, onlyAfplay: Bool, followAll: Bool) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var log: [String] = []
        let matcher = onlyAfplay ? BundleMatcher(bundlePrefixes: [], pathFragments: ["/afplay"])
            : followAll ? BundleMatcher(bundlePrefixes: [], pathFragments: []) : AppDefaults.matcher
        let test = DualTrackCapture(matcher: matcher, ownPID: getpid(), voiceProcessing: false)
        test.onWarning = { log.append("WARNING \($0)") }
        test.onNotice = { log.append("NOTICE \($0)") }
        test.onRecovered = { log.append("RECOVERED") }
        do { try test.start(sessionDir: dir) } catch { log.append("START FAILED \(error)") }
        let follow = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            if let snapshots = try? CoreAudioProcessList.snapshot() { test.refreshTargets(snapshots) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds / 2) { test.simulateDeviceChange() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            follow.invalidate()
            test.stop()
            try? (log.joined(separator: "\n") + "\nDONE\n").write(to: dir.appendingPathComponent("selftest.log"), atomically: true, encoding: .utf8)
            exit(0)
        }
    }

    /// `MeetRecorder --snapshot <out.png> [session-id | none] [--roots <dir>] [--tab summary] [--height <px>]
    /// [--state <dir>] [--view settings] [--settings-tab setup|detection|routines|vocabulary]`: render the library (or settings) window offscreen and exit.
    private func runSnapshot(arguments: [String]) {
        var args = arguments
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            let value = args[i + 1]
            args.removeSubrange(i...(i + 1))
            return value
        }
        if let roots = option("--roots") { library.overrideRoots([URL(fileURLWithPath: roots)]) }
        if let state = option("--state") { library.stateDir = URL(fileURLWithPath: state) }
        library.loadConnections()
        if let engine = option("--summary-engine") { library.previewSummaryEngine(engine) }
        // Snapshot only, not saved: render in this appearance.
        if let look = option("--appearance") { NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua) }
        library.reloadTemplatesFromDisk()
        let view = option("--view")
        let settingsView = view == "settings"
        let settingsTab: SettingsTab = switch option("--settings-tab") {
        case "setup": .setup
        case "detection": .detection
        case "routines": .routines
        case "vocabulary": .vocabulary
        case "templates": .templates
        case "appearance": .appearance
        default: .connections
        }
        library.showSummary = option("--tab") == "summary"
        let height = option("--height").flatMap(Double.init) ?? 720
        let width = option("--width").flatMap(Double.init) ?? 1180
        let section = ["home", "attention", "schedule", "actions"].contains(view ?? "")
        let previewAsk = args.contains("--preview-ask"), previewDraft = args.contains("--preview-draft")
        let previewBusy = args.contains("--preview-busy")
        args.removeAll { ["--preview-ask", "--preview-draft", "--preview-busy"].contains($0) }
        guard let out = args.first else { exit(2) }
        if settingsView {
            do {
                try LibrarySnapshot.writeSettings(model: library, tab: settingsTab, size: CGSize(width: 640, height: height == 720 ? 600 : height), to: URL(fileURLWithPath: out))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
                exit(1)
            }
        }
        library.refresh()
        let requested = args.dropFirst().first
        library.selectedID = (section || requested == "none") ? nil : (requested ?? LibraryGrouping.preferredSelection(library.meetings))
        switch view {
        case "actions": library.openActionItems()
        case "attention": library.openAttention()
        case "schedule": library.openSchedule()
        case "home": library.openHome()
        default: break
        }
        if previewAsk { library.previewAnswer() }
        if previewDraft { library.previewDraft(busy: previewBusy) }
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        if args.contains("--lark-card") {
            do { try LibrarySnapshot.writeLarkCard(model: library, to: URL(fileURLWithPath: out)); exit(0) } catch { exit(1) }
        }
        do {
            try LibrarySnapshot.write(model: library, size: CGSize(width: width, height: height), to: URL(fileURLWithPath: out))
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("snapshot failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @objc private func toggleCaptions() {
        if captions.isRunning {
            captions.stop(capture: capture)
        } else if coordinator.current?.meta.status == .recording {
            captions.start(capture: capture)
        }
        rebuildMenu()
    }

    @objc private func startTeam() { coordinator.startManual(visibility: .tim) }
    @objc private func startPrivate() { coordinator.startManual(visibility: .privat) }
    @objc private func stopRecording() { coordinator.stopManual() }
    @objc private func consentTeam() { answerPending(.team) }
    @objc private func consentPrivate() { answerPending(.privat) }
    @objc private func consentSkip() { answerPending(.skip) }

    private func answerPending(_ answer: ConsentAnswer) {
        guard let id = coordinator.current?.meta.id else { return }
        coordinator.handleConsent(answer, sessionID: id)
    }
    @objc private func openFolder() {
        try? FileManager.default.createDirectory(at: AppDefaults.recordingRoot, withIntermediateDirectories: true)
        NSWorkspace.shared.open(AppDefaults.recordingRoot)
    }
    @objc private func quit() {
        coordinator.stopManual()
        NSApp.terminate(nil)
    }
}
