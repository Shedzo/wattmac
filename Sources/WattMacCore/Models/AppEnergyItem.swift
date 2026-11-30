import Foundation

public enum ProcessKind: String, Sendable, Equatable, CaseIterable {
    case application
    case background
}

public enum EnergyImpactLevel: Int, Sendable, Comparable, Equatable {
    case low = 0
    case medium = 1
    case high = 2

    public static func < (lhs: EnergyImpactLevel, rhs: EnergyImpactLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .low: return "Faible"
        case .medium: return "Modéré"
        case .high: return "Élevé"
        }
    }
}

/// Raw low-level process measurement sampled at a point in time.
public struct RawProcessSample: Sendable, Equatable {
    public let pid: Int32
    public let ppid: Int32
    public let uid: UInt32
    public let name: String
    public let executablePath: String?
    /// Cumulative user + system CPU time in nanoseconds.
    public let cpuTimeNs: UInt64
    /// Cumulative package idle wakeups.
    public let idleWakeups: UInt64
    /// Cumulative disk read + write bytes.
    public let diskIOBytes: UInt64
    /// Resident physical memory footprint in bytes.
    public let memoryBytes: UInt64
    public let timestamp: Date

    public init(
        pid: Int32,
        ppid: Int32,
        uid: UInt32,
        name: String,
        executablePath: String? = nil,
        cpuTimeNs: UInt64,
        idleWakeups: UInt64,
        diskIOBytes: UInt64,
        memoryBytes: UInt64,
        timestamp: Date = Date()
    ) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.name = name
        self.executablePath = executablePath
        self.cpuTimeNs = cpuTimeNs
        self.idleWakeups = idleWakeups
        self.diskIOBytes = diskIOBytes
        self.memoryBytes = memoryBytes
        self.timestamp = timestamp
    }
}

/// Metadata for a running macOS GUI or accessory application (from NSWorkspace).
public struct RunningAppInfo: Sendable, Equatable {
    public let pid: Int32
    public let name: String
    public let bundleIdentifier: String?
    public let bundlePath: String?
    public let isActive: Bool
    public let isHidden: Bool
    public let isRegularApp: Bool

    public init(
        pid: Int32,
        name: String,
        bundleIdentifier: String?,
        bundlePath: String?,
        isActive: Bool,
        isHidden: Bool,
        isRegularApp: Bool
    ) {
        self.pid = pid
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.isActive = isActive
        self.isHidden = isHidden
        self.isRegularApp = isRegularApp
    }
}

/// Grouped application or background process with computed energy diagnostics.
public struct AppEnergyItem: Identifiable, Sendable, Equatable {
    /// Stable key: bundleIdentifier for apps, or "bg:<name>" for background processes.
    public let id: String
    public let displayName: String
    public let bundleIdentifier: String?
    public let bundlePath: String?
    public let primaryPID: Int32
    public let allPIDs: [Int32]
    public let kind: ProcessKind
    public let cpuPercent: Double
    public let wakeupsPerSec: Double
    public let diskBytesPerSec: Double
    public let memoryBytes: UInt64
    /// Composite energy score used for sorting and relative impact.
    public let energyScore: Double
    /// Share of measured active energy across all scanned items (0.0...1.0).
    public let energyShare: Double
    /// Share of total Mac power draw (0.0...1.0), relative to `battery.systemWatts`.
    public let percentOfTotalDraw: Double
    /// Estimated attributable power draw in Watts.
    public let estimatedWatts: Double
    public let impactLevel: EnergyImpactLevel
    public let preventsSleep: Bool
    public let isFrontmost: Bool
    public let isProtected: Bool

    public init(
        id: String,
        displayName: String,
        bundleIdentifier: String?,
        bundlePath: String?,
        primaryPID: Int32,
        allPIDs: [Int32],
        kind: ProcessKind,
        cpuPercent: Double,
        wakeupsPerSec: Double,
        diskBytesPerSec: Double,
        memoryBytes: UInt64,
        energyScore: Double,
        energyShare: Double,
        percentOfTotalDraw: Double = 0,
        estimatedWatts: Double,
        impactLevel: EnergyImpactLevel,
        preventsSleep: Bool,
        isFrontmost: Bool,
        isProtected: Bool
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.primaryPID = primaryPID
        self.allPIDs = allPIDs
        self.kind = kind
        self.cpuPercent = cpuPercent
        self.wakeupsPerSec = wakeupsPerSec
        self.diskBytesPerSec = diskBytesPerSec
        self.memoryBytes = memoryBytes
        self.energyScore = energyScore
        self.energyShare = energyShare
        self.percentOfTotalDraw = percentOfTotalDraw
        self.estimatedWatts = estimatedWatts
        self.impactLevel = impactLevel
        self.preventsSleep = preventsSleep
        self.isFrontmost = isFrontmost
        self.isProtected = isProtected
    }

    public var processCount: Int {
        allPIDs.count
    }

    public var formattedMemory: String {
        let mb = Double(memoryBytes) / (1024 * 1024)
        if mb >= 1024 {
            return String(format: "%.1f Go", mb / 1024)
        }
        return String(format: "%.0f Mo", mb)
    }

    public var formattedWatts: String {
        if estimatedWatts < 0.05 {
            return "<0.1 W"
        }
        return String(format: "%.1f W", estimatedWatts)
    }

    public var formattedPercentOfTotal: String {
        let pct = percentOfTotalDraw * 100.0
        if pct < 0.5 {
            return "<1%"
        }
        return "\(Int(pct.rounded()))%"
    }

    public var formattedCPU: String {
        if cpuPercent < 0.1 {
            return "0%"
        }
        if cpuPercent < 10 {
            return String(format: "%.1f%%", cpuPercent)
        }
        return String(format: "%.0f%%", cpuPercent)
    }
}
