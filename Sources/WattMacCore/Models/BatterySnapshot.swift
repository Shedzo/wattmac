import Foundation

public enum PowerSourceState: String, Sendable, Equatable {
    case battery
    case charging
    case charged
    case acPower
    case unknown
}

/// Instantaneous battery and system power telemetry collected from IOKit.
public struct BatterySnapshot: Sendable, Equatable {
    public let hasBattery: Bool
    public let percentage: Int
    public let state: PowerSourceState
    /// System or battery discharge power in Watts (always >= 0).
    public let systemWatts: Double
    /// Signed battery flow in Watts (< 0 discharging, > 0 charging).
    public let batteryFlowWatts: Double
    /// Remaining minutes (to empty on battery, or to full when charging), if known.
    public let timeRemainingMinutes: Int?
    /// Remaining stored battery energy in Watt-hours (Wh), if available.
    public let remainingWh: Double?
    /// Full-charge battery capacity in Watt-hours (Wh), if available.
    public let maxWh: Double?
    public let cycleCount: Int?
    public let healthPercentage: Int?
    public let temperatureCelsius: Double?
    public let timestamp: Date

    public init(
        hasBattery: Bool = true,
        percentage: Int = 0,
        state: PowerSourceState = .unknown,
        systemWatts: Double = 0,
        batteryFlowWatts: Double = 0,
        timeRemainingMinutes: Int? = nil,
        remainingWh: Double? = nil,
        maxWh: Double? = nil,
        cycleCount: Int? = nil,
        healthPercentage: Int? = nil,
        temperatureCelsius: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.hasBattery = hasBattery
        self.percentage = percentage
        self.state = state
        self.systemWatts = systemWatts
        self.batteryFlowWatts = batteryFlowWatts
        self.timeRemainingMinutes = timeRemainingMinutes
        self.remainingWh = remainingWh
        self.maxWh = maxWh
        self.cycleCount = cycleCount
        self.healthPercentage = healthPercentage
        self.temperatureCelsius = temperatureCelsius
        self.timestamp = timestamp
    }

    public static let unavailable = BatterySnapshot(
        hasBattery: false,
        percentage: 0,
        state: .acPower,
        systemWatts: 0
    )

    public var isOnBattery: Bool {
        state == .battery
    }

    public var formattedWatts: String {
        if systemWatts < 0.05 {
            return "— W"
        }
        return String(format: "%.1f W", systemWatts)
    }

    public var formattedTimeRemaining: String? {
        guard let minutes = timeRemainingMinutes, minutes > 0, minutes < 60 * 48 else {
            return nil
        }
        return Self.formatDuration(minutes: minutes)
    }

    /// Reference energy in Wh used to project autonomy gains.
    public var referenceEnergyWh: Double? {
        if let rem = remainingWh, rem > 0.5 {
            return rem
        }
        if let maxCap = maxWh, maxCap > 1.0 {
            let pct = max(Double(percentage) / 100.0, 0.15)
            return maxCap * pct
        }
        if isOnBattery, let mins = timeRemainingMinutes, mins > 0, systemWatts > 0.5 {
            return (Double(mins) / 60.0) * systemWatts
        }
        return nil
    }

    /// Full-charge battery capacity in Watt-hours (Wh), used to convert Watts into `%/min` and `%/h`.
    public var effectiveCapacityWh: Double? {
        guard hasBattery else { return nil }
        if let maxCap = maxWh, maxCap > 5.0 {
            return maxCap
        }
        if let rem = remainingWh, rem > 0.5, percentage >= 5 {
            return rem / (Double(percentage) / 100.0)
        }
        if isOnBattery, let mins = timeRemainingMinutes, mins > 0, systemWatts > 0.5, percentage >= 5 {
            return ((Double(mins) / 60.0) * systemWatts) / (Double(percentage) / 100.0)
        }
        return nil
    }

