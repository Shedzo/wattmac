import Foundation

/// Protects critical macOS system processes, Apple XPC services, and WattMac itself from ever being terminated.
public struct SafetyGuard: Sendable {
    public let currentPID: Int32
    public let currentBundleID: String?

    public static let protectedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.dock",
        "com.apple.loginwindow",
        "com.apple.WindowServer",
        "com.apple.SystemUIServer",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.universalcontrol",
        "com.apple.TextInputMenuAgent",
        "com.apple.CoreServicesUIAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.SecurityAgent",
        "com.apple.OSDUIHelper",
        "com.apple.AirPlayUIAgent",
        "com.apple.WiFiAgent",
        "com.wattmac.app"
    ]

    public static let protectedProcessNames: Set<String> = [
        "kernel_task",
        "launchd",
        "WindowServer",
        "loginwindow",
        "Dock",
        "Finder",
        "SystemUIServer",
        "ControlCenter",
        "NotificationCenter",
        "Spotlight",
        "WattMac",
        "cfprefsd",
        "distnoted",
        "lsd",
        "trustd",
        "secd",
        "securityd",
        "UserEventAgent",
        "pboard",
        "fontd",
        "iconservicesagent",
        "sharingd",
        "bluetoothd",
        "coreaudiod",
        "CoreServicesUIAgent",
        "homed",
        "cloudd",
        "bird",
        "fileproviderd",
        "mds",
        "mds_stores",
        "mdworker_shared",
        "mdworker",
        "nsurlsessiond",
        "rapportd",
        "identityservicesd",
        "imagent",
        "akd",
        "accountsd",
        "commcenter",
        "CommCenter",
        "mediaremoted",
        "assistantd",
        "siriactionsd",
        "suggestd",
        "knowledge-agent",
        "duetexpertd",
        "BiomeAgent",
        "corespotlightd",
        "photoanalysisd",
        "photolibraryd",
        "calaccessd",
        "ContactsAccountsService",
        "Keychain Circle Notification",
        "universalaccessd",
        "tccd",
        "containermanagerd",
        "pkd",
        "pluginkit",
        "sshd",
        "zsh",
        "bash",
        "sh",
        "fish",
        "login"
    ]

    public init(
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        currentBundleID: String? = Bundle.main.bundleIdentifier
    ) {
        self.currentPID = currentPID
        self.currentBundleID = currentBundleID
    }

    public func isProtectedApp(pid: Int32, bundleIdentifier: String?, name: String) -> Bool {
        if pid <= 1 || pid == currentPID {
            return true
        }
        if let bundleID = bundleIdentifier {
            if bundleID == currentBundleID || Self.protectedBundleIDs.contains(bundleID) {
                return true
            }
        }
        return Self.protectedProcessNames.contains(name)
    }

    /// Protects macOS internal background agents/XPC services while keeping third-party apps & user processes visible.
    public func isProtectedAccessoryApp(pid: Int32, bundleIdentifier: String?, name: String, bundlePath: String?) -> Bool {
        if isProtectedApp(pid: pid, bundleIdentifier: bundleIdentifier, name: name) {
            return true
        }
        if let bundleID = bundleIdentifier, bundleID.hasPrefix("com.apple.") {
            return true
        }
        if let path = bundlePath {
            if path.hasPrefix("/System/") || path.hasPrefix("/Library/Apple/") {
                return true
            }
        }
        return false
    }

    public func isProtectedBackgroundProcess(pid: Int32, name: String, executablePath: String?) -> Bool {
        if pid <= 1 || pid == currentPID {
            return true
        }
        if Self.protectedProcessNames.contains(name) {
            return true
        }
        if name.hasPrefix("com.apple.") {
            return true
        }
        if let path = executablePath {
            if path.hasPrefix("/System/")
                || path.hasPrefix("/usr/libexec/")
                || path.hasPrefix("/usr/sbin/")
                || path.hasPrefix("/usr/bin/")
                || path.hasPrefix("/sbin/")
                || path.hasPrefix("/Library/Apple/") {
                return true
            }
        }
        return false
    }
}
