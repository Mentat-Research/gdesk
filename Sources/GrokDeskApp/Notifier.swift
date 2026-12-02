import AppKit
@preconcurrency import UserNotifications

/// System notifications for when Grok finishes or needs an answer while the app is in the background.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called with a session id when its notification is clicked.
    var onOpen: ((String) -> Void)?

    /// Notifications need an app bundle. The bare binary used for development has none.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    func post(title: String, body: String, sessionID: String) {
        guard let center else { return }
        center.delegate = self
        center.getNotificationSettings { settings in
            let deliver = {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                content.userInfo = ["session": sessionID]
                // One notification per session: a newer one replaces the older.
                center.add(UNNotificationRequest(identifier: sessionID, content: content, trigger: nil))
            }
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { deliver() }
                }
            case .authorized, .provisional:
                deliver()
            default:
                break
            }
        }
    }

    /// Whether the system currently lets this app post notifications.
    func status() async -> String {
        guard let center else { return "Unavailable in this build" }
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional: return "Allowed"
        case .denied: return "Turned off in System Settings"
        case .notDetermined: return "macOS will ask the first time"
        default: return "Unknown"
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let sessionID = response.notification.request.content.userInfo["session"] as? String
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            if let sessionID { self.onOpen?(sessionID) }
        }
        completionHandler()
    }

    /// With the app in front there is nothing to announce.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([])
    }
}