    /// Converts a power draw in Watts into battery percentage consumed per minute (`%/min`).
    /// Example: 14 W on a 70 Wh MacBook = 20 %/h = 0.33 %/min.
    public func percentPerMinute(forWatts watts: Double) -> Double? {
        guard let capWh = effectiveCapacityWh, capWh > 5.0 else { return nil }
        return (watts / capWh) * (100.0 / 60.0)
    }

    /// Converts a power draw in Watts into battery percentage consumed per hour (`%/h`).
    public func percentPerHour(forWatts watts: Double) -> Double? {
        guard let capWh = effectiveCapacityWh, capWh > 5.0 else { return nil }
        return (watts / capWh) * 100.0
    }

    /// Instantaneous system consumption expressed as battery `%/min` (always >= 0).
    public var systemPercentPerMinute: Double? {
        guard systemWatts >= 0.05 else { return nil }
        return percentPerMinute(forWatts: systemWatts)
    }

    /// Signed live battery charge/discharge rate in `%/min` (+ when charging, - when draining).
    public var batteryFlowPercentPerMinute: Double? {
        if state == .charging && batteryFlowWatts > 0.2 {
            return percentPerMinute(forWatts: batteryFlowWatts)
        }
        if state == .battery && systemWatts > 0.05 {
            return percentPerMinute(forWatts: systemWatts).map { -$0 }
        }
        return nil
    }

    public static func formatPercentPerMinute(_ rate: Double, signed: Bool = false) -> String {
        let absRate = abs(rate)
        let sign = signed ? (rate >= 0 ? "+" : "-") : ""
        if absRate < 0.0005 {
            return "0%/min"
        }
        if absRate < 0.01 {
            return "\(sign)<0.01%/min"
        }
        if absRate < 1.0 {
            return String(format: "%@%.2f%%/min", sign, absRate)
        }
        return String(format: "%@%.1f%%/min", sign, absRate)
    }

    public static func formatPercentPerHour(_ rate: Double) -> String {
        let absRate = abs(rate)
        if absRate < 0.5 {
            return "<1%/h"
        }
        return String(format: "%.0f%%/h", absRate)
    }

    /// Realistic active-use MacBook hardware floor (display backlight + SoC idle + RAM + Wi-Fi + macOS).
    /// Quitting user apps cannot reduce power below this floor while the screen stays on.
    public var estimatedIdleBaselineWatts: Double {
        guard systemWatts > 0.1 else { return 0 }
        return min(systemWatts * 0.55, 6.0)
    }

    /// Estimates extra minutes of autonomy gained by reducing load by `savingWatts`.
    /// Uses the Mac's learned hardware floor when available so projections adapt to each Mac.
    public func estimatedGainMinutes(savingWatts: Double, floorWattsOverride: Double? = nil) -> Int? {
        guard hasBattery, savingWatts >= 0.15, systemWatts >= 1.0 else { return nil }
        guard let refWh = referenceEnergyWh, refWh > 0.5 else { return nil }

        let learnedOrDefaultFloor = floorWattsOverride ?? max(4.8, estimatedIdleBaselineWatts)
        let floorWatts = max(1.8, min(learnedOrDefaultFloor, systemWatts))
        let currentWatts = max(floorWatts, systemWatts)
        let projectedWatts = max(floorWatts, currentWatts - savingWatts)
        guard projectedWatts < currentWatts - 0.1 else { return nil }

        let currentHours = refWh / currentWatts
        let projectedHours = refWh / projectedWatts
        let gainMinutes = Int(((projectedHours - currentHours) * 60.0).rounded())
        guard gainMinutes >= 1 else { return nil }
        return min(gainMinutes, 6 * 60)
    }

    public static func formatDuration(minutes: Int) -> String {
        let clamped = max(0, minutes)
        let hours = clamped / 60
        let mins = clamped % 60
        if hours > 0 {
            return "\(hours)h \(String(format: "%02d", mins))"
        }
        return "\(mins) min"
    }

    public static func formatGain(minutes: Int) -> String {
        "~+\(formatDuration(minutes: minutes))"
    }
}
