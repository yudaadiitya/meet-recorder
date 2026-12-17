import RecorderCore
import SwiftUI

/// Stable colour per diarization label: "Saya" slate, "Peserta N" from six hues of equal lightness (never the accent).
enum SpeakerColor {
    static func color(for label: String) -> Color {
        if label == "Saya" { return Theme.me }
        let palette = Theme.speakers
        if let n = Int(label.split(separator: " ").last ?? ""), n > 0 { return palette[(n - 1) % palette.count] }
        // Stable across launches (String.hashValue is not).
        let code = label.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7FFF_FFFF }
        return palette[code % palette.count]
    }
}

enum Clock {
    static func timestamp(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func minutes(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "–" }
        return L("\(max(1, Int((seconds / 60).rounded()))) mnt")
    }

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let longDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = AppLanguage.dateLocale
        f.dateFormat = "EEEE, d MMM yyyy"
        return f
    }()
}
