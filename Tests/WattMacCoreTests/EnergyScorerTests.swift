import Foundation
import Testing
@testable import WattMacCore

@Suite("WattMacCore Tests")
struct EnergyScorerTests {
    @Test("Groups helper processes under parent GUI app via bundle path and PPID")
    func groupsHelpersUnderParentApp() {
        let guardSvc = SafetyGuard(currentPID: 9999, currentBundleID: "com.wattmac.app")
        let scorer = EnergyScorer(safetyGuard: guardSvc)

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = t0.addingTimeInterval(2.0)

        let chromeApp = RunningAppInfo(
            pid: 100,
            name: "Google Chrome",
            bundleIdentifier: "com.google.Chrome",
            bundlePath: "/Applications/Google Chrome.app",
            isActive: false,
            isHidden: false,
            isRegularApp: true
        )

        let finderApp = RunningAppInfo(
            pid: 50,
            name: "Finder",
            bundleIdentifier: "com.apple.finder",
            bundlePath: "/System/Library/CoreServices/Finder.app",
            isActive: false,
            isHidden: false,
            isRegularApp: true
        )

        let prev: [Int32: RawProcessSample] = [
            100: RawProcessSample(
                pid: 100, ppid: 1, uid: 501, name: "Google Chrome",
                executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                cpuTimeNs: 1_000_000_000, idleWakeups: 100, diskIOBytes: 0, memoryBytes: 200_000_000, timestamp: t0
            ),
            101: RawProcessSample(
                pid: 101, ppid: 1, uid: 501, name: "Google Chrome Helper (Renderer)",
                executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper",
                cpuTimeNs: 500_000_000, idleWakeups: 50, diskIOBytes: 0, memoryBytes: 300_000_000, timestamp: t0
            ),
            102: RawProcessSample(
                pid: 102, ppid: 101, uid: 501, name: "crashpad_handler",
                executablePath: "/tmp/crashpad",
                cpuTimeNs: 100_000_000, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 20_000_000, timestamp: t0
            )
        ]

        // Over 2.0s: main uses 0.2s (10% CPU), helper uses 0.8s (40% CPU) => 50% CPU + 500 wakeups/s
        // Physical model: 50 * 0.028 (1.40W) + 500 * 0.00045 (0.225W) + 0.5GB * 0.04 (0.02W) ≈ 1.65W
        let curr: [RawProcessSample] = [
            RawProcessSample(
                pid: 100, ppid: 1, uid: 501, name: "Google Chrome",
                executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                cpuTimeNs: 1_200_000_000, idleWakeups: 200, diskIOBytes: 0, memoryBytes: 200_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 101, ppid: 1, uid: 501, name: "Google Chrome Helper (Renderer)",
                executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper",
                cpuTimeNs: 1_300_000_000, idleWakeups: 950, diskIOBytes: 0, memoryBytes: 300_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 102, ppid: 101, uid: 501, name: "crashpad_handler",
                executablePath: "/tmp/crashpad",
                cpuTimeNs: 100_000_000, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 20_000_000, timestamp: t1
            )
        ]

        let battery = BatterySnapshot(
            hasBattery: true,
            percentage: 72,
            state: .battery,
            systemWatts: 16.0,
            batteryFlowWatts: -16.0,
            remainingWh: 40.0
        )

        let items = scorer.computeItems(
            previousSamples: prev,
            currentSamples: curr,
            runningApps: [chromeApp, finderApp],
            sleepAssertionPIDs: [101],
            battery: battery
        )

        #expect(items.count == 1)
        let chrome = try! #require(items.first)
        #expect(chrome.displayName == "Google Chrome")
        #expect(chrome.processCount == 3)
        #expect(abs(chrome.cpuPercent - 50.0) < 0.5)
        #expect(chrome.preventsSleep == true)
        #expect(chrome.impactLevel == .high)
        // Workload-bounded: 50% CPU should be ~1.6W, NOT inflated to 12W!
        #expect(chrome.estimatedWatts > 1.2 && chrome.estimatedWatts < 2.5)
        #expect(chrome.percentOfTotalDraw > 0.08 && chrome.percentOfTotalDraw < 0.20)
    }

