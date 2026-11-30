import Foundation
import Testing
@testable import WattMacCore

@Suite("Battery Physics & Scenario Simulations")
struct BatterySimulationTests {
    private struct ScenarioResult {
        let name: String
        let macProfile: String
        let totalWatts: Double
        let measuredAppsWatts: Double
        let measuredBgWatts: Double
        let residualOSWatts: Double
        let totalCleanWatts: Double
        let totalCleanPct: Int
        let projectedWatts: Double
        let gainMinutes: Int?
        let itemCount: Int
    }

    private func runScenario(
        name: String,
        macProfile: String,
        battery: BatterySnapshot,
        apps: [RunningAppInfo],
        processes: [(pid: Int32, ppid: Int32, name: String, path: String?, cpuPct: Double, wakeupsPerSec: Double, diskMBps: Double, memMB: Double)],
        sleepPIDs: Set<Int32> = []
    ) -> (ScenarioResult, [AppEnergyItem]) {
        let scorer = EnergyScorer(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))
        let dt: Double = 2.0
        let t0 = Date(timeIntervalSince1970: 10_000)
        let t1 = t0.addingTimeInterval(dt)

        var prev: [Int32: RawProcessSample] = [:]
        var curr: [RawProcessSample] = []

        for p in processes {
            let memBytes = UInt64(max(0, p.memMB) * 1024 * 1024)
            let baseCpuNs: UInt64 = 1_000_000_000
            let deltaCpuNs = UInt64(max(0, p.cpuPct) / 100.0 * dt * 1_000_000_000.0)
            let deltaWkups = UInt64(max(0, p.wakeupsPerSec) * dt)
            let deltaDisk = UInt64(max(0, p.diskMBps) * 1024 * 1024 * dt)

            prev[p.pid] = RawProcessSample(
                pid: p.pid, ppid: p.ppid, uid: 501, name: p.name, executablePath: p.path,
                cpuTimeNs: baseCpuNs, idleWakeups: 100, diskIOBytes: 0, memoryBytes: memBytes, timestamp: t0
            )
            curr.append(
                RawProcessSample(
                    pid: p.pid, ppid: p.ppid, uid: 501, name: p.name, executablePath: p.path,
                    cpuTimeNs: baseCpuNs + deltaCpuNs, idleWakeups: 100 + deltaWkups, diskIOBytes: deltaDisk,
                    memoryBytes: memBytes, timestamp: t1
                )
            )
        }

        let items = scorer.computeItems(
            previousSamples: prev,
            currentSamples: curr,
            runningApps: apps,
            sleepAssertionPIDs: sleepPIDs,
            battery: battery
        )

        let appsW = items.filter { $0.kind == .application }.reduce(0.0) { $0 + $1.estimatedWatts }
        let bgW = items.filter { $0.kind == .background }.reduce(0.0) { $0 + $1.estimatedWatts }
        let totalCleanW = appsW + bgW
        let residualW = max(0, battery.systemWatts - totalCleanW)
        let pct = battery.systemWatts > 0.1 ? Int((min(totalCleanW / battery.systemWatts, 0.90) * 100.0).rounded()) : 0
        let floor = max(4.8, battery.estimatedIdleBaselineWatts)
        let projectedW = battery.systemWatts > 0.1 ? max(floor, battery.systemWatts - totalCleanW) : 0
        let gain = battery.estimatedGainMinutes(savingWatts: totalCleanW)

