import Foundation

/// Quick session presets accessible directly under the header.
public enum SessionPreset: String, CaseIterable, Identifiable, Sendable, Equatable {
    case maxBattery
    case balanced
    case maxPerformance

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .maxBattery: return "Autonomie"
        case .balanced: return "Confort"
        case .maxPerformance: return "Perf max"
        }
    }

    public var symbolName: String {
        switch self {
        case .maxBattery: return "leaf.fill"
        case .balanced: return "dial.medium.fill"
        case .maxPerformance: return "bolt.fill"
        }
    }

    public var shortDescription: String {
        switch self {
        case .maxBattery: return "Écran 45% · sombre · radios inutiles coupées"
        case .balanced: return "Écran 65% · équilibre quotidien"
        case .maxPerformance: return "Restaure écran et radios · pleine puissance"
        }
    }

    public var targetBrightness: Double {
        switch self {
        case .maxBattery: return 0.45
        case .balanced: return 0.65
        case .maxPerformance: return 0.80
        }
    }
}

/// Summary of actions taken when applying a session preset.
public struct PresetApplyReport: Sendable, Equatable {
    public let preset: SessionPreset
    public let appliedActions: [String]
    public let suggestLowPowerToggle: Bool? // true = suggest enabling, false = suggest disabling, nil = already matches
    public let suggestCleanBackgroundOnly: Bool
    public let suggestCleanAllUnpinned: Bool

    public init(
        preset: SessionPreset,
        appliedActions: [String],
        suggestLowPowerToggle: Bool?,
        suggestCleanBackgroundOnly: Bool,
        suggestCleanAllUnpinned: Bool
    ) {
        self.preset = preset
        self.appliedActions = appliedActions
        self.suggestLowPowerToggle = suggestLowPowerToggle
        self.suggestCleanBackgroundOnly = suggestCleanBackgroundOnly
        self.suggestCleanAllUnpinned = suggestCleanAllUnpinned
    }

    public var summaryText: String {
        if appliedActions.isEmpty {
            return "Mode \(preset.title) actif"
        }
        return "\(preset.title) · " + appliedActions.joined(separator: " · ")
    }
}
