import Foundation

/// Groups per-PID network traffic under parent macOS applications, tracks session totals & per-app baselines,
/// and detects abnormal outbound data flows (sustained background uploads, sudden spikes, asymmetric exfiltration).
public final class OutboundAnomalyDetector: @unchecked Sendable {
    public struct Thresholds: Sendable {
        /// Sustained background outbound rate (bytes/s) to trigger a watch/alert.
        public var sustainedOutBytesPerSec: Double = 150 * 1024        // 150 Ko/s
        /// Duration (seconds) a sustained background upload must persist before firing an alert.
        public var sustainedDurationSeconds: TimeInterval = 30
        /// Immediate outbound burst rate (bytes/s) for a non-frontmost process to trigger an alert.
        public var burstOutBytesPerSec: Double = 1_500 * 1024          // 1.5 Mo/s
        /// Minimum session upload volume (bytes) before flagging high upload-to-download asymmetry.
        public var asymmetryMinBytes: UInt64 = 10 * 1024 * 1024        // 10 Mo
        /// Upload share of total traffic (`out / (in + out)`) considered suspiciously asymmetric.
        public var asymmetryUploadRatio: Double = 0.80
        /// Alert cooldown per item (seconds) to avoid notification spam.
        public var alertCooldownSeconds: TimeInterval = 900            // 15 min

        public init() {}
    }

    private struct AppHistory {
        var sessionBytesIn: UInt64 = 0
        var sessionBytesOut: UInt64 = 0
        var emaOutBytesPerSec: Double = 0
        var observations: Int = 0
        var sustainedUploadStart: Date?
        var lastAlertedAt: Date?
        var lastSeenAt: Date = Date()
    }

    private let lock = NSLock()
    private let safetyGuard: SafetyGuard
    private let thresholds: Thresholds

    private var previousByPID: [Int32: RawNetworkSample] = [:]
    private var historyByID: [String: AppHistory] = [:]

    /// macOS internal networking daemons that legitimately shuttle local/system traffic.
    private static let ignoredSystemDaemons: Set<String> = [
        "mDNSResponder",
        "kernel_task",
        "launchd",
        "configd",
        "airportd",
        "wifip2pd",
        "wifivelocityd",
        "symptomsd",
        "nesessionmanager",
        "nesessionmanage",
        "netbiosd",
        "timed",
        "apsd"
    ]

    public init(
        safetyGuard: SafetyGuard = SafetyGuard(),
        thresholds: Thresholds = Thresholds()
    ) {
        self.safetyGuard = safetyGuard
        self.thresholds = thresholds
    }

    public func resetSession() {
        lock.lock()
        defer { lock.unlock() }
        previousByPID.removeAll()
        historyByID.removeAll()
    }