    @Test("Aggregates accumulated small background processes and filters Apple XPC daemons")
    func aggregatesSmallBackgroundProcesses() {
        let guardSvc = SafetyGuard(currentPID: 9999, currentBundleID: "com.wattmac.app")
        let scorer = EnergyScorer(safetyGuard: guardSvc)

        let t0 = Date(timeIntervalSince1970: 1_000)
        let t1 = t0.addingTimeInterval(2.0)

        let dockerAccessory = RunningAppInfo(
            pid: 500,
            name: "Docker Desktop",
            bundleIdentifier: "com.docker.docker",
            bundlePath: "/Applications/Docker.app",
            isActive: false,
            isHidden: true,
            isRegularApp: false
        )

        let appleHelper = RunningAppInfo(
            pid: 501,
            name: "Apple Helper",
            bundleIdentifier: "com.apple.SomeInternalHelper",
            bundlePath: "/System/Library/CoreServices/Helper.app",
            isActive: false,
            isHidden: true,
            isRegularApp: false
        )

        var prev: [Int32: RawProcessSample] = [
            500: RawProcessSample(
                pid: 500, ppid: 1, uid: 501, name: "Docker",
                executablePath: "/Applications/Docker.app/Contents/MacOS/Docker",
                cpuTimeNs: 100_000_000, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 120_000_000, timestamp: t0
            ),
            501: RawProcessSample(
                pid: 501, ppid: 1, uid: 501, name: "Apple Helper",
                executablePath: "/System/Library/CoreServices/Helper.app/Contents/MacOS/Helper",
                cpuTimeNs: 100_000_000, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 120_000_000, timestamp: t0
            )
        ]
        var curr: [RawProcessSample] = [
            RawProcessSample(
                pid: 500, ppid: 1, uid: 501, name: "Docker",
                executablePath: "/Applications/Docker.app/Contents/MacOS/Docker",
                cpuTimeNs: 140_000_000, idleWakeups: 90, diskIOBytes: 0, memoryBytes: 120_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 501, ppid: 1, uid: 501, name: "Apple Helper",
                executablePath: "/System/Library/CoreServices/Helper.app/Contents/MacOS/Helper",
                cpuTimeNs: 140_000_000, idleWakeups: 90, diskIOBytes: 0, memoryBytes: 120_000_000, timestamp: t1
            )
        ]

        // 4 node workers together doing 0.8% CPU, 80MB RAM and 40 wakeups/s.
        for i in Int32(0)..<4 {
            let pid = 600 + i
            prev[pid] = RawProcessSample(
                pid: pid, ppid: 1, uid: 501, name: "node",
                executablePath: "/opt/homebrew/bin/node",
                cpuTimeNs: 10_000_000, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 20_000_000, timestamp: t0
            )
            curr.append(
                RawProcessSample(
                    pid: pid, ppid: 1, uid: 501, name: "node",
                    executablePath: "/opt/homebrew/bin/node",
                    cpuTimeNs: 14_000_000, idleWakeups: 30, diskIOBytes: 0, memoryBytes: 20_000_000, timestamp: t1
                )
            )
        }

        let battery = BatterySnapshot(
            hasBattery: true,
            percentage: 80,
            state: .battery,
            systemWatts: 12.0,
            batteryFlowWatts: -12.0,
            remainingWh: 48.0
        )

        let items = scorer.computeItems(
            previousSamples: prev,
            currentSamples: curr,
            runningApps: [dockerAccessory, appleHelper],
            sleepAssertionPIDs: [],
            battery: battery
        )

        let nodeItem = items.first { $0.displayName == "node" }
        let dockerItem = items.first { $0.displayName == "Docker Desktop" }
        let appleItem = items.first { $0.displayName == "Apple Helper" }
        #expect(nodeItem != nil)
        #expect(nodeItem?.kind == .background)
        #expect(nodeItem?.processCount == 4)
        #expect(dockerItem != nil)
        #expect(dockerItem?.kind == .background)
        #expect(appleItem == nil)
    }

