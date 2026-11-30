import Foundation
import Testing
@testable import WattMacCore

@Suite("Adaptive On-Device ML Power Model Tests")
struct AdaptivePowerModelTests {
    /// Deterministic pseudo-random generator for reproducible ML convergence tests.
    private struct SeededRNG {
        var state: UInt64 = 0x5EED_CAFE_1234_5678
        mutating func nextDouble() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double((state >> 11) & 0x1F_FFFF_FFFF_FFFF) / Double(1 << 53)
        }
        mutating func nextRange(_ low: Double, _ high: Double) -> Double {
            low + (high - low) * nextDouble()
        }
    }

    @Test("RLS model adapts to two completely different Macs (MacBook Air M2 vs MacBook Pro 16 Max)")
    func adaptsToDistinctMacHardwareProfiles() {
        // Ground-truth hardware profiles:
        // Profile A (MacBook Air M2 13"): low idle (2.0W), efficient screen (2.2W max), light CPU (1.8W/core)
        // Profile B (MacBook Pro 16" M3 Max): high idle (5.2W), Mini-LED screen (6.5W max), heavy CPU (4.4W/core)
        let profiles: [(name: String, idle: Double, screen: Double, cpu: Double, wk: Double, disk: Double, bt: Double, wifi: Double)] = [
            ("MacBook Air M2", 2.0, 2.2, 1.8, 0.30, 0.8, 0.25, 0.45),
            ("MacBook Pro 16 Max", 5.2, 6.5, 4.4, 0.65, 1.4, 0.45, 0.85)
        ]

        var rng = SeededRNG()

        for profile in profiles {
            let model = AdaptivePowerModel(storageURL: nil)
            let initialError = evaluateMAE(model: model, profile: profile, count: 40, rng: &rng)

            // Feed 180 realistic usage observations with small sensor noise (±0.25W)
            for _ in 0..<180 {
                let f = PowerFeatureVector(
                    brightness: rng.nextRange(0.20, 1.0),
                    totalCPUPercent: rng.nextRange(5.0, 280.0),
                    totalWakeupsPerSec: rng.nextRange(50.0, 2000.0),
                    totalDiskMBPerSec: rng.nextRange(0.0, 80.0),
                    bluetoothOn: rng.nextDouble() > 0.4,
                    wifiOn: rng.nextDouble() > 0.2,
                    lowPowerMode: false
                )
                let noise = rng.nextRange(-0.25, 0.25)
                let trueW = profile.idle
                    + profile.screen * (f.brightness * f.brightness)
                    + profile.cpu * (f.totalCPUPercent / 100.0)
                    + profile.wk * (f.totalWakeupsPerSec / 1000.0)
                    + profile.disk * (f.totalDiskMBPerSec / 100.0)
                    + (f.bluetoothOn ? profile.bt : 0)
                    + (f.wifiOn ? profile.wifi : 0)
                    + noise
                model.observe(features: f, actualWatts: trueW)
            }

            let learned = model.currentParameters()
            let finalError = evaluateMAE(model: model, profile: profile, count: 40, rng: &rng)

            print(String(
                format: "[ML %@] MAE: %.2fW -> %.2fW | Idle: %.2f (true %.2f) | Screen: %.2f (true %.2f) | CPU: %.2f (true %.2f) | Calib: %d%%",
                profile.name, initialError, finalError,
                learned.wIdle, profile.idle,
                learned.wScreenFull, profile.screen,
                learned.wCpuPerCore, profile.cpu,
                learned.calibrationPercent
            ))

            // Model error MUST drop dramatically and converge close to true hardware parameters!
            #expect(finalError < initialError * 0.35)
            #expect(finalError < 0.45)
            #expect(abs(learned.wCpuPerCore - profile.cpu) < 0.35)
            #expect(abs(learned.wScreenFull - profile.screen) < 0.65)
            #expect(abs(learned.wIdle - profile.idle) < 0.65)
            // Without causal events yet, 180 diverse samples should yield a realistic ~55–75% maturity (not 100%).
            #expect(learned.calibrationPercent >= 50 && learned.calibrationPercent <= 80)
        }
    }

    @Test("Causal single-app quit learns hidden GPU/Camera overhead for Zoom & Ollama")
    func causalQuitLearnsHiddenAppGPUOverhead() {
        let model = AdaptivePowerModel(storageURL: nil)

        // Simulate quitting Ollama 3 times: CPU-only prediction was 3.0W,
        // but real Mac power dropped by 11.0W (meaning +8.0W hidden Metal GPU draw!).
        for _ in 0..<3 {
            model.recordCausalSingleAppQuit(
                appID: "bg:ollama",
                predictedCPUWatts: 3.0,
                wattsBefore: 24.0,
                wattsAfter: 13.0
            )
        }

        let params = model.currentParameters()
        let extra = params.learnedExtraWatts(for: "bg:ollama", cpuPercent: 120.0, wakeupsPerSec: 300.0)
        #expect(extra > 6.5 && extra < 9.0)
        #expect(params.causalEventCount == 3)

        // Verify EnergyScorer automatically incorporates the learned GPU overhead next time Ollama runs!
        let scorer = EnergyScorer(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))
        let t0 = Date(timeIntervalSince1970: 2_000)
        let t1 = t0.addingTimeInterval(2.0)
        let prev: [Int32: RawProcessSample] = [
            700: RawProcessSample(pid: 700, ppid: 1, uid: 501, name: "ollama", executablePath: "/opt/homebrew/bin/ollama", cpuTimeNs: 1_000_000_000, idleWakeups: 100, diskIOBytes: 0, memoryBytes: 4_000_000_000, timestamp: t0)
        ]
        let curr: [RawProcessSample] = [
            RawProcessSample(pid: 700, ppid: 1, uid: 501, name: "ollama", executablePath: "/opt/homebrew/bin/ollama", cpuTimeNs: 3_000_000_000, idleWakeups: 500, diskIOBytes: 0, memoryBytes: 4_000_000_000, timestamp: t1)
        ]
        let battery = BatterySnapshot(hasBattery: true, percentage: 70, state: .battery, systemWatts: 24.0, remainingWh: 48.0)

        let baselineItems = scorer.computeItems(previousSamples: prev, currentSamples: curr, runningApps: [], sleepAssertionPIDs: [], battery: battery, learnedParams: .physicalDefaults)
        let adaptedItems = scorer.computeItems(previousSamples: prev, currentSamples: curr, runningApps: [], sleepAssertionPIDs: [], battery: battery, learnedParams: params)

        let baseOllamaW = baselineItems.first?.estimatedWatts ?? 0
        let adaptedOllamaW = adaptedItems.first?.estimatedWatts ?? 0
        #expect(adaptedOllamaW > baseOllamaW + 5.0)
    }

    @Test("Model persists learned weights to JSON and reloads accurately")
    func persistsAndReloadsLearnedState() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wattmac-ml-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let modelA = AdaptivePowerModel(storageURL: tempURL)
        let f = PowerFeatureVector(
            brightness: 0.9,
            totalCPUPercent: 150,
            totalWakeupsPerSec: 800,
            totalDiskMBPerSec: 20,
            bluetoothOn: true,
            wifiOn: true,
            lowPowerMode: false
        )
        for _ in 0..<12 {
            modelA.observe(features: f, actualWatts: 18.5)
        }
        modelA.recordCausalSingleAppQuit(appID: "us.zoom.xos", predictedCPUWatts: 2.0, wattsBefore: 16.0, wattsAfter: 10.5)
        modelA.flushToDisk()

        let expected = modelA.currentParameters()
        let modelB = AdaptivePowerModel(storageURL: tempURL)
        let reloaded = modelB.currentParameters()

        #expect(reloaded.sampleCount == expected.sampleCount)
        #expect(reloaded.causalEventCount == expected.causalEventCount)
        #expect(abs(reloaded.wCpuPerCore - expected.wCpuPerCore) < 1e-6)
        #expect(reloaded.appProfiles["us.zoom.xos"] != nil)
    }

    @Test("Remains numerically rock-solid over 1,000 collinear samples (Wi-Fi & BT always ON + random GPU spikes)")
    func collinearityAndSpikeStressStability() {
        let model = AdaptivePowerModel(storageURL: nil)
        var rng = SeededRNG()

        // True Mac: idle 2.8W, screen max 4.2W, CPU 3.1W/core, BT 0.35W, Wi-Fi 0.65W.
        // Wi-Fi and Bluetooth NEVER change (100% collinear with intercept!), plus 5% random +12W GPU spikes!
        for step in 0..<1_000 {
            let b = rng.nextRange(0.35, 0.85)
            let cpu = rng.nextRange(0.0, 200.0)
            let wk = rng.nextRange(80.0, 1400.0)
            let disk = rng.nextRange(0.0, 40.0)
            let f = PowerFeatureVector(
                brightness: b,
                totalCPUPercent: cpu,
                totalWakeupsPerSec: wk,
                totalDiskMBPerSec: disk,
                bluetoothOn: true, // Always ON!
                wifiOn: true,      // Always ON!
                lowPowerMode: false
            )
            let spike = (step % 20 == 0) ? 12.0 : 0.0
            let trueW = 2.8 + 4.2 * (b * b) + 3.1 * (cpu / 100.0) + 0.40 * (wk / 1000.0) + 0.9 * (disk / 100.0) + 0.35 + 0.65 + rng.nextRange(-0.2, 0.2) + spike
            model.observe(features: f, actualWatts: trueW)
        }

        let learned = model.currentParameters()
        print(String(
            format: "[ML Collinear 1000x] EMA Err: %.2fW | Idle: %.2f | Screen: %.2f (true 4.20) | CPU: %.2f (true 3.10) | BT: %.2f | WiFi: %.2f",
            learned.emaAbsErrorWatts, learned.wIdle, learned.wScreenFull, learned.wCpuPerCore, learned.wBluetooth, learned.wWifi
        ))

        // Must NEVER explode or slam screen into max bound 8.0W!
        #expect(learned.wScreenFull > 3.2 && learned.wScreenFull < 5.2)
        #expect(learned.wCpuPerCore > 2.6 && learned.wCpuPerCore < 3.6)
        #expect(learned.emaAbsErrorWatts < 1.3)
        // Total constant baseline (idle + BT + WiFi) must stay accurate (~3.8W true)
        let totalBaseline = learned.wIdle + learned.wBluetooth + learned.wWifi
        #expect(abs(totalBaseline - 3.8) < 0.7)
    }

    private func evaluateMAE(
        model: AdaptivePowerModel,
        profile: (name: String, idle: Double, screen: Double, cpu: Double, wk: Double, disk: Double, bt: Double, wifi: Double),
        count: Int,
        rng: inout SeededRNG
    ) -> Double {
        let params = model.currentParameters()
        var totalErr = 0.0
        for _ in 0..<count {
            let f = PowerFeatureVector(
                brightness: rng.nextRange(0.20, 1.0),
                totalCPUPercent: rng.nextRange(5.0, 280.0),
                totalWakeupsPerSec: rng.nextRange(50.0, 2000.0),
                totalDiskMBPerSec: rng.nextRange(0.0, 80.0),
                bluetoothOn: rng.nextDouble() > 0.5,
                wifiOn: rng.nextDouble() > 0.3,
                lowPowerMode: false
            )
            let trueW = profile.idle
                + profile.screen * (f.brightness * f.brightness)
                + profile.cpu * (f.totalCPUPercent / 100.0)
                + profile.wk * (f.totalWakeupsPerSec / 1000.0)
                + profile.disk * (f.totalDiskMBPerSec / 100.0)
                + (f.bluetoothOn ? profile.bt : 0)
                + (f.wifiOn ? profile.wifi : 0)
            let predW = params.predictTotalWatts(for: f)
            totalErr += abs(trueW - predW)
        }
        return totalErr / Double(count)
    }
}