        let summary = ScenarioResult(
            name: name,
            macProfile: macProfile,
            totalWatts: battery.systemWatts,
            measuredAppsWatts: appsW,
            measuredBgWatts: bgW,
            residualOSWatts: residualW,
            totalCleanWatts: totalCleanW,
            totalCleanPct: pct,
            projectedWatts: projectedW,
            gainMinutes: gain,
            itemCount: items.count
        )
        return (summary, items)
    }

    @Test("Simulates 10 real-world MacBook battery scenarios and validates physical plausibility")
    func realWorldScenariosAudit() {
        var results: [ScenarioResult] = []

        // 1. Ultra-light reading on MacBook Air M3 (52Wh battery, 75% => 39Wh, 6.2W total)
        let s1 = runScenario(
            name: "1. Lecture web légère",
            macProfile: "MBA 52Wh (75%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 75, state: .battery, systemWatts: 6.2, batteryFlowWatts: -6.2, remainingWh: 39.0, maxWh: 52.0),
            apps: [
                RunningAppInfo(pid: 10, name: "Safari", bundleIdentifier: "com.apple.Safari", bundlePath: "/Applications/Safari.app", isActive: true, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 11, name: "Notes", bundleIdentifier: "com.apple.Notes", bundlePath: "/System/Applications/Notes.app", isActive: false, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (10, 1, "Safari", "/Applications/Safari.app/Contents/MacOS/Safari", 4.0, 45, 0.2, 420),
                (11, 1, "Notes", "/System/Applications/Notes.app/Contents/MacOS/Notes", 0.2, 5, 0, 110)
            ]
        )
        results.append(s1.0)
        // Almost idle: saving should be small (< 1W), gain modest (< 60 min)
        #expect(s1.0.totalCleanWatts < 1.0)
        #expect((s1.0.gainMinutes ?? 0) <= 60)

        // 2. Office multitasking with 6 mostly idle open apps at 11.5W (high display brightness!)
        let s2 = runScenario(
            name: "2. Bureautique (6 apps idle, écran fort)",
            macProfile: "MBP14 70Wh (68%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 68, state: .battery, systemWatts: 11.5, batteryFlowWatts: -11.5, remainingWh: 47.6, maxWh: 70.0),
            apps: [
                RunningAppInfo(pid: 20, name: "Chrome", bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Chrome.app", isActive: true, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 21, name: "Slack", bundleIdentifier: "com.tinyspeck.slackmacgap", bundlePath: "/Applications/Slack.app", isActive: false, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 22, name: "Notion", bundleIdentifier: "notion.id", bundlePath: "/Applications/Notion.app", isActive: false, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 23, name: "Spotify", bundleIdentifier: "com.spotify.client", bundlePath: "/Applications/Spotify.app", isActive: false, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 24, name: "Mail", bundleIdentifier: "com.apple.mail", bundlePath: "/System/Applications/Mail.app", isActive: false, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 25, name: "Figma", bundleIdentifier: "com.figma.Desktop", bundlePath: "/Applications/Figma.app", isActive: false, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (20, 1, "Chrome", "/Applications/Chrome.app/Contents/MacOS/Chrome", 6.0, 120, 0.5, 1400),
                (21, 1, "Slack", "/Applications/Slack.app/Contents/MacOS/Slack", 2.5, 80, 0.1, 850),
                (22, 1, "Notion", "/Applications/Notion.app/Contents/MacOS/Notion", 1.5, 40, 0, 620),
                (23, 1, "Spotify", "/Applications/Spotify.app/Contents/MacOS/Spotify", 3.0, 90, 0.2, 480),
                (24, 1, "Mail", "/System/Applications/Mail.app/Contents/MacOS/Mail", 0.4, 15, 0, 220),
                (25, 1, "Figma", "/Applications/Figma.app/Contents/MacOS/Figma", 1.2, 30, 0, 950)
            ]
        )
        results.append(s2.0)
        // Total CPU is ~14.6% => should be ~0.8W, NOT 8W! Residual ~10.7W is display/OS.
        #expect(s2.0.totalCleanWatts < 2.0)
        #expect((s2.0.gainMinutes ?? 0) < 45)

        // 3. Video call (Zoom + Chrome video tabs) — real active drain at 22W
        let s3 = runScenario(
            name: "3. Visio Zoom + Chrome vidéo",
            macProfile: "MBP14 70Wh (60%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 60, state: .battery, systemWatts: 22.0, batteryFlowWatts: -22.0, remainingWh: 42.0, maxWh: 70.0),
            apps: [
                RunningAppInfo(pid: 30, name: "Zoom", bundleIdentifier: "us.zoom.xos", bundlePath: "/Applications/zoom.us.app", isActive: true, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 31, name: "Google Chrome", bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Google Chrome.app", isActive: false, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (30, 1, "zoom.us", "/Applications/zoom.us.app/Contents/MacOS/zoom.us", 75.0, 900, 1.0, 900),
                (31, 1, "Google Chrome", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", 15.0, 180, 0.5, 600),
                (32, 1, "Google Chrome Helper", "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", 85.0, 650, 2.0, 1800)
            ],
            sleepPIDs: [30, 32]
        )
        results.append(s3.0)
        #expect(s3.0.totalCleanWatts > 4.0 && s3.0.totalCleanWatts < 9.0)
        #expect((s3.0.gainMinutes ?? 0) >= 25 && (s3.0.gainMinutes ?? 0) <= 120)

        // 4. Heavy dev session (Xcode + Docker + 6 Node workers + Ollama) at 36W
        let s4 = runScenario(
            name: "4. Dev lourd (Xcode + Docker + Node + Ollama)",
            macProfile: "MBP16 100Wh (70%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 70, state: .battery, systemWatts: 36.0, batteryFlowWatts: -36.0, remainingWh: 70.0, maxWh: 100.0),
            apps: [
                RunningAppInfo(pid: 40, name: "Xcode", bundleIdentifier: "com.apple.dt.Xcode", bundlePath: "/Applications/Xcode.app", isActive: true, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 41, name: "Docker Desktop", bundleIdentifier: "com.docker.docker", bundlePath: "/Applications/Docker.app", isActive: false, isHidden: true, isRegularApp: false)
            ],
            processes: [
                (40, 1, "Xcode", "/Applications/Xcode.app/Contents/MacOS/Xcode", 180.0, 1200, 45.0, 4200),
                (41, 1, "Docker", "/Applications/Docker.app/Contents/MacOS/Docker", 65.0, 800, 12.0, 3100),
                (42, 1, "ollama", "/opt/homebrew/bin/ollama", 260.0, 900, 5.0, 6500),
                (43, 1, "node", "/opt/homebrew/bin/node", 22.0, 220, 2.0, 450),
                (44, 1, "node", "/opt/homebrew/bin/node", 18.0, 180, 1.0, 380),
                (45, 1, "node", "/opt/homebrew/bin/node", 15.0, 150, 0.5, 320)
            ]
        )
        results.append(s4.0)
        // Energy conservation: total attributed cannot exceed systemWatts - baseline (36 - 6 = 30W)
        #expect(s4.0.totalCleanWatts <= 30.01)
        #expect(s4.0.totalCleanWatts >= 12.0)

        // 5. Silent background vampires (no heavy GUI app, 12 sneaky background workers)
        var bgProcs: [(Int32, Int32, String, String?, Double, Double, Double, Double)] = [
            (50, 1, "Safari", "/Applications/Safari.app/Contents/MacOS/Safari", 2.0, 20, 0, 300)
        ]
        for i in Int32(0)..<6 {
            bgProcs.append((51 + i, 1, "node", "/opt/homebrew/bin/node", 8.0, 140, 0.5, 180))
        }
        for i in Int32(0)..<4 {
            bgProcs.append((60 + i, 1, "python3", "/opt/homebrew/bin/python3", 10.0, 160, 1.0, 240))
        }
        bgProcs.append((70, 1, "OneDrive", "/Applications/OneDrive.app/Contents/MacOS/OneDrive", 12.0, 300, 8.0, 500))

        let s5 = runScenario(
            name: "5. Processus de fond vampires (11 workers)",
            macProfile: "MBP14 70Wh (65%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 65, state: .battery, systemWatts: 16.5, batteryFlowWatts: -16.5, remainingWh: 45.5, maxWh: 70.0),
            apps: [
                RunningAppInfo(pid: 50, name: "Safari", bundleIdentifier: "com.apple.Safari", bundlePath: "/Applications/Safari.app", isActive: true, isHidden: false, isRegularApp: true),
                RunningAppInfo(pid: 70, name: "OneDrive", bundleIdentifier: "com.microsoft.OneDrive", bundlePath: "/Applications/OneDrive.app", isActive: false, isHidden: true, isRegularApp: false)
            ],
            processes: bgProcs
        )
        results.append(s5.0)
        // Background drain MUST clearly dominate GUI apps in this scenario!
        #expect(s5.0.measuredBgWatts > s5.0.measuredAppsWatts * 5.0)
        #expect(s5.0.measuredBgWatts >= 2.5)

        // 6. Low battery (12%, only 7.2 Wh remaining) at 18W
        let s6 = runScenario(
            name: "6. Batterie faible (12%, 7.2 Wh restants)",
            macProfile: "MBP14 60Wh (12%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 12, state: .battery, systemWatts: 18.0, batteryFlowWatts: -18.0, remainingWh: 7.2, maxWh: 60.0),
            apps: [
                RunningAppInfo(pid: 80, name: "Chrome", bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Chrome.app", isActive: true, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (80, 1, "Chrome", "/Applications/Chrome.app/Contents/MacOS/Chrome", 140.0, 1200, 4.0, 2200)
            ]
        )
        results.append(s6.0)
        // With only 7.2 Wh left, even saving 4.5W only gives ~8–15 minutes, never hours!
        #expect((s6.0.gainMinutes ?? 0) >= 4 && (s6.0.gainMinutes ?? 0) <= 25)

        // 7. Worn battery (74% health, 38 Wh full capacity, 50% charge = 19 Wh) vs new battery (70 Wh, 50% = 35 Wh)
        let wornBatt = BatterySnapshot(hasBattery: true, percentage: 50, state: .battery, systemWatts: 18.0, batteryFlowWatts: -18.0, remainingWh: 19.0, maxWh: 38.0, healthPercentage: 74)
        let newBatt = BatterySnapshot(hasBattery: true, percentage: 50, state: .battery, systemWatts: 18.0, batteryFlowWatts: -18.0, remainingWh: 35.0, maxWh: 70.0, healthPercentage: 100)
        let wornGain = wornBatt.estimatedGainMinutes(savingWatts: 5.0) ?? 0
        let newGain = newBatt.estimatedGainMinutes(savingWatts: 5.0) ?? 0
        #expect(wornGain > 0 && newGain > wornGain)
        #expect(abs(Double(newGain) / Double(wornGain) - (35.0 / 19.0)) < 0.15)

        // 8. Extreme multi-core CPU spike (800% CPU across 8 cores) at 28W — verify clamping!
        let s8 = runScenario(
            name: "8. Build 8 cœurs saturés (800% CPU)",
            macProfile: "MBP14 70Wh (80%)",
            battery: BatterySnapshot(hasBattery: true, percentage: 80, state: .battery, systemWatts: 28.0, batteryFlowWatts: -28.0, remainingWh: 56.0, maxWh: 70.0),
            apps: [
                RunningAppInfo(pid: 90, name: "swiftc", bundleIdentifier: nil, bundlePath: nil, isActive: false, isHidden: true, isRegularApp: false)
            ],
            processes: [
                (90, 1, "swift-frontend", "/usr/local/bin/swift-frontend", 800.0, 4000, 120.0, 4500)
            ]
        )
        results.append(s8.0)
        // Must clamp cleanly to 28 - 6 = 22W max, never exceed 28W!
        #expect(s8.0.totalCleanWatts <= 22.01)
        #expect(s8.0.projectedWatts >= 6.0)

        // 9. Plugged-in / Charging at 15W system load
        let s9 = runScenario(
            name: "9. Branché en charge (15 W)",
            macProfile: "MBP14 70Wh (45% Charge)",
            battery: BatterySnapshot(hasBattery: true, percentage: 45, state: .charging, systemWatts: 15.0, batteryFlowWatts: 28.0, remainingWh: 31.5, maxWh: 70.0),
            apps: [
                RunningAppInfo(pid: 95, name: "Chrome", bundleIdentifier: "com.google.Chrome", bundlePath: "/Applications/Chrome.app", isActive: true, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (95, 1, "Chrome", "/Applications/Chrome.app/Contents/MacOS/Chrome", 60.0, 500, 1.0, 1500)
            ]
        )
        results.append(s9.0)
        #expect(s9.0.totalCleanWatts > 1.5 && s9.0.totalCleanWatts < 3.0)

        // 10. Desktop Mac (no battery)
        let s10 = runScenario(
            name: "10. Mac de bureau (sans batterie)",
            macProfile: "Mac Studio (Secteur)",
            battery: .unavailable,
            apps: [
                RunningAppInfo(pid: 99, name: "Blender", bundleIdentifier: "org.blenderfoundation.blender", bundlePath: "/Applications/Blender.app", isActive: true, isHidden: false, isRegularApp: true)
            ],
            processes: [
                (99, 1, "Blender", "/Applications/Blender.app/Contents/MacOS/Blender", 250.0, 600, 10.0, 3500)
            ]
        )
        results.append(s10.0)
        #expect(s10.0.gainMinutes == nil)
        #expect(!s10.0.totalCleanWatts.isNaN && !s10.0.totalCleanWatts.isInfinite)

        // Print formatted simulation report for inspection
        print("\n================ WATTMAC SIMULATION REPORT ================")
        for r in results {
            let gainStr = r.gainMinutes.map { BatterySnapshot.formatGain(minutes: $0) } ?? "—"
            let line = String(
                format: "%-42s | %-20s | Total: %5.1fW | Apps: %4.1fW | Fond: %4.1fW | Écran/OS: %4.1fW | Clean: -%4.1fW (-%2d%%) -> %4.1fW | Gain: %@",
                (r.name as NSString).utf8String!,
                (r.macProfile as NSString).utf8String!,
                r.totalWatts, r.measuredAppsWatts, r.measuredBgWatts, r.residualOSWatts,
                r.totalCleanWatts, r.totalCleanPct, r.projectedWatts, gainStr
            )
            print(line)
        }
        print("===========================================================\n")
    }

    @Test("Mathematical invariants: conservation of energy, monotonicity, and counter wrap safety")
    func mathematicalInvariantsAndStressSweep() {
        let scorer = EnergyScorer(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))

        // Sweep across 25 combinations of systemWatts (5W..45W) x CPU loads (0%..600%)
        let wattLevels: [Double] = [5.0, 9.0, 14.0, 22.0, 38.0]
        let cpuLevels: [Double] = [0.0, 5.0, 35.0, 150.0, 500.0]

        for sysW in wattLevels {
            let battery = BatterySnapshot(
                hasBattery: true, percentage: 70, state: .battery,
                systemWatts: sysW, batteryFlowWatts: -sysW, remainingWh: 42.0, maxWh: 60.0
            )

            // Monotonicity of gain wrt saved Watts
            var prevGain = 0
            for saveW in stride(from: 0.5, through: sysW, by: 1.5) {
                let g = battery.estimatedGainMinutes(savingWatts: saveW) ?? 0
                #expect(g >= prevGain)
                prevGain = g
            }

            for cpu in cpuLevels {
                let t0 = Date(timeIntervalSince1970: 5_000)
                let t1 = t0.addingTimeInterval(2.0)
                let app = RunningAppInfo(pid: 200, name: "App", bundleIdentifier: "com.test.app", bundlePath: "/Applications/App.app", isActive: true, isHidden: false, isRegularApp: true)
                let prev: [Int32: RawProcessSample] = [
                    200: RawProcessSample(pid: 200, ppid: 1, uid: 501, name: "App", executablePath: "/Applications/App.app/Contents/MacOS/App", cpuTimeNs: 100, idleWakeups: 10, diskIOBytes: 0, memoryBytes: 500_000_000, timestamp: t0)
                ]
                let curr: [RawProcessSample] = [
                    RawProcessSample(pid: 200, ppid: 1, uid: 501, name: "App", executablePath: "/Applications/App.app/Contents/MacOS/App", cpuTimeNs: 100 + UInt64(cpu / 100.0 * 2.0 * 1e9), idleWakeups: 10 + UInt64(cpu * 8.0), diskIOBytes: 0, memoryBytes: 500_000_000, timestamp: t1)
                ]

                let items = scorer.computeItems(previousSamples: prev, currentSamples: curr, runningApps: [app], sleepAssertionPIDs: [], battery: battery)
                let sumW = items.reduce(0.0) { $0 + $1.estimatedWatts }
                let sumPct = items.reduce(0.0) { $0 + $1.percentOfTotalDraw }

                #expect(!sumW.isNaN && !sumW.isInfinite)
                #expect(sumW >= 0)
                #expect(sumW <= max(0, sysW - battery.estimatedIdleBaselineWatts) + 0.05)
                #expect(sumPct <= 1.01)
            }
        }

        // Edge case: counter wrap-around (current < previous) & zero dt must not crash or overflow
        let t = Date(timeIntervalSince1970: 8_000)
        let app = RunningAppInfo(pid: 300, name: "EdgeApp", bundleIdentifier: "com.test.edge", bundlePath: "/Applications/Edge.app", isActive: false, isHidden: false, isRegularApp: true)
        let prevWrap: [Int32: RawProcessSample] = [
            300: RawProcessSample(pid: 300, ppid: 1, uid: 501, name: "EdgeApp", executablePath: nil, cpuTimeNs: 9_000_000_000, idleWakeups: 9_000, diskIOBytes: 9_000_000, memoryBytes: 100_000_000, timestamp: t)
        ]
        let currWrap: [RawProcessSample] = [
            RawProcessSample(pid: 300, ppid: 1, uid: 501, name: "EdgeApp", executablePath: nil, cpuTimeNs: 100, idleWakeups: 5, diskIOBytes: 10, memoryBytes: 100_000_000, timestamp: t.addingTimeInterval(1.0))
        ]
        let edgeItems = scorer.computeItems(
            previousSamples: prevWrap,
            currentSamples: currWrap,
            runningApps: [app],
            sleepAssertionPIDs: [],
            battery: BatterySnapshot(hasBattery: true, percentage: 50, state: .battery, systemWatts: 10.0, remainingWh: 30.0)
        )
        #expect(edgeItems.count == 1)
        #expect(edgeItems[0].cpuPercent == 0)
        #expect(edgeItems[0].wakeupsPerSec == 0)
    }
}