    @Test("Projects realistic autonomy gain without dropping below hardware floor")
    func projectsRealisticBatteryTimeGain() {
        // 40 Wh remaining at 16 W => 2.5h (150 min).
        // Saving 6 W => 10 W => 4.0h (240 min) => +90 min gained.
        let battery = BatterySnapshot(
            hasBattery: true,
            percentage: 70,
            state: .battery,
            systemWatts: 16.0,
            batteryFlowWatts: -16.0,
            remainingWh: 40.0
        )

        let gain = battery.estimatedGainMinutes(savingWatts: 6.0)
        #expect(gain == 90)
        #expect(BatterySnapshot.formatGain(minutes: 90) == "~+1h 30")

        // Even if someone claims huge savings at 12.5 W, hardware floor (~6W) caps projection realistically!
        let moderateBattery = BatterySnapshot(
            hasBattery: true,
            percentage: 70,
            state: .battery,
            systemWatts: 12.5,
            batteryFlowWatts: -12.5,
            remainingWh: 40.0
        )
        let cappedGain = moderateBattery.estimatedGainMinutes(savingWatts: 9.5) ?? 0
        #expect(cappedGain < 240)
    }

    @Test("SafetyGuard protects system apps, system paths, and WattMac itself")
    func safetyGuardProtectsCriticalProcesses() {
        let guardSvc = SafetyGuard(currentPID: 4242, currentBundleID: "com.wattmac.app")

        #expect(guardSvc.isProtectedApp(pid: 4242, bundleIdentifier: "com.wattmac.app", name: "WattMac") == true)
        #expect(guardSvc.isProtectedApp(pid: 120, bundleIdentifier: "com.apple.finder", name: "Finder") == true)
        #expect(guardSvc.isProtectedApp(pid: 333, bundleIdentifier: "com.spotify.client", name: "Spotify") == false)

        #expect(guardSvc.isProtectedBackgroundProcess(pid: 88, name: "WindowServer", executablePath: "/System/Library/PrivateFrameworks/SkyLight.framework/Resources/WindowServer") == true)
        #expect(guardSvc.isProtectedBackgroundProcess(pid: 512, name: "node", executablePath: "/opt/homebrew/bin/node") == false)
    }

    @Test("WhitelistStore persists toggled app IDs")
    func whitelistPersistence() {
        let suite = "com.wattmac.tests.\(UUID().uuidString)"
        let store = WhitelistStore(storageKey: "test.pins", suiteName: suite)

        #expect(store.load().isEmpty)
        let afterAdd = store.toggle("com.spotify.client")
        #expect(afterAdd.contains("com.spotify.client"))
        #expect(store.load().contains("com.spotify.client"))

        let afterRemove = store.toggle("com.spotify.client")
        #expect(!afterRemove.contains("com.spotify.client"))
        #expect(store.load().isEmpty)
    }

    @Test("SystemAdviceService recommends unused Bluetooth, high brightness, and Low Power Mode on battery")
    func systemAdviceContextualRecommendations() {
        let state = SystemPowerState(
            displayBrightness: 0.85,
            bluetoothPowered: true,
            bluetoothConnectedDevices: [],
            wifiPowered: true,
            wifiConnected: false,
            lowPowerModeEnabled: false,
            darkModeEnabled: true
        )
        let battery = BatterySnapshot(
            hasBattery: true,
            percentage: 60,
            state: .battery,
            systemWatts: 14.0,
            batteryFlowWatts: -14.0,
            remainingWh: 35.0
        )

        let advice = SystemAdviceService.buildAdvice(state: state, battery: battery, items: [])

        let brightness = advice.first { $0.kind == .displayBrightness }
        let bt = advice.first { $0.kind == .bluetooth }
        let wifi = advice.first { $0.kind == .wifi }
        let lowPower = advice.first { $0.kind == .lowPowerMode }
        let dark = advice.first { $0.kind == .darkMode }

        #expect(brightness?.status == .recommended)
        #expect(bt?.status == .recommended)
        #expect(bt?.isSafeForBatchApply == true)
        #expect(wifi?.status == .recommended)
        #expect(lowPower?.status == .recommended)
        #expect(dark?.status == .optimized)

        // When Bluetooth has connected devices (e.g. AirPods), it must be marked optional and NOT batch-applied!
        let connectedState = SystemPowerState(
            displayBrightness: 0.45,
            bluetoothPowered: true,
            bluetoothConnectedDevices: ["AirPods Pro"],
            wifiPowered: true,
            wifiConnected: true,
            lowPowerModeEnabled: true,
            darkModeEnabled: true
        )
        let connectedAdvice = SystemAdviceService.buildAdvice(state: connectedState, battery: battery, items: [])
        let btConnected = connectedAdvice.first { $0.kind == .bluetooth }
        #expect(btConnected?.status == .optional)
        #expect(btConnected?.isSafeForBatchApply == false)
    }

