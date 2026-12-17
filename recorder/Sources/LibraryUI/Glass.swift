import AppKit
import SwiftUI

/// The painted wallpaper behind every library panel. Drawn, not blurred: the panels are tinted fills on top of it,
/// so the window looks the same whatever is on the desktop behind it.
struct GlassBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let reach = max(geo.size.width, geo.size.height)
            let dark = scheme == .dark
            ZStack {
                LinearGradient(colors: dark ? [hex(0x1B4FC4), hex(0x0D2C86), hex(0x081B5C)]
                                            : [hex(0xE4EEFF), hex(0xC7D9FB), hex(0xA9C1F2)],
                               startPoint: UnitPoint(x: 0.3, y: 0), endPoint: UnitPoint(x: 0.7, y: 1))
                RadialGradient(colors: [dark ? hex(0xC9B98A) : hex(0xF6E9C2), .clear], center: UnitPoint(x: 0.08, y: 0.3),
                               startRadius: 0, endRadius: reach * 0.5)
                RadialGradient(colors: [dark ? hex(0x3FA9F5) : hex(0xA9DBFF), .clear], center: UnitPoint(x: 0.85, y: 0.2),
                               startRadius: 0, endRadius: reach * 0.55)
                RadialGradient(colors: [dark ? hex(0x0A2A8C) : hex(0x7D9EF2), .clear], center: UnitPoint(x: 0.6, y: 1.1),
                               startRadius: 0, endRadius: reach * 0.6)
            }
        }
        .ignoresSafeArea()
    }

    private func hex(_ value: UInt32) -> Color {
        Color(.sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255, opacity: 1)
    }
}

extension View {
    /// A glass panel: tinted fill, light rim, soft shadow.
    func glassPanel(radius: CGFloat = 24) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.panelBorder, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }

    /// A card inside a panel.
    func glassCard(radius: CGFloat = 16, active: Bool = false) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(active ? Theme.surfaceActive : Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(active ? Theme.selectedBorder : Theme.border, lineWidth: 1))
    }
}

/// Pill buttons: `primary` is the one filled action of a view, `secondary` a quiet outlined one. `round` makes a
/// circular icon button of the same height.
struct GlassButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary }
    var kind: Kind = .secondary
    var height: CGFloat = 34
    var round = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .padding(.horizontal, round ? 0 : 14).frame(width: round ? height : nil, height: height)
            .foregroundStyle(kind == .primary ? Theme.onAccent : Theme.text)
            .background(Capsule().fill(kind == .primary ? Theme.accentFill : Theme.surface))
            .overlay(Capsule().strokeBorder(kind == .primary ? Color.clear : Theme.borderStrong, lineWidth: 1))
            .clipShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == GlassButtonStyle {
    static var glassPrimary: GlassButtonStyle { GlassButtonStyle(kind: .primary) }
    static var glass: GlassButtonStyle { GlassButtonStyle(kind: .secondary) }
    static var glassRound: GlassButtonStyle { GlassButtonStyle(kind: .secondary, round: true) }
}

