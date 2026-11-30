import Foundation

public enum AdviceKind: String, Sendable, Equatable, Hashable {
    case displayBrightness
    case bluetooth
    case wifi
    case lowPowerMode
    case darkMode
    case sleepPreventers
    case backgroundDrain
    case usbPeripheral
}

public enum AdviceStatus: String, Sendable, Equatable {
    /// Actionable right now — recommended to save battery.
    case recommended
    /// Optional / caution (e.g. Bluetooth is on with active devices connected, or Wi-Fi connected).
    case optional
    /// Already in an energy-saving state.
    case optimized
}

/// A contextual, actionable power-saving recommendation computed from the Mac's live hardware & process state.
public struct PowerAdviceItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let kind: AdviceKind
    public let title: String
    public let subtitle: String
    public let symbolName: String
    public let actionLabel: String
    public let undoLabel: String?
    public let estimatedWattsSaved: Double
    public let status: AdviceStatus
    /// Whether applying requires no admin prompt and is safe to include in "Appliquer tout".
    public let isSafeForBatchApply: Bool

    public init(
        id: String,
        kind: AdviceKind,
        title: String,
        subtitle: String,
        symbolName: String,
        actionLabel: String,
        undoLabel: String? = nil,
        estimatedWattsSaved: Double,
        status: AdviceStatus,
        isSafeForBatchApply: Bool
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.actionLabel = actionLabel
        self.undoLabel = undoLabel
        self.estimatedWattsSaved = estimatedWattsSaved
        self.status = status
        self.isSafeForBatchApply = isSafeForBatchApply
    }

    public var formattedSavings: String? {
        guard estimatedWattsSaved >= 0.1 else { return nil }
        return String(format: "~%.1f W", estimatedWattsSaved)
    }
}

/// Raw snapshot of Mac hardware power settings used to generate contextual advice.
public struct SystemPowerState: Sendable, Equatable {
    /// Primary built-in display brightness in 0.0...1.0, if readable.
    public let displayBrightness: Double?
    public let bluetoothPowered: Bool?
    public let bluetoothConnectedDevices: [String]
    public let wifiPowered: Bool?
    public let wifiConnected: Bool
    public let lowPowerModeEnabled: Bool
    public let darkModeEnabled: Bool

    public init(
        displayBrightness: Double? = nil,
        bluetoothPowered: Bool? = nil,
        bluetoothConnectedDevices: [String] = [],
        wifiPowered: Bool? = nil,
        wifiConnected: Bool = false,
        lowPowerModeEnabled: Bool = false,
        darkModeEnabled: Bool = false
    ) {
        self.displayBrightness = displayBrightness
        self.bluetoothPowered = bluetoothPowered
        self.bluetoothConnectedDevices = bluetoothConnectedDevices
        self.wifiPowered = wifiPowered
        self.wifiConnected = wifiConnected
        self.lowPowerModeEnabled = lowPowerModeEnabled
        self.darkModeEnabled = darkModeEnabled
    }
}
