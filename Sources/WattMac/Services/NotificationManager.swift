import AppKit
import Foundation
import UserNotifications
import WattMacCore

enum Haptics {
    @MainActor
    static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    @MainActor
    static func success() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

/// Manages native macOS interactive notifications for Vampire Alerts (Freeze / Quit / Ignore) and Auto-Pilot.
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let vampireCategoryID = "WATTMAC_VAMPIRE"
    static let actionFreeze = "WATTMAC_ACTION_FREEZE"
    static let actionQuit = "WATTMAC_ACTION_QUIT"
    static let actionIgnore = "WATTMAC_ACTION_IGNORE"

    var onFreezeItem: ((String) -> Void)?
    var onQuitItem: ((String) -> Void)?
    var onIgnoreItem: ((String) -> Void)?

    private var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    func configure() {
        guard isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let freezeAction = UNNotificationAction(
            identifier: Self.actionFreeze,
            title: "Geler ❄️",
            options: []
        )
        let quitAction = UNNotificationAction(
            identifier: Self.actionQuit,
            title: "Fermer",
            options: [.destructive]
        )
        let ignoreAction = UNNotificationAction(
            identifier: Self.actionIgnore,
            title: "Ignorer",
            options: []
        )

        let category = UNNotificationCategory(
            identifier: Self.vampireCategoryID,
            actions: [freezeAction, quitAction, ignoreAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func postVampireAlert(_ alert: VampireAlert) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "Conso élevée : \(alert.displayName)"
        let mins = max(1, Int((alert.durationSeconds / 60.0).rounded()))
        content.body = String(
            format: "~%.1f W en arrière-plan depuis %d min. Tu peux la geler sans perdre ton travail.",
            alert.estimatedWatts, mins
        )
        content.sound = .default
        content.categoryIdentifier = Self.vampireCategoryID
        content.userInfo = ["itemID": alert.itemID]

        let request = UNNotificationRequest(
            identifier: "vampire.\(alert.itemID)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    func postAutoPilotNotice(title: String, body: String) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: "autopilot.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.actionIdentifier
        let itemID = response.notification.request.content.userInfo["itemID"] as? String
        Task { @MainActor [weak self] in
            guard let self, let itemID else { return }
            switch actionID {
            case Self.actionFreeze:
                self.onFreezeItem?(itemID)
            case Self.actionQuit:
                self.onQuitItem?(itemID)
            case Self.actionIgnore:
                self.onIgnoreItem?(itemID)
            default:
                break
            }
        }
        completionHandler()
    }
}
