import AppKit
import SwiftUI

public struct LibraryWindowView: View {
    @ObservedObject var model: LibraryModel

    public init(model: LibraryModel) {
        self.model = model
    }

    public var body: some View {
        ZStack {
            GlassBackdrop()
            HStack(spacing: 10) {
                SidebarView(model: model)
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .glassPanel()
            }
            .padding(10)
        }
        .ignoresSafeArea(.container, edges: .top)   // panels reach the top edge; the traffic lights sit on the sidebar
        .foregroundStyle(Theme.text)
        .frame(minWidth: 900, minHeight: 560)
        .alert("MeetRecorder", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.alert ?? "")
        }
    }

    @ViewBuilder private var detail: some View {
        switch model.section {
        case .home: HomeView(model: model)
        case .attention: AttentionView(model: model)
        case .schedule: ScheduleView(model: model)
        case .actions: ActionItemsView(model: model)
        case .meeting: TranscriptPane(model: model, player: model.player)
        }
    }
}

/// Renders the window offscreen to a PNG so layout can be checked without screen-recording permission.
public enum LibrarySnapshot {
    @MainActor
    public static func write(model: LibraryModel, size: CGSize, to url: URL) throws {
        try render(LibraryWindowView(model: model), size: size, to: url)
    }

    /// Settings window on the Koneksi tab.
    @MainActor
    public static func writeSettings(model: LibraryModel, tab: SettingsTab = .connections, size: CGSize, to url: URL) throws {
        model.settingsTab = tab
        try render(SettingsView(url: model.vocabularyURL, model: model).background(Color(nsColor: .windowBackgroundColor)), size: size, to: url)
    }

    /// Only the "Simpan ke Lark Docs" card of the selected meeting.
    @MainActor
    public static func writeLarkCard(model: LibraryModel, to url: URL) throws {
        guard let meeting = model.selected else { throw CocoaError(.fileNoSuchFile) }
        let card = LarkSaveCard(model: model, meeting: meeting).frame(width: 560).padding(16)
            .background(Color(nsColor: .textBackgroundColor))
        let height = NSHostingView(rootView: card).fittingSize.height
        try render(card, size: CGSize(width: 592, height: max(120, height)), to: url)
    }

    @MainActor
    private static func render<V: View>(_ view: V, size: CGSize, to url: URL) throws {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        host.layoutSubtreeIfNeeded()
        // MEETREC_SNAPSHOT_SCALE=2 renders at Retina density (for the demo video), whatever the screen is.
        let scale = CGFloat(Double(ProcessInfo.processInfo.environment["MEETREC_SNAPSHOT_SCALE"] ?? "") ?? 1)
        guard let rep = scale > 1
            ? NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * scale), pixelsHigh: Int(host.bounds.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)
            : host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        rep.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: url)
        window.orderOut(nil)
    }
}