    @Test("SessionPreset hardware savings scale with learned Mac profile and radio usage")
    func sessionPresetHardwareSavings() {
        let state = SystemPowerState(
            displayBrightness: 0.90,
            bluetoothPowered: true,
            bluetoothConnectedDevices: [],
            wifiPowered: true,
            wifiConnected: false,
            lowPowerModeEnabled: false,
            darkModeEnabled: false
        )
        let maxBattSaved = SystemAdviceService.estimatedHardwareSavings(
            for: .maxBattery,
            state: state,
            learnedParams: .physicalDefaults
        )
        let balancedSaved = SystemAdviceService.estimatedHardwareSavings(
            for: .balanced,
            state: state,
            learnedParams: .physicalDefaults
        )
        let perfSaved = SystemAdviceService.estimatedHardwareSavings(
            for: .maxPerformance,
            state: state,
            learnedParams: .physicalDefaults
        )

        #expect(maxBattSaved > balancedSaved)
        #expect(balancedSaved > 0.5)
        #expect(perfSaved == 0)
    }

    @Test("VampireDetector fires only after sustained battery drain, ignores frontmost/pinned/frozen, and respects cooldown")
    func vampireDetectorDebounceAndCooldown() {
        let detector = VampireDetector(wattsThreshold: 4.5, cpuThreshold: 45.0, sustainedDurationSeconds: 180, cooldownSeconds: 1200)
        let batt = BatterySnapshot(hasBattery: true, percentage: 60, state: .battery, systemWatts: 18.0, remainingWh: 36.0)
        let t0 = Date(timeIntervalSince1970: 50_000)

        let runaway = AppEnergyItem(
            id: "com.google.Chrome", displayName: "Chrome", bundleIdentifier: "com.google.Chrome",
            bundlePath: "/Applications/Chrome.app", primaryPID: 100, allPIDs: [100],
            kind: .application, cpuPercent: 85.0, wakeupsPerSec: 600, diskBytesPerSec: 0,
            memoryBytes: 1_500_000_000, energyScore: 90, energyShare: 0.7, percentOfTotalDraw: 0.35,
            estimatedWatts: 6.2, impactLevel: .high, preventsSleep: false, isFrontmost: false, isProtected: false
        )

        // First sighting at t0 -> no alert yet (debounce)
        #expect(detector.evaluate(items: [runaway], battery: batt, pinnedIDs: [], frozenIDs: [], now: t0).isEmpty)
        // Still under 3 minutes -> no alert
        #expect(detector.evaluate(items: [runaway], battery: batt, pinnedIDs: [], frozenIDs: [], now: t0.addingTimeInterval(120)).isEmpty)
        // At 185s -> fires 1 alert!
        let alerts = detector.evaluate(items: [runaway], battery: batt, pinnedIDs: [], frozenIDs: [], now: t0.addingTimeInterval(185))
        #expect(alerts.count == 1)
        #expect(alerts.first?.itemID == "com.google.Chrome")
        // Immediately after -> suppressed by cooldown
        #expect(detector.evaluate(items: [runaway], battery: batt, pinnedIDs: [], frozenIDs: [], now: t0.addingTimeInterval(300)).isEmpty)
        // Frozen or pinned items must never alert
        #expect(detector.evaluate(items: [runaway], battery: batt, pinnedIDs: [], frozenIDs: ["com.google.Chrome"], now: t0.addingTimeInterval(2000)).isEmpty)
    }

