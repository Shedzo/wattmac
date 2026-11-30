import Foundation

/// Rolling 24-hour battery history store:
/// - Persists WattMac's high-resolution samples (`%`, `Watts`, charging state) in Application Support JSON.
/// - Seeds the past 24 hours on launch from macOS `/usr/bin/pmset -g log` (zero sudo!) so the chart is rich immediately.
public final class BatteryHistoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private let storageURL: URL?
    private var samples: [BatteryHistorySample] = []
    private var isDirty: Bool = false
    private var lastFlushDate: Date = .distantPast
    private var lastLiveSampleDate: Date = .distantPast
    private var lastLivePercentage: Int = -1
    private var lastLivePlugged: Bool?

    private static let windowSeconds: TimeInterval = 24 * 3600
    private static let minLiveIntervalSeconds: TimeInterval = 90
    private static let maxSamplesCap: Int = 1_200

    public init(storageURL: URL? = BatteryHistoryStore.defaultStorageURL()) {
        self.storageURL = storageURL
        loadFromDisk()
    }

    public static func defaultStorageURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("WattMac", isDirectory: true)
            .appendingPathComponent("battery-history-24h.json")
    }

    // MARK: - Live Recording

    /// Records a live WattMac measurement if >= 90s elapsed, OR immediately on `%` / power-source transitions.
    @discardableResult
    public func recordLiveSample(battery: BatterySnapshot, now: Date = Date()) -> Bool {
        guard battery.hasBattery else { return false }

        lock.lock()
        let isPlugged = (battery.state == .charging || battery.state == .charged || battery.state == .acPower)
        let isCharging = (battery.state == .charging)
        let percentageChanged = (lastLivePercentage != battery.percentage)
        let powerSourceChanged = (lastLivePlugged != nil && lastLivePlugged != isPlugged)
        let intervalElapsed = now.timeIntervalSince(lastLiveSampleDate) >= Self.minLiveIntervalSeconds

        guard percentageChanged || powerSourceChanged || intervalElapsed || samples.isEmpty else {
            lock.unlock()
            return false
        }

        let sample = BatteryHistorySample(
            timestamp: now,
            percentage: battery.percentage,
            watts: battery.systemWatts >= 0.1 ? battery.systemWatts : nil,
            isCharging: isCharging,
            isPluggedIn: isPlugged,
            eventKind: .sample,
            source: .live
        )

        samples.append(sample)
        lastLiveSampleDate = now
        lastLivePercentage = battery.percentage
        lastLivePlugged = isPlugged
        pruneLocked(now: now)
        isDirty = true

        let shouldFlush = now.timeIntervalSince(lastFlushDate) >= 240
        let snapshotToSave: [BatteryHistorySample]? = shouldFlush ? samples : nil
        if shouldFlush {
            isDirty = false
            lastFlushDate = now
        }
        lock.unlock()

        if let toSave = snapshotToSave {
            writeToDisk(toSave)
        }
        return true
    }

    public func flushToDisk() {
        lock.lock()
        guard isDirty else {
            lock.unlock()
            return
        }
        let copy = samples
        isDirty = false
        lastFlushDate = Date()
        lock.unlock()
        writeToDisk(copy)
    }

    // MARK: - System Log Seeding (`pmset -g log`, zero sudo)

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ newData: Data) {
            lock.lock()
            data = newData
            lock.unlock()
        }
        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return data
        }
    }

    /// Reads macOS `pmset -g log` once (off main thread, zero sudo, 4.5s timeout) and merges the past 24h
    /// of battery levels and sleep/wake events into the history without overwriting higher-resolution `.live` points.
    @discardableResult
    public func seedFromSystemPmsetLog(now: Date = Date()) -> Int {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "log"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return 0
        }

        // Drain stdout concurrently to prevent pipe buffer stalls on large multi-day logs.
        let outputBox = LockedDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.set(data)
            group.leave()
        }

        let exitSem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSem.signal() }
        if exitSem.wait(timeout: .now() + 4.5) == .timedOut {
            process.terminate()
            return 0
        }
        _ = group.wait(timeout: .now() + .milliseconds(400))

        guard process.terminationStatus == 0,
              let text = String(data: outputBox.get(), encoding: .utf8) else {
            return 0
        }

        return importPmsetLogOutput(text, now: now)
    }

    /// Pure, unit-testable `pmset -g log` parser and merger.
    @discardableResult
    public func importPmsetLogOutput(_ output: String, now: Date = Date()) -> Int {
        let parsed = Self.parsePmsetLog(output, now: now)
        guard !parsed.isEmpty else { return 0 }

        lock.lock()
        let liveTimestamps = samples.filter { $0.source == .live }.map(\.timestamp)
        let existingPmsetTimestamps = samples.filter { $0.source == .pmset }.map(\.timestamp)

        var added = 0
        for item in parsed {
            // Skip if a higher-resolution `.live` point already exists within 90s
            let nearLive = liveTimestamps.contains { abs($0.timeIntervalSince(item.timestamp)) < 90 }
            if nearLive { continue }
            // Skip near-duplicate pmset events (e.g. rapid DarkWake chatter within 45s with same charge)
            let nearPmset = existingPmsetTimestamps.contains { abs($0.timeIntervalSince(item.timestamp)) < 45 }
            if nearPmset { continue }

            samples.append(item)
            added += 1
        }

        if added > 0 {
            pruneLocked(now: now)
            isDirty = true
        }
        let toSave = added > 0 ? samples : nil
        if added > 0 {
            isDirty = false
            lastFlushDate = now
        }
        lock.unlock()

        if let toSave {
            writeToDisk(toSave)
        }
        return added
    }

    /// Parses lines like:
    /// `2026-11-30 11:48:37 +0100 Sleep  Entering Sleep state ... Using Batt (Charge:57%) 131 secs`
    /// `2026-11-29 13:37:30 +0100 Sleep  ... Using AC (Charge:90%) 900 secs`
    public static func parsePmsetLog(_ output: String, now: Date = Date()) -> [BatteryHistorySample] {
        let cutoff = now.addingTimeInterval(-windowSeconds)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        var results: [BatteryHistorySample] = []
        var lastTimestamp: Date = .distantPast
        var lastPercent: Int = -1
        var lastPlugged: Bool?
        var lastKind: BatteryHistoryEventKind?

        for rawLine in output.split(whereSeparator: \.isNewline) {
            // Fast pre-filter before any allocation
            guard rawLine.contains("Charge:") else { continue }
            guard rawLine.count >= 35 else { continue }

            let line = String(rawLine)
            let datePrefix = String(line.prefix(25))
            guard let date = formatter.date(from: datePrefix) else { continue }
            guard date >= cutoff && date <= now.addingTimeInterval(60) else { continue }

            guard let percent = extractChargePercent(from: line) else { continue }

            let lower = line.lowercased()
            let isPlugged = lower.contains("using ac")
            let isBatt = lower.contains("using batt")
            guard isPlugged || isBatt else { continue }

            let eventKind: BatteryHistoryEventKind
            let afterDate = line.dropFirst(26).trimmingCharacters(in: .whitespaces)
            if afterDate.hasPrefix("DarkWake") {
                eventKind = .darkWake
            } else if afterDate.hasPrefix("Wake") {
                eventKind = .wake
            } else if afterDate.hasPrefix("Sleep") {
                eventKind = .sleep
            } else {
                eventKind = .sample
            }

            // Deduplicate dense identical DarkWake/Sleep chatter while preserving real transitions & sleep markers
            let sameState = (percent == lastPercent && isPlugged == lastPlugged && eventKind == lastKind)
            if sameState && date.timeIntervalSince(lastTimestamp) < 180 {
                continue
            }

            // Detect charging vs plugged-full heuristic (refined further once chronological series is sorted)
            let isCharging = isPlugged && percent < 100

            results.append(
                BatteryHistorySample(
                    timestamp: date,
                    percentage: percent,
                    watts: nil,
                    isCharging: isCharging,
                    isPluggedIn: isPlugged,
                    eventKind: eventKind,
                    source: .pmset
                )
            )
            lastTimestamp = date
            lastPercent = percent
            lastPlugged = isPlugged
            lastKind = eventKind
        }

        return results.sorted { $0.timestamp < $1.timestamp }
    }

    private static func extractChargePercent(from line: String) -> Int? {
        guard let range = line.range(of: "Charge:") else { return nil }
        let tail = line[range.upperBound...].drop(while: { $0 == " " })
        var digits = ""
        for ch in tail {
            if ch.isNumber {
                digits.append(ch)
            } else {
                break
            }
        }
        guard let val = Int(digits), val >= 0, val <= 100 else { return nil }
        return val
    }

    // MARK: - 24h Summary & Hourly Buckets Analytics

    public func build24hSummary(now: Date = Date(), capacityWh: Double? = nil) -> BatteryHistory24hSummary {
        lock.lock()
        pruneLocked(now: now)
        let sorted = samples
        lock.unlock()

        return Self.computeSummary(samples: sorted, now: now, capacityWh: capacityWh)
    }

    public static func computeSummary(
        samples: [BatteryHistorySample],
        now: Date = Date(),
        capacityWh: Double? = nil
    ) -> BatteryHistory24hSummary {
        let windowEnd = now
        let windowStart = now.addingTimeInterval(-windowSeconds)
        let sorted = samples
            .filter { $0.timestamp >= windowStart && $0.timestamp <= windowEnd.addingTimeInterval(60) }
            .sorted { $0.timestamp < $1.timestamp }

        // Build 24 hourly buckets ending at the current clock hour.
        let cal = Calendar.current
        let currentHourStart = cal.dateInterval(of: .hour, for: windowEnd)?.start ?? windowEnd
        let hourFormatter = DateFormatter()
        hourFormatter.dateFormat = "HH'h'"

        var bucketSamples: [[BatteryHistorySample]] = Array(repeating: [], count: 24)
        for s in sorted {
            let hourOffset = Int(floor(s.timestamp.timeIntervalSince(currentHourStart) / 3600.0))
            // current hour (offset 0) -> bucket 23; previous hour (offset -1) -> bucket 22; ... offset -23 -> bucket 0
            let idx = 23 + hourOffset
            if idx >= 0 && idx < 24 {
                bucketSamples[idx].append(s)
            }
        }

        // Accumulate transitions across consecutive samples for totals, durations, sleep drain & per-hour deltas.
        var totalDrained = 0
        var totalCharged = 0
        var sleepDrained = 0
        var onBatterySeconds = 0.0
        var onACSeconds = 0.0
        var activeBatteryDrainPct = 0.0
        var activeBatterySeconds = 0.0

        var hourDrained = Array(repeating: 0, count: 24)
        var hourCharged = Array(repeating: 0, count: 24)

        for i in 1..<sorted.count {
            let prev = sorted[i - 1]
            let curr = sorted[i]
            let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
            guard dt > 0 && dt <= 10 * 3600 else { continue }

            let deltaPct = curr.percentage - prev.percentage
            let hourOffset = Int(floor(curr.timestamp.timeIntervalSince(currentHourStart) / 3600.0))
            let bIdx = 23 + hourOffset

            if deltaPct < 0 {
                let loss = abs(deltaPct)
                totalDrained += loss
                if bIdx >= 0 && bIdx < 24 {
                    hourDrained[bIdx] += loss
                }
                if prev.eventKind == .sleep && (curr.eventKind == .wake || curr.eventKind == .darkWake || curr.eventKind == .sleep) {
                    sleepDrained += loss
                } else if !prev.isPluggedIn && !curr.isPluggedIn {
                    activeBatteryDrainPct += Double(loss)
                }
            } else if deltaPct > 0 {
                totalCharged += deltaPct
                if bIdx >= 0 && bIdx < 24 {
                    hourCharged[bIdx] += deltaPct
                }
            }

            // Count active time (excluding deep sleep spans > 10 min starting from a `.sleep` event)
            let isSleepSpan = (prev.eventKind == .sleep && dt > 60)
            if !isSleepSpan {
                // Clamp single gap to 30 min so offline/shutdown time isn't miscounted as active screen-on time
                let activeDt = min(dt, 30 * 60)
                if prev.isPluggedIn && curr.isPluggedIn {
                    onACSeconds += activeDt
                } else if !prev.isPluggedIn {
                    onBatterySeconds += activeDt
                    activeBatterySeconds += activeDt
                }
            }
        }

        // Live Watt stats
        let liveWatts = sorted.compactMap { s -> Double? in
            guard let w = s.watts, w >= 0.2 else { return nil }
            return w
        }
        var avgWatts: Double? = liveWatts.isEmpty ? nil : (liveWatts.reduce(0, +) / Double(liveWatts.count))
        let peakWatts = liveWatts.max()

        // If no live Watt samples yet (fresh launch seeded from pmset), estimate avg Watts from active battery % drop & Wh!
        var avgPPM: Double? = nil
        if let aw = avgWatts, let cap = capacityWh, cap > 5.0 {
            avgPPM = (aw / cap) * (100.0 / 60.0)
        } else if activeBatterySeconds >= 300 && activeBatteryDrainPct >= 1 {
            let ppm = activeBatteryDrainPct / (activeBatterySeconds / 60.0)
            avgPPM = ppm
            if avgWatts == nil, let cap = capacityWh, cap > 5.0 {
                avgWatts = ppm * cap * 0.60 // (%/min) * Wh * 60 / 100
            }
        }

        // Finalize 24 hourly buckets
        var buckets: [HourlyBatteryBucket] = []
        buckets.reserveCapacity(24)
        for idx in 0..<24 {
            let hStart = currentHourStart.addingTimeInterval(TimeInterval((idx - 23) * 3600))
            let list = bucketSamples[idx]
            let avgPct = list.isEmpty ? nil : Int((Double(list.map(\.percentage).reduce(0, +)) / Double(list.count)).rounded())
            let wList = list.compactMap { $0.watts }.filter { $0 >= 0.2 }
            let hAvgW = wList.isEmpty ? nil : (wList.reduce(0, +) / Double(wList.count))
            let chargingCount = list.filter { $0.isCharging || $0.isPluggedIn }.count
            let isChargingDom = !list.isEmpty && (chargingCount * 2 >= list.count)

            buckets.append(
                HourlyBatteryBucket(
                    id: idx,
                    hourStart: hStart,
                    hourLabel: hourFormatter.string(from: hStart),
                    avgPercentage: avgPct,
                    percentDrained: hourDrained[idx],
                    percentCharged: hourCharged[idx],
                    avgWatts: hAvgW,
                    isChargingDominant: isChargingDom,
                    hasData: !list.isEmpty || hourDrained[idx] > 0 || hourCharged[idx] > 0
                )
            )
        }

        let allPcts = sorted.map(\.percentage)
        let liveCount = sorted.filter { $0.source == .live }.count
        let pmsetCount = sorted.count - liveCount

        return BatteryHistory24hSummary(
            windowStart: windowStart,
            windowEnd: windowEnd,
            samples: sorted,
            hourlyBuckets: buckets,
            totalPercentDrained: totalDrained,
            totalPercentCharged: totalCharged,
            sleepPercentDrained: sleepDrained,
            averageWatts: avgWatts,
            peakWatts: peakWatts,
            averagePercentPerMinute: avgPPM,
            onBatteryMinutes: Int((onBatterySeconds / 60.0).rounded()),
            onACMinutes: Int((onACSeconds / 60.0).rounded()),
            minPercentage: allPcts.min(),
            maxPercentage: allPcts.max(),
            liveSampleCount: liveCount,
            pmsetSampleCount: pmsetCount
        )
    }

    // MARK: - Persistence Helpers

    private func pruneLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.windowSeconds)
        samples = samples
            .filter { $0.timestamp >= cutoff }
            .sorted { $0.timestamp < $1.timestamp }
        if samples.count > Self.maxSamplesCap {
            samples.removeFirst(samples.count - Self.maxSamplesCap)
        }
    }

    private func loadFromDisk() {
        guard let url = storageURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([BatteryHistorySample].self, from: data) else {
            return
        }
        lock.lock()
        samples = decoded
        pruneLocked(now: Date())
        if let lastLive = samples.last(where: { $0.source == .live }) {
            lastLiveSampleDate = lastLive.timestamp
            lastLivePercentage = lastLive.percentage
            lastLivePlugged = lastLive.isPluggedIn
        }
        lock.unlock()
    }

    private func writeToDisk(_ list: [BatteryHistorySample]) {
        guard let url = storageURL else { return }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(list)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal persistence error
        }
    }
}
