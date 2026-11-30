import Foundation

public enum BatteryHistorySource: String, Codable, Sendable, Equatable {
    case live   // High-resolution measurement captured directly by WattMac (includes real Watts)
    case pmset  // System power log entry imported from `pmset -g log` (fills the past 24h on first launch)
}

public enum BatteryHistoryEventKind: String, Codable, Sendable, Equatable {
    case sample
    case sleep
    case wake
    case darkWake
}

/// Single point in the rolling 24-hour battery history timeline.
public struct BatteryHistorySample: Identifiable, Codable, Sendable, Equatable {
    public var id: Double { timestamp.timeIntervalSince1970 }
    public let timestamp: Date
    public let percentage: Int
    /// System draw in Watts (known for `.live` samples; nil for `.pmset` seed entries).
    public let watts: Double?
    public let isCharging: Bool
    public let isPluggedIn: Bool
    public let eventKind: BatteryHistoryEventKind
    public let source: BatteryHistorySource

    public init(
        timestamp: Date,
        percentage: Int,
        watts: Double? = nil,
        isCharging: Bool,
        isPluggedIn: Bool,
        eventKind: BatteryHistoryEventKind = .sample,
        source: BatteryHistorySource = .live
    ) {
        self.timestamp = timestamp
        self.percentage = max(0, min(100, percentage))
        self.watts = watts
        self.isCharging = isCharging
        self.isPluggedIn = isPluggedIn
        self.eventKind = eventKind
        self.source = source
    }
}

/// Aggregated hourly bucket for the 24-bar macOS-style battery chart.
public struct HourlyBatteryBucket: Identifiable, Sendable, Equatable {
    public let id: Int // 0...23 (0 = 23h ago, 23 = current hour)
    public let hourStart: Date
    public let hourLabel: String
    public let avgPercentage: Int?
    public let percentDrained: Int
    public let percentCharged: Int
    public let avgWatts: Double?
    public let isChargingDominant: Bool
    public let hasData: Bool

    public init(
        id: Int,
        hourStart: Date,
        hourLabel: String,
        avgPercentage: Int?,
        percentDrained: Int,
        percentCharged: Int,
        avgWatts: Double?,
        isChargingDominant: Bool,
        hasData: Bool
    ) {
        self.id = id
        self.hourStart = hourStart
        self.hourLabel = hourLabel
        self.avgPercentage = avgPercentage
        self.percentDrained = percentDrained
        self.percentCharged = percentCharged
        self.avgWatts = avgWatts
        self.isChargingDominant = isChargingDominant
        self.hasData = hasData
    }
}

/// Complete 24-hour battery analytics snapshot ready for rendering.
public struct BatteryHistory24hSummary: Sendable, Equatable {
    public let windowStart: Date
    public let windowEnd: Date
    public let samples: [BatteryHistorySample]
    public let hourlyBuckets: [HourlyBatteryBucket]
    /// Total battery percentage points consumed across all discharging periods in the last 24h.
    public let totalPercentDrained: Int
    /// Total battery percentage points recharged in the last 24h.
    public let totalPercentCharged: Int
    /// Battery percentage lost while the Mac was asleep (Sleep -> Wake on battery).
    public let sleepPercentDrained: Int
    /// Average active power draw in Watts (when `.live` Watt samples or battery Wh capacity allow computing it).
    public let averageWatts: Double?
    public let peakWatts: Double?
    /// Average drain speed on battery in `%/min`.
    public let averagePercentPerMinute: Double?
    public let onBatteryMinutes: Int
    public let onACMinutes: Int
    public let minPercentage: Int?
    public let maxPercentage: Int?
    public let liveSampleCount: Int
    public let pmsetSampleCount: Int

    public init(
        windowStart: Date = Date().addingTimeInterval(-86_400),
        windowEnd: Date = Date(),
        samples: [BatteryHistorySample] = [],
        hourlyBuckets: [HourlyBatteryBucket] = [],
        totalPercentDrained: Int = 0,
        totalPercentCharged: Int = 0,
        sleepPercentDrained: Int = 0,
        averageWatts: Double? = nil,
        peakWatts: Double? = nil,
        averagePercentPerMinute: Double? = nil,
        onBatteryMinutes: Int = 0,
        onACMinutes: Int = 0,
        minPercentage: Int? = nil,
        maxPercentage: Int? = nil,
        liveSampleCount: Int = 0,
        pmsetSampleCount: Int = 0
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        self.samples = samples
        self.hourlyBuckets = hourlyBuckets
        self.totalPercentDrained = totalPercentDrained
        self.totalPercentCharged = totalPercentCharged
        self.sleepPercentDrained = sleepPercentDrained
        self.averageWatts = averageWatts
        self.peakWatts = peakWatts
        self.averagePercentPerMinute = averagePercentPerMinute
        self.onBatteryMinutes = onBatteryMinutes
        self.onACMinutes = onACMinutes
        self.minPercentage = minPercentage
        self.maxPercentage = maxPercentage
        self.liveSampleCount = liveSampleCount
        self.pmsetSampleCount = pmsetSampleCount
    }

    public static let empty = BatteryHistory24hSummary()
}
