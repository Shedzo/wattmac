import AppKit
import Carbon
import CoreBluetooth
import Darwin
import Foundation
import UserNotifications

enum PermissionState: Equatable {
    case granted
    case needsAction
    case denied
    case optional
}

struct PermissionCheckItem: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let symbolName: String
    let state: PermissionState
    let primaryActionLabel: String?
    let secondaryActionLabel: String?
}

struct PermissionsSnapshot: Equatable {
    let isInstalledInApplications: Bool
    let isQuarantined: Bool
    let isTranslocated: Bool
    let notificationsState: PermissionState
    let bluetoothState: PermissionState
    let automationState: PermissionState
    let launchAtLoginEnabled: Bool

    var hasMissingRequiredSetup: Bool {
        isQuarantined
            || isTranslocated
            || notificationsState == .needsAction
            || bluetoothState == .needsAction
            || bluetoothState == .denied
    }

    var grantedCount: Int {
        var count = 0
        if isInstalledInApplications && !isQuarantined && !isTranslocated { count += 1 }
        if notificationsState == .granted { count += 1 }
        if bluetoothState == .granted { count += 1 }
        if automationState == .granted { count += 1 }
        return count
    }

    var totalCoreChecks: Int { 4 }

    var allCoreGranted: Bool {
        grantedCount == totalCoreChecks
    }

    var quarantineCommand: String {
        let targetPath = isInstalledInApplications
            ? Bundle.main.bundlePath
            : "/Applications/WattMac.app"
        return "xattr -cr \"\(targetPath)\" && open \"\(targetPath)\""
    }
}

/// Checks macOS quarantine/location, Notifications, Bluetooth, Automation, and Launch at Login
/// using only documented macOS APIs and official System Settings deep links.
@MainActor
final class PermissionsService: NSObject, CBCentralManagerDelegate {
    private var btProbeManager: CBCentralManager?
    private var btProbeCallback: (() -> Void)?

    func inspect() async -> PermissionsSnapshot {
        let bundlePath = Bundle.main.bundlePath
        let isInApps = bundlePath.hasPrefix("/Applications/")
            || bundlePath.hasPrefix(NSHomeDirectory() + "/Applications/")
        let isTranslocated = bundlePath.contains("/AppTranslocation/")
        let isQuarantined = Self.hasQuarantineAttribute(path: bundlePath)

        let notifState = await checkNotificationsState()
        let btState = checkBluetoothState()
        let autoState = checkAutomationState(askUserIfNeeded: false)
        let loginEnabled = LoginItemManager.isEnabled

        return PermissionsSnapshot(
            isInstalledInApplications: isInApps,
            isQuarantined: isQuarantined,
            isTranslocated: isTranslocated,
            notificationsState: notifState,
            bluetoothState: btState,
            automationState: autoState,
            launchAtLoginEnabled: loginEnabled
        )
    }

    // MARK: - Official Permission Prompts & Settings Links

    func requestNotifications() async {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func requestBluetooth(onUpdated: @escaping () -> Void) {
        let auth = CBManager.authorization
        if auth == .denied || auth == .restricted {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
            return
        }
        btProbeCallback = onUpdated
        // Instantiating CBCentralManager triggers macOS's native Bluetooth permission dialog once.
        btProbeManager = CBCentralManager(delegate: self, queue: .main)
    }

    func requestAutomation() {
        let state = checkAutomationState(askUserIfNeeded: true)
        if state == .denied {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
        }
    }

    func openNotificationsSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    func openBluetoothSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
    }

    func openAutomationSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")
    }

    func copyQuarantineCommand(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    func openTerminalApp() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func revealApplicationsFolder() {
        NSWorkspace.shared.selectFile(Bundle.main.bundlePath, inFileViewerRootedAtPath: "/Applications")
    }

    // MARK: - CBCentralManagerDelegate

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor [weak self] in
            self?.btProbeCallback?()
            self?.btProbeCallback = nil
            self?.btProbeManager = nil
        }
    }

    // MARK: - Individual Checks (Read-Only)

    private static func hasQuarantineAttribute(path: String) -> Bool {
        let size = getxattr(path, "com.apple.quarantine", nil, 0, 0, 0)
        return size > 0
    }

    private func checkNotificationsState() async -> PermissionState {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return .optional }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return .granted
        case .notDetermined:
            return .needsAction
        case .denied:
            return .denied
        @unknown default:
            return .optional
        }
    }

    private func checkBluetoothState() -> PermissionState {
        switch CBManager.authorization {
        case .allowedAlways:
            return .granted
        case .notDetermined:
            return .needsAction
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .optional
        }
    }

    private func checkAutomationState(askUserIfNeeded: Bool) -> PermissionState {
        let targetBundleID = "com.apple.systemevents"
        var addressDesc = AEDesc()
        let createErr = targetBundleID.withCString { cStr in
            AECreateDesc(typeApplicationBundleID, cStr, strlen(cStr), &addressDesc)
        }
        guard createErr == noErr else { return .optional }
        defer { AEDisposeDesc(&addressDesc) }

        let status = AEDeterminePermissionToAutomateTarget(
            &addressDesc,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )

        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            return .needsAction
        case OSStatus(errAEEventNotPermitted):
            return .denied
        default:
            return .optional
        }
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
