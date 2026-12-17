import Foundation

/// A user-facing string built in code (alerts, status lines, menu items), looked up in the app's
/// Localizable.strings like any SwiftUI Text literal. Indonesian is the source language; English is a translation.
public func L(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: .main)
}

/// The app's UI language: follows macOS unless chosen in Settings › Tampilan (takes effect on the next launch).
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system, id, en

    public var id: String { rawValue }

    /// What the app's own AppleLanguages default says now ("system" when not set).
    public static var chosen: AppLanguage {
        guard let list = UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"] as? [String],
              let first = list.first else { return .system }
        return first.hasPrefix("en") ? .en : first.hasPrefix("id") ? .id : .system
    }

    /// The choice as it was when this process started (to tell whether a relaunch is needed).
    public static let chosenAtLaunch = chosen

    /// Dates in the language the app shows ("Senin, 20 Okt" / "Monday, 20 Oct").
    public static var dateLocale: Locale { Locale(identifier: current.hasPrefix("en") ? "en_GB" : "id_ID") }

    /// The language the running app shows (what the bundle resolved to).
    /// Indonesian unless the bundle ships English and macOS (or the choice above) picked it.
    public static var current: String {
        guard Bundle.main.localizations.contains("en") else { return "id" }
        return Bundle.main.preferredLocalizations.first ?? "id"
    }

    public func save() {
        switch self {
        case .system: UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        case .id, .en: UserDefaults.standard.set([rawValue], forKey: "AppleLanguages")
        }
    }
}
