import RecorderCore
import AppKit
import SwiftUI

/// Light, dark, or follow macOS. Applies to every window of the app (library, settings, the meeting card,
/// live captions) through NSApp.appearance, and is kept per Mac in UserDefaults.
public enum AppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark

    public var id: String { rawValue }
    static let key = "appearanceMode"

    public var title: String {
        switch self {
        case .system: L("Ikuti sistem")
        case .light: L("Terang")
        case .dark: L("Gelap")
        }
    }

    public var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    public static var saved: AppearanceMode {
        UserDefaults.standard.string(forKey: key).flatMap(AppearanceMode.init(rawValue:)) ?? .system
    }

    @MainActor
    public func apply() {
        UserDefaults.standard.set(rawValue, forKey: Self.key)
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Settings → Tampilan.
struct AppearanceView: View {
    @ObservedObject var model: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Tampilan").font(.headline)
            HStack(spacing: 12) {
                ForEach(AppearanceMode.allCases) { mode in
                    Button { model.appearance = mode } label: {
                        VStack(spacing: 8) {
                            preview(mode)
                            Label(mode.title, systemImage: mode.symbol).font(.callout)
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(model.appearance == mode ? Color.accentColor : Color.secondary.opacity(0.25),
                                          lineWidth: model.appearance == mode ? 2 : 1))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.appearance == mode ? .isSelected : [])
                }
            }
            Text("\u{201C}Ikuti sistem\u{201D} berganti sendiri saat macOS beralih terang/gelap (Pengaturan Sistem › Tampilan). Berlaku untuk semua jendela MeetRecorder, termasuk kartu meeting dan teks live.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 4)
            language
            Spacer()
        }
        .padding(16)
    }

    @State private var chosenLanguage = AppLanguage.chosen

    /// The UI language takes effect on the next launch (macOS reads it when the app starts).
    @ViewBuilder private var language: some View {
        Text("Bahasa").font(.headline)
        Picker("Bahasa aplikasi", selection: $chosenLanguage) {
            Text("Ikuti sistem").tag(AppLanguage.system)
            Text(verbatim: "Bahasa Indonesia").tag(AppLanguage.id)
            Text(verbatim: "English").tag(AppLanguage.en)
        }
        .pickerStyle(.radioGroup)
        .onChange(of: chosenLanguage) { _, value in
            value.save()
            Task { await model.saveUILanguage(value) }
        }
        if chosenLanguage != AppLanguage.chosenAtLaunch {
            HStack {
                Text("Berlaku setelah MeetRecorder dibuka ulang.").font(.caption).foregroundStyle(.secondary)
                Button("Buka ulang sekarang") { model.relaunch() }.controlSize(.small)
            }
        }
        Picker("Bahasa ringkasan", selection: Binding(get: { model.summaryLanguage }, set: { value in Task { await model.setSummaryLanguage(value) } })) {
            Text(verbatim: "Bahasa Indonesia").tag("id")
            Text(verbatim: "English").tag("en")
        }
        .pickerStyle(.menu).fixedSize()
        Text("Bahasa untuk ringkasan, keputusan, dan action item yang dibuat AI. Transkrip tetap dalam bahasa yang diucapkan.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Picker("Bahasa transkrip", selection: Binding(get: { model.sttLanguage }, set: { value in Task { await model.setSTTLanguage(value) } })) {
            Text("Deteksi otomatis").tag("auto")
            Text(verbatim: "Bahasa Indonesia").tag("id")
            Text(verbatim: "English").tag("en")
            Text(verbatim: "日本語 (Japanese)").tag("ja")
            Text(verbatim: "中文 (Chinese)").tag("zh")
            Text(verbatim: "한국어 (Korean)").tag("ko")
            Text(verbatim: "Español").tag("es")
            Text(verbatim: "Français").tag("fr")
            Text(verbatim: "Deutsch").tag("de")
        }
        .pickerStyle(.menu).fixedSize()
        Text("Bahasa yang diucapkan saat rapat. Pilih Deteksi otomatis untuk rapat multi-bahasa, atau kunci ke satu bahasa agar lebih akurat.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// A tiny window drawn in that mode's colours (system: half light, half dark).
    private func preview(_ mode: AppearanceMode) -> some View {
        let light = (bg: Color(white: 1), side: Color(white: 0.93), line: Color(white: 0.82))
        let dark = (bg: Color(red: 0.08, green: 0.08, blue: 0.09), side: Color(white: 0.16), line: Color(white: 0.3))
        func window(_ c: (bg: Color, side: Color, line: Color)) -> some View {
            HStack(spacing: 0) {
                Rectangle().fill(c.side).frame(width: 30)
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(c.line).frame(width: 46, height: 5)
                    Capsule().fill(c.line).frame(width: 64, height: 4)
                    Capsule().fill(c.line).frame(width: 54, height: 4)
                    Capsule().fill(Color(red: 0.36, green: 0.25, blue: 0.82)).frame(width: 28, height: 6)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(c.bg)
            }
        }
        return Group {
            switch mode {
            case .light: window(light)
            case .dark: window(dark)
            case .system:
                ZStack {
                    window(light)
                    window(dark).mask(HStack(spacing: 0) { Color.clear; Color.black })
                }
            }
        }
        .frame(width: 128, height: 80)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
    }
}