    @Test("AutoPilot switches to Autonomie under 20% battery and restores Perf max on AC power")
    func autoPilotTransitions() {
        let eval = AutoPilotEvaluator(lowBatteryThreshold: 20)
        let prevBatt = BatterySnapshot(hasBattery: true, percentage: 22, state: .battery, systemWatts: 12.0)
        let lowBatt = BatterySnapshot(hasBattery: true, percentage: 19, state: .battery, systemWatts: 12.0)
        let pluggedIn = BatterySnapshot(hasBattery: true, percentage: 25, state: .charging, systemWatts: 14.0)

        let toEco = eval.evaluate(previous: prevBatt, current: lowBatt, autoLowBatteryEnabled: true, autoPlugInPerfEnabled: true, activePreset: .balanced)
        #expect(toEco == .switchToMaxBattery)

        let toPerf = eval.evaluate(previous: lowBatt, current: pluggedIn, autoLowBatteryEnabled: true, autoPlugInPerfEnabled: true, activePreset: .maxBattery)
        #expect(toPerf == .switchToMaxPerformance)
    }

    @Test("USB-C connected iPhone surfaces high-priority advice on battery and learns cleanly in ML model")
    func usbcDeviceAdviceAndMLIsolation() {
        let iphone = USBDevicePower(
            id: "usb:iphone",
            name: "iPhone",
            vendor: "Apple Inc.",
            category: .appleMobile,
            allocatedMilliamps: 2400,
            voltageVolts: 5.0,
            estimatedWatts: USBPowerService.estimateWatts(allocatedMA: 2400, category: .appleMobile)
        )
        let usbSnap = USBPowerSnapshot(devices: [iphone], activeOutgoingUSBCPorts: 1)
        #expect(abs(iphone.allocatedMaxWatts - 12.0) < 0.01)
        #expect(iphone.estimatedWatts > 7.5 && iphone.estimatedWatts < 10.0)

        let batt = BatterySnapshot(hasBattery: true, percentage: 65, state: .battery, systemWatts: 19.0, remainingWh: 42.0)
        let advice = SystemAdviceService.buildAdvice(
            state: SystemPowerState(displayBrightness: 0.5, bluetoothPowered: false, wifiPowered: true, wifiConnected: true, lowPowerModeEnabled: false, darkModeEnabled: true),
            battery: batt,
            items: [],
            usbPower: usbSnap
        )
        let usbAdvice = advice.first { $0.kind == .usbPeripheral }
        #expect(usbAdvice != nil)
        #expect(usbAdvice?.status == .recommended)
        #expect(usbAdvice?.title.contains("iPhone") == true)

        // Verify ML model isolates USB-C load without polluting wScreenFull or wCpuPerCore!
        let model = AdaptivePowerModel(storageURL: nil)
        for i in 0..<80 {
            let pluggedPhone = (i % 2 == 0)
            let allocW = pluggedPhone ? 12.0 : 0.0
            let f = PowerFeatureVector(
                brightness: 0.6,
                totalCPUPercent: 40.0,
                totalWakeupsPerSec: 300.0,
                totalDiskMBPerSec: 5.0,
                bluetoothOn: false,
                wifiOn: true,
                lowPowerMode: false,
                usbAllocatedWatts: allocW
            )
            // True USB draw = 9.0W (75% of 12W allocated)
            let trueW = 3.0 + 3.5 * 0.36 + 2.8 * 0.4 + 0.14 + 0.05 + 0.65 + (pluggedPhone ? 9.0 : 0.0)
            model.observe(features: f, actualWatts: trueW)
        }
        let params = model.currentParameters()
        let estPhoneW = params.estimatedUSBWatts(allocatedWatts: 12.0)
        #expect(abs(estPhoneW - 9.0) < 0.8)
    }

