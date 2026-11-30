import Foundation

/// Groups child/helper processes under their owning macOS application (regular OR accessory/background)
/// and estimates each item's power draw using a workload-bounded physical model so idle processes
/// never claim screen/hardware baseline watts.
public struct EnergyScorer: Sendable {
    private let safetyGuard: SafetyGuard

    public init(safetyGuard: SafetyGuard = SafetyGuard()) {
        self.safetyGuard = safetyGuard
    }

    public func computeItems(
        previousSamples: [Int32: RawProcessSample],
        currentSamples: [RawProcessSample],
        runningApps: [RunningAppInfo],
        sleepAssertionPIDs: Set<Int32>,
        battery: BatterySnapshot,
        learnedParams: LearnedPowerParameters = .physicalDefaults,
        hardwareFloorOverride: Double? = nil,
        frozenIDs: Set<String> = []
    ) -> [AppEnergyItem] {
        // Track regular GUI apps + third-party accessory/background apps (Docker, OneDrive, Dropbox, etc.).
        let trackedApps = runningApps.filter { app in
            if app.isRegularApp {
                return !safetyGuard.isProtectedApp(pid: app.pid, bundleIdentifier: app.bundleIdentifier, name: app.name)
            } else {
                return !safetyGuard.isProtectedAccessoryApp(
                    pid: app.pid,
                    bundleIdentifier: app.bundleIdentifier,
                    name: app.name,
                    bundlePath: app.bundlePath
                )
            }
        }

        let protectedApps = runningApps.filter { app in
            if app.isRegularApp {
                return safetyGuard.isProtectedApp(pid: app.pid, bundleIdentifier: app.bundleIdentifier, name: app.name)
            } else {
                return safetyGuard.isProtectedAccessoryApp(
                    pid: app.pid,
                    bundleIdentifier: app.bundleIdentifier,
                    name: app.name,
                    bundlePath: app.bundlePath
                )
            }
        }

        let allKnownApps = trackedApps + protectedApps
        let protectedPIDs = Set(protectedApps.map(\.pid))

        let appByPID: [Int32: RunningAppInfo] = Dictionary(
            allKnownApps.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let bundleEntries: [(prefix: String, app: RunningAppInfo)] = allKnownApps
            .compactMap { app -> (String, RunningAppInfo)? in
                guard let path = app.bundlePath, !path.isEmpty else { return nil }
                let normalized = path.hasSuffix("/") ? path : path + "/"
                return (normalized, app)
            }
            .sorted { $0.0.count > $1.0.count }

        let safariApp = allKnownApps.first { $0.bundleIdentifier == "com.apple.Safari" }
        let sampleByPID: [Int32: RawProcessSample] = Dictionary(
            uniqueKeysWithValues: currentSamples.map { ($0.pid, $0) }
        )

        struct GroupBucket {
            let id: String
            let displayName: String
            let bundleIdentifier: String?
            let bundlePath: String?
            var primaryPID: Int32
            var pids: [Int32]
            let kind: ProcessKind
            let isAppBundle: Bool
            var cpuPercent: Double = 0
            var wakeupsPerSec: Double = 0
            var diskBytesPerSec: Double = 0
            var memoryBytes: UInt64 = 0
            var preventsSleep: Bool = false
            var isFrontmost: Bool = false
            var isProtected: Bool = false
        }

        var buckets: [String: GroupBucket] = [:]

        // Seed all non-protected regular GUI apps so even currently idle open apps appear.
        for app in trackedApps where app.isRegularApp {
            let key = app.bundleIdentifier ?? "app:\(app.pid)"
            buckets[key] = GroupBucket(
                id: key,
                displayName: app.name,
                bundleIdentifier: app.bundleIdentifier,
                bundlePath: app.bundlePath,
                primaryPID: app.pid,
                pids: [app.pid],
                kind: .application,
                isAppBundle: true,
                preventsSleep: sleepAssertionPIDs.contains(app.pid),
                isFrontmost: app.isActive,
                isProtected: false
            )
        }

        // Aggregate all user processes before filtering so accumulated small background workers count together.
        for sample in currentSamples {
            let metrics = computeDeltas(previous: previousSamples[sample.pid], current: sample)
            let holdsSleepAssertion = sleepAssertionPIDs.contains(sample.pid)

            if let ownerApp = resolveOwningApp(
                for: sample,
                appByPID: appByPID,
                bundleEntries: bundleEntries,
                sampleByPID: sampleByPID,
                safariApp: safariApp
            ) {
                if protectedPIDs.contains(ownerApp.pid) {
                    continue
                }

                let kind: ProcessKind = ownerApp.isRegularApp ? .application : .background
                let key = ownerApp.bundleIdentifier ?? (ownerApp.isRegularApp ? "app:\(ownerApp.pid)" : "bgapp:\(ownerApp.pid)")

                if var bucket = buckets[key] {
                    if !bucket.pids.contains(sample.pid) {
                        bucket.pids.append(sample.pid)
                    }
                    bucket.cpuPercent += metrics.cpuPercent
                    bucket.wakeupsPerSec += metrics.wakeupsPerSec
                    bucket.diskBytesPerSec += metrics.diskBytesPerSec
                    bucket.memoryBytes &+= sample.memoryBytes
                    bucket.preventsSleep = bucket.preventsSleep || holdsSleepAssertion
                    buckets[key] = bucket
                } else {
                    buckets[key] = GroupBucket(
                        id: key,
                        displayName: ownerApp.name,
                        bundleIdentifier: ownerApp.bundleIdentifier,
                        bundlePath: ownerApp.bundlePath,
                        primaryPID: ownerApp.pid,
                        pids: ownerApp.pid == sample.pid ? [sample.pid] : [ownerApp.pid, sample.pid],
                        kind: kind,
                        isAppBundle: true,
                        cpuPercent: metrics.cpuPercent,
                        wakeupsPerSec: metrics.wakeupsPerSec,
                        diskBytesPerSec: metrics.diskBytesPerSec,
                        memoryBytes: sample.memoryBytes,
                        preventsSleep: holdsSleepAssertion || sleepAssertionPIDs.contains(ownerApp.pid),
                        isFrontmost: false,
                        isProtected: false
                    )
                }
            } else {
                if safetyGuard.isProtectedBackgroundProcess(
                    pid: sample.pid,
                    name: sample.name,
                    executablePath: sample.executablePath
                ) {
                    continue
                }

                let key = "bg:\(sample.name)"
                if var bucket = buckets[key] {
                    bucket.pids.append(sample.pid)
                    bucket.cpuPercent += metrics.cpuPercent
                    bucket.wakeupsPerSec += metrics.wakeupsPerSec
                    bucket.diskBytesPerSec += metrics.diskBytesPerSec
                    bucket.memoryBytes &+= sample.memoryBytes
                    bucket.preventsSleep = bucket.preventsSleep || holdsSleepAssertion
                    buckets[key] = bucket
                } else {
                    buckets[key] = GroupBucket(
                        id: key,
                        displayName: sample.name,
                        bundleIdentifier: nil,
                        bundlePath: sample.executablePath,
                        primaryPID: sample.pid,
                        pids: [sample.pid],
                        kind: .background,
                        isAppBundle: false,
                        cpuPercent: metrics.cpuPercent,
                        wakeupsPerSec: metrics.wakeupsPerSec,
                        diskBytesPerSec: metrics.diskBytesPerSec,
                        memoryBytes: sample.memoryBytes,
                        preventsSleep: holdsSleepAssertion,
                        isFrontmost: false,
                        isProtected: false
                    )
                }
            }
        }

        // Filter background buckets AFTER aggregation: keep genuinely active or memory-heavy background drains,
        // filtering out completely dormant tiny daemons so the list stays focused and actionable.
        let filteredBuckets = buckets.values.filter { bucket in
            if bucket.kind == .application {
                return true
            }
            // Always keep frozen background processes visible so the user can resume them in 1 click.
            if frozenIDs.contains(bucket.id) {
                return true
            }
            if bucket.preventsSleep {
                return true
            }
            let hasRealActivity = bucket.cpuPercent >= 0.35
                || bucket.wakeupsPerSec >= 12.0
                || bucket.diskBytesPerSec >= 200_000
            let isHeavyResident = bucket.memoryBytes >= 80 * 1024 * 1024
                && (bucket.cpuPercent >= 0.1 || bucket.wakeupsPerSec >= 3.0 || bucket.isAppBundle)
            let isMultiProcessDrain = bucket.pids.count >= 2
                && (bucket.cpuPercent >= 0.25 || bucket.wakeupsPerSec >= 8.0 || bucket.memoryBytes >= 50 * 1024 * 1024)
            return hasRealActivity || isHeavyResident || isMultiProcessDrain
        }

        // Adaptive workload-based power model calibrated to this Mac's learned parameters
        // + causally learned per-app hidden GPU/Media/Camera overhead.
        struct ScoredEntry {
            let bucket: GroupBucket
            let score: Double
            let physicalWatts: Double
        }

        let cpuCoeff = learnedParams.wCpuPerCore / 100.0
        let wakeupCoeff = learnedParams.wWakeupsPerK / 1000.0
        let diskCoeff = learnedParams.wDiskPer100MB / 100.0

        let scoredEntries: [ScoredEntry] = filteredBuckets.map { bucket in
            let cpuWatts = bucket.cpuPercent * cpuCoeff
            let wakeupWatts = bucket.wakeupsPerSec * wakeupCoeff
            let diskWatts = (bucket.diskBytesPerSec / (1024.0 * 1024.0)) * diskCoeff
            let memWatts = (Double(bucket.memoryBytes) / (1024.0 * 1024.0 * 1024.0)) * 0.04
            let isFrozen = frozenIDs.contains(bucket.id)
            let extraGPUWatts = isFrozen ? 0 : learnedParams.learnedExtraWatts(
                for: bucket.id,
                cpuPercent: bucket.cpuPercent,
                wakeupsPerSec: bucket.wakeupsPerSec
            )
            let rawWatts = isFrozen ? 0 : max(0, cpuWatts + wakeupWatts + diskWatts + memWatts + extraGPUWatts)

            let sleepSortBonus = bucket.preventsSleep ? 3.5 : 0.0
            let score = (rawWatts * 35.0) + sleepSortBonus + (Double(bucket.memoryBytes) / (1024.0 * 1024.0 * 1024.0)) * 0.2
            return ScoredEntry(bucket: bucket, score: score, physicalWatts: rawWatts)
        }

        let totalScoreSum = scoredEntries.reduce(0.0) { $0 + $1.score }
        let totalPhysicalWatts = scoredEntries.reduce(0.0) { $0 + $1.physicalWatts }

        // Never let estimated process power exceed actual measured Mac power minus hardware/OS floor.
        let scaleFactor: Double
        if battery.systemWatts > 0.2 {
            let floor = hardwareFloorOverride ?? battery.estimatedIdleBaselineWatts
            let maxSavableWatts = max(0, battery.systemWatts - min(floor, battery.systemWatts * 0.85))
            if totalPhysicalWatts > maxSavableWatts && totalPhysicalWatts > 0.001 {
                scaleFactor = maxSavableWatts / totalPhysicalWatts
            } else {
                scaleFactor = 1.0
            }
        } else {
            scaleFactor = 1.0
        }

        let items: [AppEnergyItem] = scoredEntries.map { entry in
            let share = totalScoreSum > 0.001 ? (entry.score / totalScoreSum) : 0
            let estWatts = entry.physicalWatts * scaleFactor

            let pctOfTotal: Double
            if battery.systemWatts > 0.1 {
                pctOfTotal = min(estWatts / battery.systemWatts, 0.90)
            } else {
                pctOfTotal = share
            }

            let level: EnergyImpactLevel
            if entry.bucket.cpuPercent >= 25 || entry.bucket.wakeupsPerSec >= 400 || estWatts >= 2.0 || pctOfTotal >= 0.18 {
                level = .high
            } else if entry.bucket.cpuPercent >= 5 || entry.bucket.wakeupsPerSec >= 100 || entry.bucket.preventsSleep || estWatts >= 0.5 || pctOfTotal >= 0.06 {
                level = .medium
            } else {
                level = .low
            }

            return AppEnergyItem(
                id: entry.bucket.id,
                displayName: entry.bucket.displayName,
                bundleIdentifier: entry.bucket.bundleIdentifier,
                bundlePath: entry.bucket.bundlePath,
                primaryPID: entry.bucket.primaryPID,
                allPIDs: entry.bucket.pids,
                kind: entry.bucket.kind,
                cpuPercent: entry.bucket.cpuPercent,
                wakeupsPerSec: entry.bucket.wakeupsPerSec,
                diskBytesPerSec: entry.bucket.diskBytesPerSec,
                memoryBytes: entry.bucket.memoryBytes,
                energyScore: entry.score,
                energyShare: share,
                percentOfTotalDraw: pctOfTotal,
                estimatedWatts: estWatts,
                impactLevel: level,
                preventsSleep: entry.bucket.preventsSleep,
                isFrontmost: entry.bucket.isFrontmost,
                isProtected: entry.bucket.isProtected
            )
        }

        return items.sorted { lhs, rhs in
            if abs(lhs.energyScore - rhs.energyScore) > 0.05 {
                return lhs.energyScore > rhs.energyScore
            }
            if lhs.memoryBytes != rhs.memoryBytes {
                return lhs.memoryBytes > rhs.memoryBytes
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    // MARK: - Helpers

    private struct DeltaMetrics {
        let cpuPercent: Double
        let wakeupsPerSec: Double
        let diskBytesPerSec: Double
    }

    private func computeDeltas(previous: RawProcessSample?, current: RawProcessSample) -> DeltaMetrics {
        guard let previous else {
            return DeltaMetrics(cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0)
        }
        let dt = current.timestamp.timeIntervalSince(previous.timestamp)
        guard dt >= 0.2 else {
            return DeltaMetrics(cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0)
        }

        let deltaCpu = current.cpuTimeNs >= previous.cpuTimeNs ? (current.cpuTimeNs - previous.cpuTimeNs) : 0
        let deltaWakeups = current.idleWakeups >= previous.idleWakeups ? (current.idleWakeups - previous.idleWakeups) : 0
        let deltaDisk = current.diskIOBytes >= previous.diskIOBytes ? (current.diskIOBytes - previous.diskIOBytes) : 0

        let cpuPercent = (Double(deltaCpu) / (dt * 1_000_000_000.0)) * 100.0
        let wakeupsPerSec = Double(deltaWakeups) / dt
        let diskBytesPerSec = Double(deltaDisk) / dt

        return DeltaMetrics(
            cpuPercent: min(cpuPercent, 1600.0),
            wakeupsPerSec: wakeupsPerSec,
            diskBytesPerSec: diskBytesPerSec
        )
    }

    private func resolveOwningApp(
        for sample: RawProcessSample,
        appByPID: [Int32: RunningAppInfo],
        bundleEntries: [(prefix: String, app: RunningAppInfo)],
        sampleByPID: [Int32: RawProcessSample],
        safariApp: RunningAppInfo?
    ) -> RunningAppInfo? {
        if let app = appByPID[sample.pid] {
            return app
        }

        if let path = sample.executablePath {
            for entry in bundleEntries where path.hasPrefix(entry.prefix) {
                return entry.app
            }
            // Safari runs tab rendering, video decode, and networking inside macOS WebKit XPC services (ppid == 1).
            // Attribute them to Safari (strictly excluding iOS CoreSimulator runtimes) so Safari's true energy shows accurately.
            if let safariApp,
               !path.contains("CoreSimulator"),
               path.contains("/WebKit.framework/"),
               (path.contains("com.apple.WebKit.WebContent")
                || path.contains("com.apple.WebKit.GPU")
                || path.contains("com.apple.WebKit.Networking")) {
                return safariApp
            }
        }

        var cursor = sample.ppid
        var visited: Set<Int32> = [sample.pid]
        for _ in 0..<12 {
            guard cursor > 1, !visited.contains(cursor) else { break }
            visited.insert(cursor)
            if let app = appByPID[cursor] {
                return app
            }
            guard let parentSample = sampleByPID[cursor] else { break }
            if let parentPath = parentSample.executablePath {
                for entry in bundleEntries where parentPath.hasPrefix(entry.prefix) {
                    return entry.app
                }
            }
            cursor = parentSample.ppid
        }

        return nil
    }
}
