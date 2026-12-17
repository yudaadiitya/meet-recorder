import AppKit
import RecorderCore
import SwiftUI

/// What the floating "Meeting terdeteksi" prompt shows and remembers.
@MainActor
final class ConsentBannerModel: ObservableObject {
    @Published var appName = ""
    @Published var title: String?        // the calendar event, once looked up
    @Published var visibility: ConsentAnswer

    private static let key = "consent.lastVisibility"

    init() {
        visibility = UserDefaults.standard.string(forKey: Self.key) == "privat" ? .privat : .team
    }

    func remember(_ answer: ConsentAnswer) {
        guard answer != .skip else { return }
        visibility = answer
        UserDefaults.standard.set(answer == .privat ? "privat" : "tim", forKey: Self.key)
    }

    var subtitle: String {
        let mode = visibility == .privat ? L("Privat") : L("Tim")
        guard let title else { return "\(appName) · \(mode)" }
        return "\(title) · \(mode)"
    }
}

/// Notion-style floating prompt: appears at the top of the screen when a meeting starts, one click to record.
struct ConsentBannerView: View {
    @ObservedObject var model: ConsentBannerModel
    let answer: (ConsentAnswer) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp?.applicationIconImage ?? NSImage())
                .resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Meeting terdeteksi").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Text(model.subtitle).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 1) {
                Button { answer(model.visibility) } label: {
                    Text("Mulai merekam").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                        .padding(.leading, 14).padding(.trailing, 12).frame(height: 32)
                        .background(UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 16).fill(Color(red: 0.16, green: 0.5, blue: 0.95)))
                }
                .buttonStyle(.plain)
                Menu {
                    Button("Rekam sebagai tim") { answer(.team) }
                    Button("Rekam sebagai privat") { answer(.privat) }
                    Divider()
                    Button("Jangan rekam meeting ini") { answer(.skip) }
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 32)
                        .background(UnevenRoundedRectangle(bottomTrailingRadius: 16, topTrailingRadius: 16).fill(Color(red: 0.16, green: 0.5, blue: 0.95)))
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            }
            Button { answer(.skip) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white.opacity(0.55))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).help("Jangan rekam meeting ini")
        }
        .padding(.horizontal, 14)
        .frame(width: 470, height: 64)
        .background(Capsule().fill(Color(white: 0.11).opacity(0.97)))
        .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 1))
        .padding(8)
    }
}

/// A hosting view that reacts to the first click, so the buttons work without activating the app first.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shows `ConsentBannerView` in a non-activating floating panel (above full-screen apps, on every Space).
@MainActor
final class ConsentBanner {
    let model = ConsentBannerModel()
    var onAnswer: ((ConsentAnswer) -> Void)?
    private var panel: NSPanel?

    func show(appName: String) {
        model.appName = appName
        model.title = nil
        if panel == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.level = .statusBar
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let host = FirstMouseHostingView(rootView: ConsentBannerView(model: model) { [weak self] in self?.respond($0) })
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            self.panel = panel
        }
        guard let panel, let screen = NSScreen.main else { return }
        let size = panel.frame.size
        let origin = NSPoint(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.maxY - size.height - 6)
        panel.setFrameOrigin(NSPoint(x: origin.x, y: origin.y + 14))
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(origin)
        }
    }

    func setTitle(_ title: String) {
        model.title = title
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.18
            panel.animator().alphaValue = 0
        }, completionHandler: { panel.orderOut(nil) })
    }

    private func respond(_ answer: ConsentAnswer) {
        model.remember(answer)
        hide()
        onAnswer?(answer)
    }

    /// For `--snapshot-consent`: the banner on a backdrop, as a PNG.
    static func snapshot(appName: String, title: String?, to url: URL) throws {
        let model = ConsentBannerModel()
        model.appName = appName
        model.title = title
        let host = NSHostingView(rootView: ConsentBannerView(model: model) { _ in }
            .padding(24).background(Color(red: 0.36, green: 0.55, blue: 0.62)))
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
