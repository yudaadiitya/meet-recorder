import AppKit
@preconcurrency import AudioCapture
import RecorderCore
import SwiftUI
import Translation

/// One line in the caption window, with its translations by target language code.
struct CaptionLine: Identifiable, Equatable {
    let id: UUID
    let speaker: String
    let text: String
    var translations: [String: String] = [:]
}

/// Translation targets offered in the window ("" = no translation).
enum CaptionLanguage {
    static let all: [(code: String, name: String)] = [
        ("", L("Tanpa terjemahan")), ("en", "English"), ("id", "Indonesia"), ("zh-Hans", "中文"), ("ja", "日本語"),
        ("ko", "한국어"), ("es", "Español"), ("fr", "Français"), ("de", "Deutsch"), ("ar", "العربية"),
        ("th", "ไทย"), ("vi", "Tiếng Việt"), ("ms", "Melayu"),
    ]
}

@MainActor
final class LiveCaptionsModel: ObservableObject {
    @Published var lines: [CaptionLine] = []
    @Published var state: LiveTranscriber.State = .starting
    @Published var target: String {
        didSet {
            UserDefaults.standard.set(target, forKey: "captions.target")
            configuration = Self.configuration(for: target)
        }
    }
    @Published var configuration: TranslationSession.Configuration?
    @Published var translationError: String?
    private(set) var translationRuns = 0
    var onClose: (() -> Void)?

    init() {
        let saved = UserDefaults.standard.string(forKey: "captions.target") ?? "en"
        target = saved
        configuration = Self.configuration(for: saved)
    }

    /// Meetings are mostly Indonesian, so that is the source (macOS needs to know which language pack to use);
    /// for an Indonesian target the source is English.
    static func configuration(for code: String) -> TranslationSession.Configuration? {
        guard !code.isEmpty else { return nil }
        let source = Locale.Language(identifier: code == "id" ? "en" : "id")
        return TranslationSession.Configuration(source: source, target: Locale.Language(identifier: code))
    }

    func append(_ line: LiveTranscriber.Line) {
        if line.speaker == "Peserta" {
            let start = max(0, lines.count - 6)
            lines = lines.enumerated().filter { index, old in
                !(index >= start && old.speaker == "Saya" && LiveText.isEcho(old.text, of: [line.text]))
            }.map(\.element)
        }
        lines.append(CaptionLine(id: line.id, speaker: line.speaker, text: line.text))
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }

    /// Runs inside `.translationTask`: translates lines that don't have the current target yet, as they come in.
    func translateLoop(_ session: TranslationSession) async {
        let code = target
        translationRuns += 1
        translationError = nil
        // Asks macOS to download the language pack if needed (a system prompt); translating works once it's there.
        do { try await session.prepareTranslation() } catch {
            translationError = L("Paket bahasa belum siap — unduh di Pengaturan Sistem › Umum › Bahasa & Wilayah › Bahasa Terjemahan")
        }
        while !Task.isCancelled {
            if let index = lines.lastIndex(where: { $0.translations[code] == nil }) {
                let text = lines[index].text
                let id = lines[index].id
                var result = ""
                do {
                    result = try await session.translate(text).targetText
                    translationError = nil
                } catch {
                    translationError = L("Terjemahan gagal: \(error.localizedDescription)")
                }
                if let at = lines.firstIndex(where: { $0.id == id }) { lines[at].translations[code] = result }
            } else {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
}

struct LiveCaptionsView: View {
    @ObservedObject var model: LiveCaptionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Color.white.opacity(0.1))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.lines.isEmpty { placeholder }
                        ForEach(model.lines) { line in
                            row(line).id(line.id)
                        }
                    }
                    .padding(14)
                }
                .onChange(of: model.lines.last?.id) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .bottom) } }
                }
                .onChange(of: model.lines.last?.translations) { _, _ in
                    if let id = model.lines.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 220)
        .background(Color(white: 0.09).opacity(0.94))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.12)))
        .translationTask(model.configuration) { session in await model.translateLoop(session) }
        .environment(\.colorScheme, .dark)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text("Teks live").font(.system(size: 13, weight: .semibold))
            Text(statusText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            Picker("Terjemahan", selection: $model.target) {
                ForEach(CaptionLanguage.all, id: \.code) { Text($0.name).tag($0.code) }
            }
            .labelsHidden().frame(width: 150)
            Button { model.onClose?() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Tutup teks live")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder private var placeholder: some View {
        Text(model.state == .listening ? L("Mendengarkan… teks muncul beberapa detik setelah diucapkan.")
             : statusText).font(.system(size: 13)).foregroundStyle(.secondary)
    }

    private func row(_ line: CaptionLine) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(line.speaker).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(line.speaker == "Saya" ? Color.green : Color.cyan).frame(width: 52, alignment: .leading)
                Text(line.text).font(.system(size: 15)).foregroundStyle(.white).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.target.isEmpty, let translated = line.translations[model.target], !translated.isEmpty, translated != line.text {
                Text(translated).font(.system(size: 13)).foregroundStyle(.white.opacity(0.65))
                    .padding(.leading, 60).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
    }

    private var statusText: String {
        if let error = model.translationError { return error }
        switch model.state {
        case .starting: return L("Menyiapkan model…")
        case .listening: return L("Mendengarkan")
        case .failed(let message): return message
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .starting: .orange
        case .listening: .red
        case .failed: .gray
        }
    }
}