    /// Seeds the raw PID byte counters at t=0 (e.g. before a 2-second aligned background check)
    /// without mutating per-app histories or resetting sustained-upload timers.
    public func seedBaseline(networkSamples: [RawNetworkSample]) {
        lock.lock()
        defer { lock.unlock() }
        previousByPID = Dictionary(networkSamples.map { ($0.pid, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    /// Processes a new `nettop` snapshot alongside running apps & process tree samples,
    /// returning the grouped live flow snapshot and any newly triggered outbound anomaly alerts.
    public func analyze(
        networkSamples: [RawNetworkSample],
        processSamples: [RawProcessSample],
        runningApps: [RunningAppInfo],
        trustedIDs: Set<String>,
        frozenIDs: Set<String>,
        now: Date = Date()
    ) -> (snapshot: NetworkFlowSnapshot, alerts: [OutboundFlowAlert]) {
        lock.lock()
        defer { lock.unlock() }

        let prevByPID = previousByPID
        previousByPID = Dictionary(networkSamples.map { ($0.pid, $0) }, uniquingKeysWith: { _, latest in latest })

        let appByPID: [Int32: RunningAppInfo] = Dictionary(
            runningApps.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let bundleEntries: [(prefix: String, app: RunningAppInfo)] = runningApps
            .compactMap { app -> (String, RunningAppInfo)? in
                guard let path = app.bundlePath, !path.isEmpty else { return nil }
                return (path.hasSuffix("/") ? path : path + "/", app)
            }
            .sorted { $0.0.count > $1.0.count }
        let safariApp = runningApps.first { $0.bundleIdentifier == "com.apple.Safari" }
        let procByPID: [Int32: RawProcessSample] = Dictionary(
            processSamples.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        struct FlowBucket {
            let id: String
            let displayName: String
            let bundleIdentifier: String?
            let bundlePath: String?
            let primaryPID: Int32
            var pids: [Int32]
            let kind: ProcessKind
            let isFrontmost: Bool
            let isProtected: Bool
            var deltaIn: UInt64 = 0
            var deltaOut: UInt64 = 0
            var rateIn: Double = 0
            var rateOut: Double = 0
            var lifetimeIn: UInt64 = 0
            var lifetimeOut: UInt64 = 0
        }

        var buckets: [String: FlowBucket] = [:]

        for sample in networkSamples {
            let procSample = procByPID[sample.pid]
            let ownerApp = resolveOwningApp(
                pid: sample.pid,
                sampleName: sample.processName,
                procSample: procSample,
                appByPID: appByPID,
                bundleEntries: bundleEntries,
                procByPID: procByPID,
                safariApp: safariApp
            )

            // Compute delta since previous scan (ignoring stale > 120s post-sleep gaps).
            var dIn: UInt64 = 0
            var dOut: UInt64 = 0
            var rIn: Double = 0
            var rOut: Double = 0

            if let prev = prevByPID[sample.pid] {
                let dt = sample.timestamp.timeIntervalSince(prev.timestamp)
                if dt >= 0.3 && dt <= 120.0 {
                    dIn = sample.bytesIn >= prev.bytesIn ? (sample.bytesIn - prev.bytesIn) : 0
                    dOut = sample.bytesOut >= prev.bytesOut ? (sample.bytesOut - prev.bytesOut) : 0
                    rIn = Double(dIn) / dt
                    rOut = Double(dOut) / dt
                }
            }

            if let app = ownerApp {
                let isProtected = safetyGuard.isProtectedApp(pid: app.pid, bundleIdentifier: app.bundleIdentifier, name: app.name)
                if isProtected && rOut < thresholds.burstOutBytesPerSec {
                    continue
                }
                let kind: ProcessKind = app.isRegularApp ? .application : .background
                let key = app.bundleIdentifier ?? "netapp:\(app.pid)"

                if var bucket = buckets[key] {
                    if !bucket.pids.contains(sample.pid) { bucket.pids.append(sample.pid) }
                    bucket.deltaIn &+= dIn
                    bucket.deltaOut &+= dOut
                    bucket.rateIn += rIn
                    bucket.rateOut += rOut
                    bucket.lifetimeIn &+= sample.bytesIn
                    bucket.lifetimeOut &+= sample.bytesOut
                    buckets[key] = bucket
                } else {
                    buckets[key] = FlowBucket(
                        id: key,
                        displayName: app.name,
                        bundleIdentifier: app.bundleIdentifier,
                        bundlePath: app.bundlePath,
                        primaryPID: app.pid,
                        pids: app.pid == sample.pid ? [sample.pid] : [app.pid, sample.pid],
                        kind: kind,
                        isFrontmost: app.isActive,
                        isProtected: isProtected,
                        deltaIn: dIn,
                        deltaOut: dOut,
                        rateIn: rIn,
                        rateOut: rOut,
                        lifetimeIn: sample.bytesIn,
                        lifetimeOut: sample.bytesOut
                    )
                }
            } else {
                let resolvedName = procSample?.name ?? sample.processName
                if Self.ignoredSystemDaemons.contains(resolvedName) || Self.ignoredSystemDaemons.contains(sample.processName) {
                    continue
                }
                let isProtected = safetyGuard.isProtectedBackgroundProcess(
                    pid: sample.pid,
                    name: resolvedName,
                    executablePath: procSample?.executablePath
                )
                let key = "bg:\(resolvedName)"

                if var bucket = buckets[key] {
                    if !bucket.pids.contains(sample.pid) { bucket.pids.append(sample.pid) }
                    bucket.deltaIn &+= dIn
                    bucket.deltaOut &+= dOut
                    bucket.rateIn += rIn
                    bucket.rateOut += rOut
                    bucket.lifetimeIn &+= sample.bytesIn
                    bucket.lifetimeOut &+= sample.bytesOut
                    buckets[key] = bucket
                } else {
                    buckets[key] = FlowBucket(
                        id: key,
                        displayName: resolvedName,
                        bundleIdentifier: nil,
                        bundlePath: procSample?.executablePath,
                        primaryPID: sample.pid,
                        pids: [sample.pid],
                        kind: .background,
                        isFrontmost: false,
                        isProtected: isProtected,
                        deltaIn: dIn,
                        deltaOut: dOut,
                        rateIn: rIn,
                        rateOut: rOut,
                        lifetimeIn: sample.bytesIn,
                        lifetimeOut: sample.bytesOut
                    )
                }
            }
        }

        // Evaluate anomaly status, update session histories & rolling baselines.
        var items: [AppNetworkFlowItem] = []
        var newAlerts: [OutboundFlowAlert] = []
        var totalInRate = 0.0
        var totalOutRate = 0.0
        var totalSessionIn: UInt64 = 0
        var totalSessionOut: UInt64 = 0
        var alertCount = 0
        var watchCount = 0

        for bucket in buckets.values {
            var hist = historyByID[bucket.id] ?? AppHistory(lastSeenAt: now)
            hist.lastSeenAt = now
            hist.sessionBytesIn &+= bucket.deltaIn
            hist.sessionBytesOut &+= bucket.deltaOut

            let baseline = hist.emaOutBytesPerSec
            let obsCount = hist.observations

            // Update baseline EMA after scoring (so a spike is measured against prior normal behavior).
            if obsCount == 0 {
                hist.emaOutBytesPerSec = bucket.rateOut
            } else {
                hist.emaOutBytesPerSec = 0.88 * hist.emaOutBytesPerSec + 0.12 * bucket.rateOut
            }
            hist.observations += 1

            let isTrusted = trustedIDs.contains(bucket.id)
            let isFrozen = frozenIDs.contains(bucket.id)

            // Keep only items that have actual activity or meaningful session/lifetime transfer.
            let isVisible = bucket.rateIn >= 512
                || bucket.rateOut >= 512
                || hist.sessionBytesIn >= 16 * 1024
                || hist.sessionBytesOut >= 16 * 1024
                || bucket.lifetimeOut >= 256 * 1024
            guard isVisible else {
                historyByID[bucket.id] = hist
                continue
            }

            // Sustained background upload timer
            let isSustainedCandidate = !bucket.isFrontmost && !isFrozen && bucket.rateOut >= thresholds.sustainedOutBytesPerSec
            if isSustainedCandidate {
                if hist.sustainedUploadStart == nil {
                    hist.sustainedUploadStart = now
                }
            } else {
                hist.sustainedUploadStart = nil
            }

            // Anomaly classification
            var level: NetworkAnomalyLevel = .normal
            var reason: String? = nil

            if !isTrusted && !isFrozen {
                let sustainedSecs = hist.sustainedUploadStart.map { now.timeIntervalSince($0) } ?? 0

                if !bucket.isFrontmost && bucket.rateOut >= thresholds.burstOutBytesPerSec {
                    level = .alert
                    reason = "Pic d’envoi en arrière-plan (\(AppNetworkFlowItem.formatRate(bucket.rateOut)))"
                } else if isSustainedCandidate && sustainedSecs >= thresholds.sustainedDurationSeconds {
                    level = .alert
                    let secs = Int(sustainedSecs.rounded())
                    reason = "Upload soutenu en arrière-plan (\(AppNetworkFlowItem.formatRate(bucket.rateOut)) · \(secs)s)"
                } else if obsCount >= 8 && baseline >= 4_096 && bucket.rateOut >= max(baseline * 6.0, 250 * 1024) && !bucket.isFrontmost {
                    level = .alert
                    let mult = Int((bucket.rateOut / max(baseline, 1)).rounded())
                    reason = "Pic sortant inhabituel (×\(mult) vs habitude)"
                } else if hist.sessionBytesOut >= thresholds.asymmetryMinBytes && bucket.rateOut >= 25 * 1024 {
                    let totalSess = Double(hist.sessionBytesIn + hist.sessionBytesOut)
                    let uploadRatio = totalSess > 0 ? Double(hist.sessionBytesOut) / totalSess : 0
                    if uploadRatio >= thresholds.asymmetryUploadRatio {
                        let pct = Int((uploadRatio * 100.0).rounded())
                        level = bucket.isFrontmost ? .watch : .alert
                        reason = "Flux majoritairement sortant (\(pct)% ↑ · \(AppNetworkFlowItem.formatBytes(hist.sessionBytesOut)))"
                    }
                } else if bucket.kind == .background && !bucket.isProtected && bucket.rateOut >= 60 * 1024 {
                    level = .watch
                    reason = "Processus de fond actif en envoi (\(AppNetworkFlowItem.formatRate(bucket.rateOut)))"
                } else if isSustainedCandidate {
                    level = .watch
                    reason = "Envoi en arrière-plan en cours…"
                }
            }

            if level == .alert {
                alertCount += 1
                let canNotify: Bool
                if let last = hist.lastAlertedAt {
                    canNotify = now.timeIntervalSince(last) >= thresholds.alertCooldownSeconds
                } else {
                    canNotify = true
                }
                if canNotify, let reason {
                    hist.lastAlertedAt = now
                    newAlerts.append(
                        OutboundFlowAlert(
                            itemID: bucket.id,
                            displayName: bucket.displayName,
                            bytesOutPerSec: bucket.rateOut,
                            sessionBytesOut: hist.sessionBytesOut,
                            reason: reason
                        )
                    )
                }
            } else if level == .watch {
                watchCount += 1
            }

            historyByID[bucket.id] = hist
            totalInRate += bucket.rateIn
            totalOutRate += bucket.rateOut
            totalSessionIn &+= hist.sessionBytesIn
            totalSessionOut &+= hist.sessionBytesOut

            items.append(
                AppNetworkFlowItem(
                    id: bucket.id,
                    displayName: bucket.displayName,
                    bundleIdentifier: bucket.bundleIdentifier,
                    bundlePath: bucket.bundlePath,
                    primaryPID: bucket.primaryPID,
                    allPIDs: bucket.pids,
                    kind: bucket.kind,
                    bytesInPerSec: bucket.rateIn,
                    bytesOutPerSec: bucket.rateOut,
                    sessionBytesIn: hist.sessionBytesIn,
                    sessionBytesOut: hist.sessionBytesOut,
                    isFrontmost: bucket.isFrontmost,
                    isProtected: bucket.isProtected,
                    isTrusted: isTrusted,
                    anomalyLevel: level,
                    anomalyReason: reason
                )
            )
        }

        // Prune stale history entries inactive for > 2 hours so memory stays bounded over weeks of uptime.
        if historyByID.count > 120 {
            let cutoff = now.addingTimeInterval(-7_200)
            historyByID = historyByID.filter { $0.value.lastSeenAt >= cutoff }
        }

        // Sort: alerts first, then watch, then highest outbound rate, then highest session outbound volume.
        items.sort { lhs, rhs in
            if lhs.anomalyLevel != rhs.anomalyLevel {
                return lhs.anomalyLevel > rhs.anomalyLevel
            }
            if abs(lhs.bytesOutPerSec - rhs.bytesOutPerSec) > 512 {
                return lhs.bytesOutPerSec > rhs.bytesOutPerSec
            }
            if lhs.sessionBytesOut != rhs.sessionBytesOut {
                return lhs.sessionBytesOut > rhs.sessionBytesOut
            }
            return lhs.bytesInPerSec > rhs.bytesInPerSec
        }

        let snapshot = NetworkFlowSnapshot(
            items: items,
            totalInPerSec: totalInRate,
            totalOutPerSec: totalOutRate,
            totalSessionIn: totalSessionIn,
            totalSessionOut: totalSessionOut,
            alertCount: alertCount,
            watchCount: watchCount,
            timestamp: now
        )
        return (snapshot, newAlerts)
    }

    // MARK: - Helpers

    private func resolveOwningApp(
        pid: Int32,
        sampleName: String,
        procSample: RawProcessSample?,
        appByPID: [Int32: RunningAppInfo],
        bundleEntries: [(prefix: String, app: RunningAppInfo)],
        procByPID: [Int32: RawProcessSample],
        safariApp: RunningAppInfo?
    ) -> RunningAppInfo? {
        if let app = appByPID[pid] {
            return app
        }
        if let path = procSample?.executablePath {
            for entry in bundleEntries where path.hasPrefix(entry.prefix) {
                return entry.app
            }
            // Safari's actual network traffic runs inside macOS WebKit XPC services (ppid == 1).
            // Strictly exclude iOS Simulator runtimes (CoreSimulator).
            if let safariApp,
               !path.contains("CoreSimulator"),
               path.contains("/WebKit.framework/"),
               (path.contains("com.apple.WebKit.Networking") || path.contains("com.apple.WebKit.WebContent") || path.contains("com.apple.WebKit.GPU")) {
                return safariApp
            }
        } else if let safariApp,
                  (sampleName == "com.apple.WebKi" || sampleName.hasPrefix("com.apple.WebKit.Networking")) {
            return safariApp
        }
        var cursor = procSample?.ppid ?? 0
        var visited: Set<Int32> = [pid]
        for _ in 0..<10 {
            guard cursor > 1, !visited.contains(cursor) else { break }
            visited.insert(cursor)
            if let app = appByPID[cursor] {
                return app
            }
            guard let parent = procByPID[cursor] else { break }
            if let parentPath = parent.executablePath {
                for entry in bundleEntries where parentPath.hasPrefix(entry.prefix) {
                    return entry.app
                }
            }
            cursor = parent.ppid
        }
        return nil
    }
}