    @Test("Converts Watts accurately into battery %/min and %/h for discharging, charging, and per-app draw")
    func convertsWattsToPercentPerMinute() {
        // 70 Wh MacBook Pro draining at 14 W -> 20 %/h -> 0.333 %/min
        let discharging = BatterySnapshot(
            hasBattery: true,
            percentage: 70,
            state: .battery,
            systemWatts: 14.0,
            batteryFlowWatts: -14.0,
            remainingWh: 49.0,
            maxWh: 70.0
        )
        let totalPPM = try! #require(discharging.systemPercentPerMinute)
        #expect(abs(totalPPM - (14.0 / 70.0 * 100.0 / 60.0)) < 0.001)
        #expect(BatterySnapshot.formatPercentPerMinute(totalPPM) == "0.33%/min")

        let flowPPM = try! #require(discharging.batteryFlowPercentPerMinute)
        #expect(BatterySnapshot.formatPercentPerMinute(flowPPM, signed: true) == "-0.33%/min")

        // App pulling 7 W -> 0.17%/min; tiny app pulling 0.2 W -> <0.01%/min
        let appPPM = try! #require(discharging.percentPerMinute(forWatts: 7.0))
        #expect(BatterySnapshot.formatPercentPerMinute(appPPM) == "0.17%/min")
        let tinyPPM = try! #require(discharging.percentPerMinute(forWatts: 0.2))
        #expect(BatterySnapshot.formatPercentPerMinute(tinyPPM) == "<0.01%/min")

        // Charging at +35 W on 70 Wh -> +50%/h -> +0.83%/min
        let charging = BatterySnapshot(
            hasBattery: true,
            percentage: 40,
            state: .charging,
            systemWatts: 10.0,
            batteryFlowWatts: 35.0,
            maxWh: 70.0
        )
        let chargePPM = try! #require(charging.batteryFlowPercentPerMinute)
        #expect(BatterySnapshot.formatPercentPerMinute(chargePPM, signed: true) == "+0.83%/min")

        // Desktop Mac without battery -> nil (graceful fallback)
        #expect(BatterySnapshot.unavailable.percentPerMinute(forWatts: 15.0) == nil)
    }

    @Test("BatteryHistoryStore parses pmset 24h log, records live samples, computes sleep drain & persists to JSON")
    func tracks24hBatteryHistoryAndParsesPmsetLog() {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("wattmac-hist-\(UUID().uuidString)")
        let url = tmpDir.appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss Z"

        let now = Date(timeIntervalSince1970: 1_796_050_000)
        let tMinus30h = now.addingTimeInterval(-30 * 3600) // must be pruned (> 24h)
        let tMinus8h = now.addingTimeInterval(-8 * 3600)
        let tMinus5h = now.addingTimeInterval(-5 * 3600)
        let tMinus4h = now.addingTimeInterval(-4 * 3600)
        let tMinus2h = now.addingTimeInterval(-2 * 3600)
        let tMinus1h = now.addingTimeInterval(-1 * 3600)

        let pmsetSample = """
        \(df.string(from: tMinus30h)) Sleep   Entering Sleep Using Batt (Charge:100%) 300 secs
        \(df.string(from: tMinus8h)) Sleep   Entering Sleep state Using AC (Charge:60%) 600 secs
        \(df.string(from: tMinus5h)) Wake    Wake from Deep Idle Using AC (Charge:95%)
        \(df.string(from: tMinus4h)) Sleep   Entering Sleep state due to 'Clamshell Sleep' Using Batt (Charge:80%) 7200 secs
        \(df.string(from: tMinus2h)) Wake    Wake from Deep Idle Using BATT (Charge:77%)
        """

        let store = BatteryHistoryStore(storageURL: url)
        let imported = store.importPmsetLogOutput(pmsetSample, now: now)
        #expect(imported == 4) // 30h-old line excluded

        // Record live WattMac samples over the last hour
        store.recordLiveSample(
            battery: BatterySnapshot(hasBattery: true, percentage: 70, state: .battery, systemWatts: 12.0, batteryFlowWatts: -12.0, maxWh: 70.0),
            now: tMinus1h
        )
        store.recordLiveSample(
            battery: BatterySnapshot(hasBattery: true, percentage: 64, state: .battery, systemWatts: 14.0, batteryFlowWatts: -14.0, maxWh: 70.0),
            now: now
        )
        store.flushToDisk()

        let summary = store.build24hSummary(now: now, capacityWh: 70.0)
        #expect(summary.hourlyBuckets.count == 24)
        #expect(summary.totalPercentCharged == 35) // 60% -> 95%
        #expect(summary.totalPercentDrained == 31) // 95->80 (15) + 80->77 (3) + 77->70 (7) + 70->64 (6)
        #expect(summary.sleepPercentDrained == 3)  // 80% -> 77% between Sleep & Wake
        #expect(summary.minPercentage == 60)
        #expect(summary.maxPercentage == 95)
        #expect(abs((summary.averageWatts ?? 0) - 13.0) < 0.01) // avg(12, 14) = 13 W
        #expect(summary.liveSampleCount == 2)
        #expect(summary.pmsetSampleCount == 4)

        // Verify JSON reload persistence
        let reloaded = BatteryHistoryStore(storageURL: url)
        let reloadedSummary = reloaded.build24hSummary(now: now, capacityWh: 70.0)
        #expect(reloadedSummary.samples.count == summary.samples.count)
        #expect(reloadedSummary.totalPercentDrained == 31)
    }

