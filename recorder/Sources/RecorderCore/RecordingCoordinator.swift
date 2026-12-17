import Foundation

public protocol CaptureControl: AnyObject {
    func start(sessionDir: URL) throws
    func refreshTargets(_ snapshots: [AudioProcessSnapshot])
    func stop()
}

public protocol ConsentPrompter: AnyObject {
    func askConsent(sessionID: String, appLabel: String)
    func clear(sessionID: String)
    func notifyError(_ message: String)
}

public enum ConsentAnswer: Sendable { case team, privat, skip }

/// Glue between detector events, consent answers, capture and the session folder.
/// Rule: audio is buffered from detection; it is kept only if the user consents before the meeting ends.
public final class RecordingCoordinator {
    private let store: SessionStore
    private let capture: CaptureControl
    private let prompter: ConsentPrompter
    private let clock: () -> Date
    public private(set) var current: (dir: URL, meta: SessionMeta)?
    /// Apps whose ongoing meeting the user skipped or stopped; ignored until all meetings end.
    private var ignoredApps: Set<String> = []
    public var onChange: (() -> Void)?

    public init(store: SessionStore, capture: CaptureControl, prompter: ConsentPrompter, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.capture = capture
        self.prompter = prompter
        self.clock = clock
    }

    public func handle(_ event: DetectorEvent) {
        switch event {
        case .meetingStarted(let bundleID):
            let app = BundleMatcher.appLabel(for: bundleID)
            guard current == nil, !ignoredApps.contains(app) else { return }
            begin(app: app, visibility: nil)
        case .meetingEnded:
            ignoredApps.removeAll()
            finish()
        }
    }

    public func handleConsent(_ answer: ConsentAnswer, sessionID: String) {
        guard var session = current, session.meta.id == sessionID, session.meta.status == .awaitingConsent else { return }
        switch answer {
        case .team, .privat:
            session.meta.visibility = answer == .team ? .tim : .privat
            session.meta.status = .recording
            persist(session.meta, session.dir)
            current = session
        case .skip:
            capture.stop()
            try? store.discard(session.dir)
            current = nil
            ignoredApps.insert(session.meta.app)
        }
        onChange?()
    }

    public func startManual(visibility: Visibility) {
        guard current == nil else { return }
        begin(app: "manual", visibility: visibility)
    }

    public func stopManual() {
        guard let app = current?.meta.app else { return }
        finish()
        ignoredApps.insert(app)
    }

    /// The call is over (RecordingEndWatcher): stop like a meeting end. Returns whether a recording was kept.
    @discardableResult
    public func stopBecauseCallEnded() -> Bool {
        guard current?.meta.status == .recording else { return false }
        finish()
        return true
    }

    private func begin(app: String, visibility: Visibility?) {
        do {
            var (dir, meta) = try store.create(app: app, startedAt: clock())
            if let visibility {
                meta.visibility = visibility
                meta.status = .recording
                try store.write(meta, to: dir)
            }
            do {
                try capture.start(sessionDir: dir)
            } catch {
                try? store.discard(dir)
                prompter.notifyError(L("Gagal mulai merekam: \(String(describing: error))"))
                return
            }
            current = (dir, meta)
            if visibility == nil { prompter.askConsent(sessionID: meta.id, appLabel: app) }
        } catch {
            prompter.notifyError(L("Gagal membuat folder sesi: \(String(describing: error))"))
        }
        onChange?()
    }

    private func finish() {
        guard var session = current else { return }
        capture.stop()
        prompter.clear(sessionID: session.meta.id)
        if session.meta.status == .recording {
            session.meta.status = .recorded
            session.meta.endedAt = clock()
            persist(session.meta, session.dir)
        } else {
            try? store.discard(session.dir)
        }
        current = nil
        onChange?()
    }

    private func persist(_ meta: SessionMeta, _ dir: URL) {
        do { try store.write(meta, to: dir) } catch { prompter.notifyError(L("Gagal menulis meta.json: \(String(describing: error))")) }
    }
}
