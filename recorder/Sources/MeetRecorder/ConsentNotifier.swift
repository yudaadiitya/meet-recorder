import Foundation
import RecorderCore
import UserNotifications

/// "Meeting terdeteksi — rekam?" with three action buttons. Set the app's notification style to *Alerts*
/// in System Settings so the prompt stays on screen until answered.
final class ConsentNotifier: NSObject, ConsentPrompter, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    var onAnswer: ((ConsentAnswer, String) -> Void)?

    func setUp() {
        center.delegate = self
        let actions = [
            UNNotificationAction(identifier: "REC_TEAM", title: L("Rekam (tim)")),
            UNNotificationAction(identifier: "REC_PRIVATE", title: L("Rekam (privat)")),
            UNNotificationAction(identifier: "SKIP", title: L("Tidak"), options: [.destructive]),
        ]
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "CONSENT", actions: actions, intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// The Notion-style floating prompt (`ConsentBanner`) replaces the system notification for the consent question.
    @MainActor let banner = ConsentBanner()
    /// Looks up the calendar event title for the meeting that just started (nil = unknown).
    var titleLookup: ((String) async -> String?)?
    private var pendingSessionID: String?

    func askConsent(sessionID: String, appLabel: String) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                pendingSessionID = sessionID
                banner.onAnswer = { [weak self] answer in self?.onAnswer?(answer, sessionID) }
                banner.show(appName: MeetingAppCatalog.all.first { $0.id == appLabel }?.name ?? appLabel)
            }
            Task { @MainActor in
                if let title = await titleLookup?(appLabel), pendingSessionID == sessionID { banner.setTitle(title) }
            }
        }
    }

    func clear(sessionID: String) {
        DispatchQueue.main.async { [self] in
            MainActor.assumeIsolated {
                if pendingSessionID == sessionID { pendingSessionID = nil; banner.hide() }
            }
        }
        center.removeDeliveredNotifications(withIdentifiers: [sessionID])
    }

    func notifyError(_ message: String) {
        let content = UNMutableNotificationContent()
        content.title = "MeetRecorder"
        content.body = message
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let sessionID = response.notification.request.content.userInfo["sessionID"] as? String ?? ""
        let answer: ConsentAnswer? = switch response.actionIdentifier {
        case "REC_TEAM": .team
        case "REC_PRIVATE": .privat
        case "SKIP": .skip
        default: nil
        }
        if let answer { DispatchQueue.main.async { self.onAnswer?(answer, sessionID) } }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}