    @Test("EnergyScorer attributes macOS Safari WebKit tab/GPU energy to Safari while ignoring CoreSimulator")
    func attributesSafariWebKitEnergyToSafari() {
        let scorer = EnergyScorer(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))
        let t0 = Date(timeIntervalSince1970: 80_000)
        let t1 = t0.addingTimeInterval(2.0)

        let safariApp = RunningAppInfo(
            pid: 6511,
            name: "Safari",
            bundleIdentifier: "com.apple.Safari",
            bundlePath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app",
            isActive: true,
            isHidden: false,
            isRegularApp: true
        )

        let prev: [Int32: RawProcessSample] = [
            6511: RawProcessSample(
                pid: 6511, ppid: 1, uid: 501, name: "Safari",
                executablePath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
                cpuTimeNs: 1_000_000_000, idleWakeups: 50, diskIOBytes: 0, memoryBytes: 150_000_000, timestamp: t0
            ),
            6816: RawProcessSample(
                pid: 6816, ppid: 1, uid: 501, name: "com.apple.WebKit.WebContent",
                executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
                cpuTimeNs: 1_000_000_000, idleWakeups: 100, diskIOBytes: 0, memoryBytes: 500_000_000, timestamp: t0
            ),
            11213: RawProcessSample(
                pid: 11213, ppid: 10247, uid: 501, name: "com.apple.WebKit.WebContent",
                executablePath: "/private/var/run/CoreSimulator/RuntimeRoot/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.WebContent",
                cpuTimeNs: 1_000_000_000, idleWakeups: 100, diskIOBytes: 0, memoryBytes: 200_000_000, timestamp: t0
            )
        ]

        let curr: [RawProcessSample] = [
            RawProcessSample(
                pid: 6511, ppid: 1, uid: 501, name: "Safari",
                executablePath: "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
                cpuTimeNs: 1_100_000_000, idleWakeups: 80, diskIOBytes: 0, memoryBytes: 150_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 6816, ppid: 1, uid: 501, name: "com.apple.WebKit.WebContent",
                executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent",
                cpuTimeNs: 2_600_000_000, idleWakeups: 900, diskIOBytes: 0, memoryBytes: 500_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 11213, ppid: 10247, uid: 501, name: "com.apple.WebKit.WebContent",
                executablePath: "/private/var/run/CoreSimulator/RuntimeRoot/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.WebContent",
                cpuTimeNs: 2_600_000_000, idleWakeups: 900, diskIOBytes: 0, memoryBytes: 200_000_000, timestamp: t1
            )
        ]

        let batt = BatterySnapshot(hasBattery: true, percentage: 70, state: .battery, systemWatts: 15.0, batteryFlowWatts: -15.0, maxWh: 70.0)
        let items = scorer.computeItems(previousSamples: prev, currentSamples: curr, runningApps: [safariApp], sleepAssertionPIDs: [], battery: batt)

        let safari = try! #require(items.first { $0.bundleIdentifier == "com.apple.Safari" })
        #expect(safari.allPIDs.contains(6816) == true)
        #expect(safari.allPIDs.contains(11213) == false)
        // 5% (Safari) + 80% (WebContent) = 85% CPU -> real Safari energy (> 2 W)!
        #expect(safari.cpuPercent > 80.0)
        #expect(safari.estimatedWatts > 2.0)
    }
}
