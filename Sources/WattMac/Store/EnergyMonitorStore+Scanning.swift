import Foundation
import SwiftUI
import WattMacCore

extension EnergyMonitorStore {
    // MARK: - Background 60s Monitor (2s Aligned Window)

    func startBackgroundMonitor() {
        backgroundBatteryTask?.cancel()
        backgroundBatteryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { break }
                if !self.isPopoverVisible {
                    await self.performLightweightBackgroundSample()
                }
            }
        }
    }

    /// Takes a clean 2-second aligned (t=0, t=2s) measurement pair once per minute while idle:
    /// CPU, wakeups, disk I/O, network bytes, and averaged Watts are synchronized on the exact same 2s window.
    func performLightweightBackgroundSample() async {
        let currentFrozen = frozenIDs
        let currentTrustedNet = trustedNetworkIDs
        let watchOutbound = outboundAlertsEnabled
        let externalBundle = lastActiveExternalBundleID
        let batterySvc = batteryService
        let usbSvc = usbService
        let scanner = processScanner
        let netScanner = networkScanner
        let netDetector = outboundDetector
        let scorer = scorer
        let adviceSvc = adviceService
        let model = adaptiveModel

        // t = 0 baseline sample (seedBaseline ONLY updates raw PID counters without touching histories/timers!)
        let t0 = await Task.detached(priority: .background) { () -> (BatterySnapshot, [RawProcessSample]) in
            if watchOutbound {
                let net0 = netScanner.captureNetworkSamples()
                netDetector.seedBaseline(networkSamples: net0)
            }
            return (batterySvc.readSnapshot(), scanner.captureUserProcessSamples())
        }.value

        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled && !isPopoverVisible else { return }

        let runningApps = processScanner.captureRunningApps(lastExternalFrontmostBundleID: externalBundle)
        let prevMap = Dictionary(uniqueKeysWithValues: t0.1.map { ($0.pid, $0) })
        let batt0Watts = t0.0.systemWatts

        let result = await Task.detached(priority: .background) { () -> (BatterySnapshot, USBPowerSnapshot, [RawProcessSample], [AppEnergyItem], SystemPowerState, LearnedPowerParameters, Bool, NetworkFlowSnapshot?, [OutboundFlowAlert]) in
            let batt1 = batterySvc.readSnapshot()
            let usbSnap = usbSvc.readSnapshot()
            let samples1 = scanner.captureUserProcessSamples()
            let sysState = adviceSvc.readSystemState()

            var netSnap: NetworkFlowSnapshot? = nil
            var netAlerts: [OutboundFlowAlert] = []
            if watchOutbound {
                let net1 = netScanner.captureNetworkSamples()
                let analysis = netDetector.analyze(
                    networkSamples: net1,
                    processSamples: samples1,
                    runningApps: runningApps,
                    trustedIDs: currentTrustedNet,
                    frozenIDs: currentFrozen
                )
                netSnap = analysis.snapshot
                netAlerts = analysis.alerts
            }

            let avgWatts = (batt0Watts > 0.5 && batt1.systemWatts > 0.5)
                ? 0.5 * (batt0Watts + batt1.systemWatts)
                : batt1.systemWatts

            let isFastCharging = (batt1.state == .charging && batt1.batteryFlowWatts > 4.0)
            let stateWeight = batt1.isOnBattery ? 1.0 : 0.45

            var didObserveModel = false
            if !isFastCharging && batt1.hasBattery && avgWatts >= 1.2 && !prevMap.isEmpty {
                let totals = Self.computeAggregateMetrics(previous: prevMap, current: samples1)
                let features = PowerFeatureVector(
                    brightness: sysState.displayBrightness ?? 0.55,
                    totalCPUPercent: totals.cpuPercent,
                    totalWakeupsPerSec: totals.wakeupsPerSec,
                    totalDiskMBPerSec: totals.diskMBPerSec,
                    bluetoothOn: sysState.bluetoothPowered ?? false,
                    wifiOn: sysState.wifiPowered ?? true,
                    lowPowerMode: sysState.lowPowerModeEnabled,
                    usbAllocatedWatts: usbSnap.totalAllocatedWatts
                )
                model.observe(features: features, actualWatts: avgWatts, weightMultiplier: stateWeight)
                didObserveModel = true
            }

            let params = model.currentParameters()
            let scored: [AppEnergyItem]
            if batt1.isOnBattery {
                let sleepPIDs = scanner.captureSleepAssertionPIDs()
                let floorOverride: Double? = params.sampleCount >= 15
                    ? params.estimatedHardwareFloorWatts(
                        brightness: sysState.displayBrightness,
                        bluetoothOn: sysState.bluetoothPowered,
                        wifiOn: sysState.wifiPowered
                    )
                    : nil
                scored = scorer.computeItems(
                    previousSamples: prevMap,
                    currentSamples: samples1,
                    runningApps: runningApps,
                    sleepAssertionPIDs: sleepPIDs,
                    battery: batt1,
                    learnedParams: params,
                    hardwareFloorOverride: floorOverride,
                    frozenIDs: currentFrozen
                )
            } else {
                scored = []
            }

            return (batt1, usbSnap, samples1, scored, sysState, params, didObserveModel, netSnap, netAlerts)
        }.value

        let prevBatt = previousBatterySnapshot
        self.battery = result.0
        self.usbPower = result.1
        self.previousBatterySnapshot = result.0
        self.previousSamples = Dictionary(uniqueKeysWithValues: result.2.map { ($0.pid, $0) })
        if !result.3.isEmpty {
            self.items = result.3
        }
        self.updateDisplaySmoothing(
            batterySnap: result.0,
            scoredItems: result.3.isEmpty ? self.items : result.3,
            usbWattsRaw: result.1.totalEstimatedWatts,
            snapImmediately: true
        )
        self.lastSystemState = result.4
        self.learnedParams = result.5
        if result.6 {
            let now = Date()
            self.lastCalibrationUpdateDate = now
            self.lastModelObservationDate = now
        }
        if let netSnap = result.7 {
            self.networkSnapshot = netSnap
            self.lastNetworkScanDate = Date()
        }
        if outboundAlertsEnabled {
            for alert in result.8 {
                notifications.postOutboundFlowAlert(alert)
            }
        }

        if result.0.systemWatts > 0.1 {
            recordSparklinePoint(watts: result.0.systemWatts, markedClean: false)
        }
        if batteryHistoryStore.recordLiveSample(battery: result.0) {
            self.batteryHistory24h = batteryHistoryStore.build24hSummary(capacityWh: result.0.effectiveCapacityWh)
        }

        evaluateAutoPilotAndVampires(previousBattery: prevBatt, currentBattery: result.0, scoredItems: result.3)
    }

    // MARK: - Active Popover Polling (2s, Re-Entrancy Guarded, Throttled nettop off Flux Tab)

    func startActivePolling() {
        activePollingTask?.cancel()
        activePollingTask = Task { [weak self] in
            guard let self else { return }
            let needsWarmup = self.previousSamples.isEmpty
            await self.performScanCycle(allowModelLearning: !needsWarmup, forceNetworkScan: self.selectedTab == .network)

            if needsWarmup && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled && self.isPopoverVisible {
                    await self.performScanCycle(allowModelLearning: true, forceNetworkScan: self.selectedTab == .network)
                }
            }

            while !Task.isCancelled && self.isPopoverVisible {
                try? await Task.sleep(for: .milliseconds(1200))
                guard !Task.isCancelled && self.isPopoverVisible else { break }
                await self.performScanCycle(allowModelLearning: true, forceNetworkScan: false)
            }
        }
    }

    func performScanCycle(allowModelLearning: Bool, forceNetworkScan: Bool = false) async {
        // Re-entrancy guard prevents overlapping manual/timer scans from corrupting sample deltas.
        guard !isScanInFlight else { return }
        isScanInFlight = true
        isRefreshing = true
        defer {
            isScanInFlight = false
            isRefreshing = false
        }

        let runningApps = processScanner.captureRunningApps(lastExternalFrontmostBundleID: lastActiveExternalBundleID)
        let prev = previousSamples
        let currentFrozen = frozenIDs
        let currentTrustedNet = trustedNetworkIDs
        let batterySvc = batteryService
        let usbSvc = usbService
        let scanner = processScanner
        let netScanner = networkScanner
        let netDetector = outboundDetector
        let scorer = scorer
        let adviceSvc = adviceService
        let model = adaptiveModel

        let now = Date()
        // Only spawn `nettop` every 2s while actively viewing the `Flux` tab; on other tabs throttle to once per 15s!
        let scanNet: Bool
        if selectedTab == .network || forceNetworkScan {
            scanNet = true
        } else if outboundAlertsEnabled && now.timeIntervalSince(lastNetworkScanDate) >= 15.0 {
            scanNet = true
        } else {
            scanNet = false
        }
        if scanNet {
            lastNetworkScanDate = now
        }

        let shouldObserveNow = allowModelLearning && now.timeIntervalSince(lastModelObservationDate) >= 30.0
        if shouldObserveNow {
            lastModelObservationDate = now
        }

        let result = await Task.detached(priority: .utility) { () -> (BatterySnapshot, USBPowerSnapshot, [RawProcessSample], [AppEnergyItem], [PowerAdviceItem], SystemPowerState, PowerFeatureVector?, LearnedPowerParameters, Bool, NetworkFlowSnapshot?, [OutboundFlowAlert]) in
            let batterySnap = batterySvc.readSnapshot()
            let usbSnap = usbSvc.readSnapshot()
            let samples = scanner.captureUserProcessSamples()
            let sleepPIDs = scanner.captureSleepAssertionPIDs()
            let sysState = adviceSvc.readSystemState()

            var netSnap: NetworkFlowSnapshot? = nil
            var netAlerts: [OutboundFlowAlert] = []
            if scanNet {
                let netSamples = netScanner.captureNetworkSamples()
                let analysis = netDetector.analyze(
                    networkSamples: netSamples,
                    processSamples: samples,
                    runningApps: runningApps,
                    trustedIDs: currentTrustedNet,
                    frozenIDs: currentFrozen
                )
                netSnap = analysis.snapshot
                netAlerts = analysis.alerts
            }

            var featureVec: PowerFeatureVector? = nil
            var didObserveModel = false
            if let prevTimestamp = prev.values.first?.timestamp,
               let currTimestamp = samples.first?.timestamp {
                let dt = currTimestamp.timeIntervalSince(prevTimestamp)
                if dt >= 0.4 && dt <= 6.0 {
                    let totals = Self.computeAggregateMetrics(previous: prev, current: samples)
                    let vec = PowerFeatureVector(
                        brightness: sysState.displayBrightness ?? 0.55,
                        totalCPUPercent: totals.cpuPercent,
                        totalWakeupsPerSec: totals.wakeupsPerSec,
                        totalDiskMBPerSec: totals.diskMBPerSec,
                        bluetoothOn: sysState.bluetoothPowered ?? false,
                        wifiOn: sysState.wifiPowered ?? true,
                        lowPowerMode: sysState.lowPowerModeEnabled,
                        usbAllocatedWatts: usbSnap.totalAllocatedWatts
                    )
                    featureVec = vec
                    let isFastCharging = (batterySnap.state == .charging && batterySnap.batteryFlowWatts > 4.0)
                    let stateWeight = batterySnap.isOnBattery ? 1.0 : 0.45
                    if shouldObserveNow && !isFastCharging && batterySnap.hasBattery && batterySnap.systemWatts >= 1.2 {
                        model.observe(features: vec, actualWatts: batterySnap.systemWatts, weightMultiplier: stateWeight)
                        didObserveModel = true
                    }
                }
            }

            let params = model.currentParameters()
            let floorOverride: Double? = params.sampleCount >= 15
                ? params.estimatedHardwareFloorWatts(
                    brightness: sysState.displayBrightness,
                    bluetoothOn: sysState.bluetoothPowered,
                    wifiOn: sysState.wifiPowered
                )
                : nil

            let scored = scorer.computeItems(
                previousSamples: prev,
                currentSamples: samples,
                runningApps: runningApps,
                sleepAssertionPIDs: sleepPIDs,
                battery: batterySnap,
                learnedParams: params,
                hardwareFloorOverride: floorOverride,
                frozenIDs: currentFrozen
            )

            let advice = SystemAdviceService.buildAdvice(
                state: sysState,
                battery: batterySnap,
                items: scored,
                hasSavedPreviousBrightness: adviceSvc.hasSavedBrightness(),
                learnedParams: params,
                usbPower: usbSnap
            )
            return (batterySnap, usbSnap, samples, scored, advice, sysState, featureVec, params, didObserveModel, netSnap, netAlerts)
        }.value

        let prevBatt = previousBatterySnapshot
        self.previousBatterySnapshot = result.0
        self.previousSamples = Dictionary(uniqueKeysWithValues: result.2.map { ($0.pid, $0) })
        self.lastSystemState = result.5
        if let fv = result.6 {
            self.lastFeatureVector = fv
        }
        self.learnedParams = result.7
        if result.8 {
            self.lastCalibrationUpdateDate = Date()
        }

        // Compute USB Watts before smoothing so the breakdown bar sums seamlessly.
        let rawUSBWatts: Double
        if result.1.hasExternalDevices {
            let est = result.7.sampleCount >= 20
                ? result.7.estimatedUSBWatts(allocatedWatts: result.1.totalAllocatedWatts)
                : result.1.totalEstimatedWatts
            if result.0.systemWatts > 0.2 {
                let rawApps = result.3.filter { $0.kind == .application }.reduce(0) { $0 + $1.estimatedWatts }
                let rawBg = result.3.filter { $0.kind == .background }.reduce(0) { $0 + $1.estimatedWatts }
                let remaining = max(0, result.0.systemWatts - rawApps - rawBg - 1.8)
                rawUSBWatts = min(est, remaining)
            } else {
                rawUSBWatts = est
            }
        } else {
            rawUSBWatts = 0
        }

        withAnimation(.smooth(duration: 0.55)) {
            self.battery = result.0
            self.usbPower = result.1
            self.updateDisplaySmoothing(batterySnap: result.0, scoredItems: result.3, usbWattsRaw: rawUSBWatts)
            self.items = result.3
            self.adviceItems = result.4
            if let netSnap = result.9 {
                self.networkSnapshot = netSnap
            }
        }

        if let netSnap = result.9, selectedTab == .network {
            passiveRefreshAuthorizedBrowserTabs(for: netSnap.items)
        }
        if outboundAlertsEnabled {
            for alert in result.10 {
                notifications.postOutboundFlowAlert(alert)
            }
        }

        if displayedSystemWatts > 0.1 {
            recordSparklinePoint(watts: displayedSystemWatts, markedClean: false)
        }
        if batteryHistoryStore.recordLiveSample(battery: result.0) {
            self.batteryHistory24h = batteryHistoryStore.build24hSummary(capacityWh: result.0.effectiveCapacityWh)
        }

        var activeIDs = Set(result.3.map(\.id))
        activeIDs.formUnion(networkSnapshot.items.map(\.id))
        uncheckedIDs = uncheckedIDs.intersection(activeIDs)
        frozenIDs = frozenIDs.intersection(activeIDs)
        pruneIconCache(activeIDs: activeIDs)

        evaluateAutoPilotAndVampires(previousBattery: prevBatt, currentBattery: result.0, scoredItems: result.3)
    }

    // MARK: - Helpers

    func evaluateAutoPilotAndVampires(
        previousBattery: BatterySnapshot?,
        currentBattery: BatterySnapshot,
        scoredItems: [AppEnergyItem]
    ) {
        if let decision = autoPilotEvaluator.evaluate(
            previous: previousBattery,
            current: currentBattery,
            autoLowBatteryEnabled: autoPilotLowBatteryEnabled,
            autoPlugInPerfEnabled: autoPilotPlugInPerfEnabled,
            activePreset: activePreset
        ) {
            switch decision {
            case .switchToMaxBattery:
                selectPreset(.maxBattery, triggeredByAutoPilot: true)
                notifications.postAutoPilotNotice(
                    title: "Auto-Pilot : Mode Autonomie",
                    body: "Batterie à \(currentBattery.percentage)% — écran et radios optimisés automatiquement."
                )
            case .switchToMaxPerformance:
                selectPreset(.maxPerformance, triggeredByAutoPilot: true)
                notifications.postAutoPilotNotice(
                    title: "Auto-Pilot : Mode Perf max",
                    body: "Chargeur branché — tes réglages d’écran et radios ont été restaurés."
                )
            }
        }

        if vampireAlertsEnabled && !scoredItems.isEmpty {
            let alerts = vampireDetector.evaluate(
                items: scoredItems,
                battery: currentBattery,
                pinnedIDs: pinnedIDs,
                frozenIDs: frozenIDs
            )
            for alert in alerts {
                notifications.postVampireAlert(alert)
            }
        }
    }

    func recordSparklinePoint(watts: Double, markedClean: Bool) {
        let now = Date()
        if !markedClean, let last = wattHistory.last, now.timeIntervalSince(last.timestamp) < 4.0 {
            return
        }
        withAnimation(.smooth(duration: 0.45)) {
            wattHistory.append(WattHistoryPoint(timestamp: now, watts: watts, markedClean: markedClean))
            if wattHistory.count > 60 {
                wattHistory.removeFirst(wattHistory.count - 60)
            }
        }
    }

    nonisolated static func computeAggregateMetrics(
        previous: [Int32: RawProcessSample],
        current: [RawProcessSample]
    ) -> (cpuPercent: Double, wakeupsPerSec: Double, diskMBPerSec: Double) {
        var totalCPU = 0.0
        var totalWakeups = 0.0
        var totalDiskBytes = 0.0

        for sample in current {
            guard let prev = previous[sample.pid] else { continue }
            let dt = sample.timestamp.timeIntervalSince(prev.timestamp)
            guard dt >= 0.2 else { continue }

            let dCpu = sample.cpuTimeNs >= prev.cpuTimeNs ? (sample.cpuTimeNs - prev.cpuTimeNs) : 0
            let dWk = sample.idleWakeups >= prev.idleWakeups ? (sample.idleWakeups - prev.idleWakeups) : 0
            let dDisk = sample.diskIOBytes >= prev.diskIOBytes ? (sample.diskIOBytes - prev.diskIOBytes) : 0

            totalCPU += min((Double(dCpu) / (dt * 1_000_000_000.0)) * 100.0, 1600.0)
            totalWakeups += Double(dWk) / dt
            totalDiskBytes += Double(dDisk) / dt
        }

        return (totalCPU, totalWakeups, totalDiskBytes / (1024.0 * 1024.0))
    }
}