/// The caption window: floating, movable, on all Spaces, does not steal focus from the meeting.
@MainActor
final class LiveCaptionsController {
    let model = LiveCaptionsModel()
    private var panel: NSPanel?
    private var transcriber: LiveTranscriber?
    var isRunning: Bool { transcriber != nil }

    func start(capture: DualTrackCapture) {
        guard transcriber == nil else { panel?.orderFrontRegardless(); return }
        let settings = AppDefaults.settings
        let models = settings.modelsDir ?? AppDefaults.stateDir.appendingPathComponent("models")
        let transcriber = LiveTranscriber(server: AppDefaults.whisperServerBinary,
                                          model: AppDefaults.edition.whisperModel(in: models),
                                          language: settings.effectiveSTTLanguage(edition: AppDefaults.edition))
        transcriber.onLine = { [weak self] line in self?.model.append(line) }
        transcriber.onState = { [weak self] state in self?.model.state = state }
        model.lines = []
        transcriber.start()
        capture.setLiveSink { speaker, buffer in transcriber.feed(speaker: speaker, buffer) }
        self.transcriber = transcriber
        showPanel()
    }

    func stop(capture: DualTrackCapture?) {
        capture?.setLiveSink(nil)
        transcriber?.stop()
        transcriber = nil
        panel?.orderOut(nil)
    }

    private func showPanel() {
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 260),
                                styleMask: [.borderless, .nonactivatingPanel, .resizable], backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.isMovableByWindowBackground = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: LiveCaptionsView(model: model))
            panel.setFrameAutosaveName("MeetRecorderLiveCaptions")
            if panel.frame.origin == .zero, let screen = NSScreen.main {
                panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 280, y: screen.visibleFrame.minY + 60))
            }
            self.panel = panel
        }
        panel?.orderFrontRegardless()
    }

    /// `--selftest-captions <out.json> <seconds>`: real capture + live captions; macOS speaks Indonesian sentences.
    func selfTest(capture: DualTrackCapture, sessionDir: URL, seconds: Double, out: URL) {
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        do { try capture.start(sessionDir: sessionDir) } catch { return }
        start(capture: capture)
        let follow = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            if let snapshots = try? CoreAudioProcessList.snapshot() { capture.refreshTargets(snapshots) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [self] in
            follow.invalidate()
            let rows = model.lines.map { ["speaker": $0.speaker, "text": $0.text, "translation": $0.translations[model.target] ?? ""] }
            let report: [String: Any] = ["state": "\(model.state)", "translationError": model.translationError ?? "",
                                         "translationRuns": model.translationRuns, "target": model.target,
                                         "stats": transcriber?.stats ?? [:],
                                         "configuration": model.configuration.map { "\($0)" } ?? "nil", "lines": rows]
            try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted]).write(to: out)
            stop(capture: capture)
            capture.stop()
            exit(0)
        }
    }

    /// For `--snapshot-captions`: the window with sample lines, as a PNG.
    static func snapshot(to url: URL) throws {
        let model = LiveCaptionsModel()
        model.state = .listening
        model.target = "en"
        model.lines = [
            CaptionLine(id: UUID(), speaker: "Peserta", text: "Oke, kita mulai dari update sprint minggu ini ya.",
                        translations: ["en": "Okay, let's start with this week's sprint update."]),
            CaptionLine(id: UUID(), speaker: "Saya", text: "Laporan penjualan sudah naik ke staging kemarin sore.",
                        translations: ["en": "The sales report went up to staging yesterday afternoon."]),
            CaptionLine(id: UUID(), speaker: "Peserta", text: "Sip, nanti tolong dicek lagi bagian export-nya.",
                        translations: ["en": "Great, please check the export part again later."]),
        ]
        let host = NSHostingView(rootView: LiveCaptionsView(model: model).frame(width: 560, height: 260)
            .padding(20).background(Color(red: 0.36, green: 0.55, blue: 0.62)))
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileWriteUnknown) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
    }
}
