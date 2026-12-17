import AppKit
import SwiftUI

/// Design tokens of the glass look: panels are tinted, semi-opaque fills over a painted wallpaper (`GlassBackdrop`),
/// so they read the same on every desktop (no system blur that would pick up the real wallpaper behind the window).
/// Everything is a dynamic colour: light and dark follow `NSApp.appearance` (Settings › Tampilan).
enum Theme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }

    // Surfaces. `bg` is clear on purpose: content sits on a glass panel that already has its own fill.
    static let bg = Color.clear
    static let panel = dynamic(0xFFFFFF, 0x0C1A44, lightAlpha: 0.60, darkAlpha: 0.55)
    static let panelBorder = dynamic(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.85, darkAlpha: 0.18)
    /// A card inside a panel.
    static let surface = dynamic(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.55, darkAlpha: 0.08)
    static let surfaceActive = dynamic(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.92, darkAlpha: 0.16)
    static let hover = dynamic(0x0B1B3F, 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.12)
    static let border = dynamic(0x0F2864, 0xFFFFFF, lightAlpha: 0.12, darkAlpha: 0.16)
    static let borderStrong = dynamic(0x0F2864, 0xFFFFFF, lightAlpha: 0.20, darkAlpha: 0.30)
    /// The selected rail item / list row.
    static let selected = dynamic(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.95, darkAlpha: 0.18)
    static let selectedBorder = dynamic(0x0F2864, 0xFFFFFF, lightAlpha: 0.14, darkAlpha: 0.40)
    /// Opaque, for a panel that floats over other content (the follow-up draft on a narrow window).
    static let sheet = dynamic(0xE6EEFF, 0x14295F)
    static let input = dynamic(0xFFFFFF, 0xFFFFFF, lightAlpha: 0.72, darkAlpha: 0.10)

    // Text.
    static let text = dynamic(0x0B1B3F, 0xF5F8FF)
    static let text2 = dynamic(0x3D4B6E, 0xD6DEF5)
    static let text3 = dynamic(0x4A5878, 0xC9D3F0)
    /// Text drawn on a `text`-coloured fill (the selected day in the week strip).
    static let inverse = dynamic(0xFFFFFF, 0x0B1B3F)

    /// The one accent. `accent` for text and lines, `accentFill` behind white text (primary buttons, badges).
    static let accent = dynamic(0x2563EB, 0x8FB4FF)
    static let accentFill = dynamic(0x2563EB, 0x2563EB)
    static let accentSubtle = dynamic(0x2563EB, 0x8FB4FF, lightAlpha: 0.14, darkAlpha: 0.22)
    static let onAccent = Color.white
    /// Brand cyan: only for things about sound (play head, timestamps that play, waveform).
    static let cyan = dynamic(0x075E70, 0x7FD3FF)
    static let cyanSubtle = dynamic(0x0369A1, 0x7FD3FF, lightAlpha: 0.14, darkAlpha: 0.18)
    static let success = dynamic(0x14532D, 0x6EE7A8)
    static let successSubtle = dynamic(0x15803D, 0x6EE7A8, lightAlpha: 0.14, darkAlpha: 0.20)
    static let warning = dynamic(0x8A5A00, 0xFFC46B)
    static let danger = dynamic(0xC62828, 0xFF9A9A)
    static let dangerSubtle = dynamic(0xC62828, 0xFF6B6B, lightAlpha: 0.12, darkAlpha: 0.22)
    /// The icon's gradient, used only for the waveform and the recording mark.
    static let brandGradient = LinearGradient(colors: [Color(red: 0x6D / 255, green: 0x4A / 255, blue: 0xE8 / 255),
                                                       Color(red: 0x22 / 255, green: 0xC3 / 255, blue: 0xDD / 255)],
                                              startPoint: .leading, endPoint: .trailing)

    static let speakers: [Color] = [
        dynamic(0x07697D, 0x6FE0F2), dynamic(0xA3480A, 0xFFB070), dynamic(0xB02E72, 0xFF9ACD),
        dynamic(0x2E6B14, 0x8FE06A), dynamic(0x3D63DD, 0x9DB4FF), dynamic(0x8A6A12, 0xF0D070)]
    static let me = dynamic(0x4B5573, 0xC7D0EA)
}

/// A timestamp that plays: the product's recurring mark (summary points, action items, search hits).
struct PlayChip: View {
    let seconds: Double
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 7))
                Text(Clock.timestamp(seconds)).monospacedDigit()
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.cyan)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(Theme.cyanSubtle))
        }
        .buttonStyle(.plain)
        .help("Putar dari \(Clock.timestamp(seconds))")
        .accessibilityLabel("Putar dari \(Clock.timestamp(seconds))")
    }
}
