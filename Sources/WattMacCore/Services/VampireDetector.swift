import Foundation

/// Event emitted when a background or non-frontmost process drains excessive battery for a sustained period.
public struct VampireAlert: Sendable, Equatable {
    public let itemID: String
    public let displayName: String
    public let estimatedWatts: Double
    public let durationSeconds: TimeInterval
    public let kind: ProcessKind

    public init(
        itemID: String,
        displayName: String,
        estimatedWatts: Double,
        durationSeconds: TimeInterval,
        kind: ProcessKind
    ) {
        self.itemID = itemID
        self.displayName = displayName
        self.estimatedWatts = estimatedWatts
        self.durationSeconds = durationSeconds
        self.kind = kind
    }
}

/// Tracks sustained high-power background drainers ("vampires") while on battery
/// with debounce & per-app cooldown so notifications are genuinely useful and never spammy.
public final class VampireDetector: @unchecked Sendable {
    public let wattsThreshold: Double
    public let cpuThreshold: Double
    public let sustainedDurationSeconds: TimeInterval
    public let cooldownSeconds: TimeInterval

    private let lock = NSLock()
    private var firstHighSeenAt: [String: Date] = [:]
    private var lastAlertedAt: [String: Date] = [:]

    public init(
        wattsThreshold: Double = 4.5,
        cpuThreshold: Double = 45.0,
        sustainedDurationSeconds: TimeInterval = 180,
        cooldownSeconds: TimeInterval = 1_200
    ) {
        self.wattsThreshold = wattsThreshold
        self.cpuThreshold = cpuThreshold
        self.sustainedDurationSeconds = sustainedDurationSeconds
        self.cooldownSeconds = cooldownSeconds
    }

    /// Evaluates current items and returns any newly triggered vampire alerts.
    public func evaluate(
        items: [AppEnergyItem],
        battery: BatterySnapshot,
        pinnedIDs: Set<String>,
        frozenIDs: Set<String>,
        now: Date = Date()
    ) -> [VampireAlert] {
        lock.lock()
        defer { lock.unlock() }

        // Only alert while actually discharging on battery.
        guard battery.isOnBattery else {
            firstHighSeenAt.removeAll()
            return []
        }

        var activeHighIDs: Set<String> = []
        var alerts: [VampireAlert] = []

        for item in items {
            // Skip frontmost app (user is actively using it), protected, pinned, or already frozen.
            if item.isFrontmost || item.isProtected || pinnedIDs.contains(item.id) || frozenIDs.contains(item.id) {
                continue
            }

            let isVampire = item.estimatedWatts >= wattsThreshold || item.cpuPercent >= cpuThreshold
            guard isVampire else { continue }

            activeHighIDs.insert(item.id)

            if let started = firstHighSeenAt[item.id] {
                let elapsed = now.timeIntervalSince(started)
                if elapsed >= sustainedDurationSeconds {
                    let canAlert: Bool
                    if let lastAlert = lastAlertedAt[item.id] {
                        canAlert = now.timeIntervalSince(lastAlert) >= cooldownSeconds
                    } else {
                        canAlert = true
                    }
                    if canAlert {
                        lastAlertedAt[item.id] = now
                        alerts.append(
                            VampireAlert(
                                itemID: item.id,
                                displayName: item.displayName,
                                estimatedWatts: item.estimatedWatts,
                                durationSeconds: elapsed,
                                kind: item.kind
                            )
                        )
                    }
                }
            } else {
                firstHighSeenAt[item.id] = now
            }
        }

        // Reset timers for items that calmed down.
        firstHighSeenAt = firstHighSeenAt.filter { activeHighIDs.contains($0.key) }
        return alerts
    }

    public func suppress(itemID: String, now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        lastAlertedAt[itemID] = now
        firstHighSeenAt.removeValue(forKey: itemID)
    }
}

/// Evaluates battery/AC transitions for Auto-Pilot preset switching.
public enum AutoPilotDecision: Equatable, Sendable {
    case switchToMaxBattery
    case switchToMaxPerformance
}

public struct AutoPilotEvaluator: Sendable {
    public let lowBatteryThreshold: Int

    public init(lowBatteryThreshold: Int = 20) {
        self.lowBatteryThreshold = lowBatteryThreshold
    }

    public func evaluate(
        previous: BatterySnapshot?,
        current: BatterySnapshot,
        autoLowBatteryEnabled: Bool,
        autoPlugInPerfEnabled: Bool,
        activePreset: SessionPreset?
    ) -> AutoPilotDecision? {
        guard current.hasBattery else { return nil }

        // Transition onto AC power -> restore Perf max if we were in Autonomie/Confort
        if autoPlugInPerfEnabled,
           let prev = previous,
           prev.isOnBattery && !current.isOnBattery,
           activePreset != .maxPerformance {
            return .switchToMaxPerformance
        }

        // Battery drops to or below threshold while discharging -> Autonomie max
        if autoLowBatteryEnabled,
           current.isOnBattery,
           current.percentage > 0 && current.percentage <= lowBatteryThreshold,
           activePreset != .maxBattery {
            let justCrossed = previous == nil
                || !previous!.isOnBattery
                || previous!.percentage > lowBatteryThreshold
            if justCrossed {
                return .switchToMaxBattery
            }
        }

        return nil
    }
}
