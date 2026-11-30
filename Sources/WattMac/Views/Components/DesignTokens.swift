import SwiftUI
import WattMacCore

enum WattTheme {
    static let popoverWidth: CGFloat = 415
    static let popoverHeight: CGFloat = 605
    static let cardRadius: CGFloat = 12
    static let rowRadius: CGFloat = 9

    static func color(for watts: Double) -> Color {
        if watts >= 22 { return .red }
        if watts >= 11 { return .orange }
        return .green
    }

    static func color(for impact: EnergyImpactLevel) -> Color {
        switch impact {
        case .high: return .red
        case .medium: return .orange
        case .low: return .green
        }
    }

    static func batteryColor(for percentage: Int, state: PowerSourceState) -> Color {
        if state == .charging || state == .charged { return .green }
        if percentage <= 15 { return .red }
        if percentage <= 30 { return .orange }
        return .primary
    }
}