/// A round icon button used in the sidebar (hover tint, optional selected state and badge).
struct RailButton: View {
    let symbol: String
    let label: String
    var on = false
    var badge: Int?
    var dot = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(Theme.text)
                .frame(width: 44, height: 44)
                .background(Circle().fill(on ? Theme.selected : (hovering ? Theme.hover : Color.clear)))
                .overlay(Circle().strokeBorder(on ? Theme.selectedBorder : Color.clear, lineWidth: 1))
                .shadow(color: on ? .black.opacity(0.10) : .clear, radius: 6, y: 2)
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(badge > 99 ? "99+" : "\(badge)").font(.system(size: 10, weight: .bold)).monospacedDigit()
                            .foregroundStyle(.white).padding(.horizontal, 4).frame(minWidth: 16, minHeight: 16)
                            .background(Capsule().fill(Theme.accentFill)).offset(x: 2, y: 2)
                    } else if dot {
                        Circle().fill(.orange).frame(width: 9, height: 9).offset(x: -3, y: 3)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - The orb

enum OrbState: Equatable {
    case idle, thinking, listening, done

    fileprivate var colors: (Color, Color, Color) {
        func c(_ h: UInt32) -> Color { Color(.sRGB, red: Double(h >> 16 & 0xFF) / 255, green: Double(h >> 8 & 0xFF) / 255, blue: Double(h & 0xFF) / 255, opacity: 1) }
        switch self {
        case .idle: return (c(0xFF6FB5), c(0x38D3FF), c(0x5A6CFF))
        case .thinking: return (c(0xB14DFF), c(0x3FE0FF), c(0x4CF0B0))
        case .listening: return (c(0xFF7A59), c(0x38D3FF), c(0xFF6FB5))
        case .done: return (c(0x5BE3A8), c(0x38D3FF), c(0x7A8CFF))
        }
    }

    fileprivate var glow: Color {
        switch self {
        case .idle: Color(red: 0.43, green: 0.59, blue: 1.0)
        case .thinking: Color(red: 0.35, green: 0.78, blue: 1.0)
        case .listening: Color(red: 1.0, green: 0.55, blue: 0.47)
        case .done: Color(red: 0.47, green: 0.90, blue: 0.75)
        }
    }

    /// Seconds per turn of the colour layers: slow at rest, fast only while it is actually working.
    fileprivate var speed: Double {
        switch self {
        case .idle, .done: 1
        case .thinking: 5
        case .listening: 2
        }
    }
}

/// Integrates the spin angles so a change of state speeds the orb up or down without a jump.
private final class OrbPhase {
    var last: Date?
    var a1 = 0.0, a2 = 0.0, a3 = 0.0, tilt = 0.0, sparkle = 0.0

    func advance(to now: Date, speed: Double) {
        defer { last = now }
        guard let last else { return }
        let dt = min(now.timeIntervalSince(last), 0.1) * speed
        a1 += dt * 360 / 14
        a2 -= dt * 360 / 19
        a3 += dt * 360 / 11
        tilt += dt * 360 / 9
        sparkle += dt
    }
}

/// The glass orb: colour blobs turning inside a glass ball, a tilting ring and a highlight. Fixed square size, so it
/// can never be squeezed into an ellipse by its container. Stops moving when "reduce motion" is on.
struct OrbView: View {
    var state: OrbState = .idle
    var size: CGFloat = 84
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = OrbPhase()
    @State private var bounce: CGFloat = 1
    /// False while every window of the app is hidden, minimised or covered: the orb then stops redrawing.
    @State private var onScreen = true

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !onScreen)) { context in
            let _ = phase.advance(to: context.date, speed: reduceMotion ? 0 : state.speed)
            ball(time: context.date.timeIntervalSinceReferenceDate)
        }
        .frame(width: size, height: size)
        .fixedSize()
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            onScreen = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
        }
        .onChange(of: state) { _, new in
            guard new == .done, !reduceMotion else { return }
            bounce = 0.82
            withAnimation(.spring(response: 0.45, dampingFraction: 0.45)) { bounce = 1 }
        }
        .accessibilityHidden(true)
    }

    private func ball(time: Double) -> some View {
        let (c1, c2, c3) = state.colors
        let s = size
        let pulse = state == .listening && !reduceMotion ? 1 + 0.035 * sin(time * 5) : 1
        return ZStack {
            if state == .listening && !reduceMotion {
                ping(time: time, offset: 0)
                ping(time: time, offset: 0.5)
            }
            ZStack {
                Circle().fill(RadialGradient(colors: [hex(0x2B4BFF), hex(0x1631C9), hex(0x0E1F8A)], center: .center,
                                             startRadius: 0, endRadius: s * 0.55))
                blob(c1, at: UnitPoint(x: 0.30, y: 0.34), radius: 0.42, angle: phase.a1)
                blob(c2, at: UnitPoint(x: 0.72, y: 0.40), radius: 0.40, angle: phase.a2)
                blob(c3, at: UnitPoint(x: 0.50, y: 0.78), radius: 0.44, angle: phase.a3)
                ring(angle: phase.tilt, opacity: 0.75)
                ring(angle: -phase.tilt * 0.7 + 40, opacity: 0.35, thin: true)
                if state == .thinking { sparkles }
                glass
            }
            .frame(width: s, height: s)
            .clipShape(Circle())
            .scaleEffect(pulse * bounce)
            .shadow(color: state.glow.opacity(0.55), radius: s * 0.16)
        }
        .frame(width: s, height: s)
    }

    private func blob(_ color: Color, at point: UnitPoint, radius: CGFloat, angle: Double) -> some View {
        Circle()
            .fill(RadialGradient(colors: [color, .clear], center: point, startRadius: 0, endRadius: size * 1.2 * radius))
            .frame(width: size * 1.2, height: size * 1.2)
            .rotationEffect(.degrees(angle))
            .blendMode(.screen)
    }

    private func ring(angle: Double, opacity: Double, thin: Bool = false) -> some View {
        let squash = 0.3 + 0.7 * abs(cos(angle * .pi / 180 * (thin ? 1.3 : 1)))
        return Ellipse()
            .stroke(LinearGradient(colors: [.white.opacity(0.12), .white.opacity(opacity)], startPoint: .top, endPoint: .bottom),
                    lineWidth: max(1, size * (thin ? 0.012 : 0.022)))
            .frame(width: size * 1.24, height: size * (thin ? 0.14 : 0.24))
            .scaleEffect(x: 1, y: squash)
            .rotationEffect(.degrees(angle))
    }

    private var sparkles: some View {
        ZStack {
            ForEach(0..<6, id: \.self) { i in
                let t = (phase.sparkle * 0.9 + Double(i) * 0.37).truncatingRemainder(dividingBy: 1.4) / 1.4
                Circle().fill(.white).frame(width: size * 0.05, height: size * 0.05)
                    .opacity(sin(t * .pi)).scaleEffect(0.4 + 0.6 * sin(t * .pi))
                    .position(x: size * [0.34, 0.60, 0.46, 0.66, 0.28, 0.52][i], y: size * [0.40, 0.34, 0.60, 0.62, 0.62, 0.46][i])
            }
        }
    }

    private var glass: some View {
        ZStack {
            Circle().fill(RadialGradient(colors: [.white.opacity(0.95), .white.opacity(0.35), .clear],
                                         center: UnitPoint(x: 0.30, y: 0.24), startRadius: 0, endRadius: size * 0.32))
            Circle().strokeBorder(.white.opacity(0.6), lineWidth: max(1, size * 0.018))
            Circle().fill(RadialGradient(colors: [.white.opacity(0.30), .clear], center: UnitPoint(x: 0.70, y: 0.88),
                                         startRadius: 0, endRadius: size * 0.30))
        }
    }

    private func ping(time: Double, offset: Double) -> some View {
        let t = (time * 0.55 + offset).truncatingRemainder(dividingBy: 1)
        return Circle().strokeBorder(state.glow.opacity(0.8 * (1 - t)), lineWidth: 2)
            .frame(width: size, height: size).scaleEffect(1 + 0.7 * t)
    }

    private func hex(_ value: UInt32) -> Color {
        Color(.sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
              blue: Double(value & 0xFF) / 255, opacity: 1)
    }
}
