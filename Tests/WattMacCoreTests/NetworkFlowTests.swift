import Foundation
import Testing
@testable import WattMacCore

@Suite("Network Flow & Outbound Anomaly Tests")
struct NetworkFlowTests {
    @Test("Parses macOS nettop CSV lines including dotted process names and spaces")
    func parsesNettopCSVAccurately() {
        let raw = """
        ,bytes_in,bytes_out,
        launchd.1,0,0,
        io.tailscale.ip.2514,14825,30744,
        Claude Helper.9617,664664,280002,
        Google Drive.89501,72947,61971,
        """

        let samples = NetworkFlowScanner.parseNettopOutput(raw)
        #expect(samples.count == 4)

        let tailscale = samples.first { $0.pid == 2514 }
        #expect(tailscale?.processName == "io.tailscale.ip")
        #expect(tailscale?.bytesIn == 14_825)
        #expect(tailscale?.bytesOut == 30_744)

        let drive = samples.first { $0.pid == 89501 }
        #expect(drive?.processName == "Google Drive")
        #expect(drive?.bytesOut == 61_971)
    }

    @Test("Detects background outbound burst, groups helpers under parent app, and respects trusted whitelist")
    func detectsAbnormalOutboundFlowAndGroupsHelpers() {
        let detector = OutboundAnomalyDetector(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))
        let t0 = Date(timeIntervalSince1970: 20_000)
        let t1 = t0.addingTimeInterval(2.0)

        let claudeApp = RunningAppInfo(
            pid: 9000,
            name: "Claude",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            bundlePath: "/Applications/Claude.app",
            isActive: false,
            isHidden: false,
            isRegularApp: true
        )

        let procSamples = [
            RawProcessSample(
                pid: 9617, ppid: 9000, uid: 501, name: "Claude Helper",
                executablePath: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper",
                cpuTimeNs: 0, idleWakeups: 0, diskIOBytes: 0, memoryBytes: 100_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 4444, ppid: 1, uid: 501, name: "suspicious_uploader",
                executablePath: "/tmp/suspicious_uploader",
                cpuTimeNs: 0, idleWakeups: 0, diskIOBytes: 0, memoryBytes: 40_000_000, timestamp: t1
            )
        ]

        // Baseline snapshot at t0
        _ = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 9617, processName: "Claude Helper", bytesIn: 100_000, bytesOut: 50_000, timestamp: t0),
                RawNetworkSample(pid: 4444, processName: "suspicious_uploader", bytesIn: 1_000, bytesOut: 1_000, timestamp: t0)
            ],
            processSamples: procSamples,
            runningApps: [claudeApp],
            trustedIDs: [],
            frozenIDs: [],
            now: t0
        )

        // At t1 (+2s): suspicious_uploader blasts 5 MB outbound (2.5 MB/s)!
        // Claude Helper only sends 10 KB (5 KB/s) -> normal.
        let result = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 9617, processName: "Claude Helper", bytesIn: 120_000, bytesOut: 60_000, timestamp: t1),
                RawNetworkSample(pid: 4444, processName: "suspicious_uploader", bytesIn: 5_000, bytesOut: 5_001_000, timestamp: t1)
            ],
            processSamples: procSamples,
            runningApps: [claudeApp],
            trustedIDs: [],
            frozenIDs: [],
            now: t1
        )

        #expect(result.snapshot.alertCount == 1)
        #expect(result.alerts.count == 1)
        #expect(result.alerts.first?.displayName == "suspicious_uploader")

        // Verify Claude Helper was grouped cleanly under "Claude"
        let claudeFlow = result.snapshot.items.first { $0.displayName == "Claude" }
        #expect(claudeFlow != nil)
        #expect(claudeFlow?.anomalyLevel == .normal)

        // Verify trusting suspicious_uploader suppresses alert on next tick
        let t2 = t1.addingTimeInterval(2.0)
        let trustedResult = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 4444, processName: "suspicious_uploader", bytesIn: 6_000, bytesOut: 10_001_000, timestamp: t2)
            ],
            processSamples: procSamples,
            runningApps: [claudeApp],
            trustedIDs: ["bg:suspicious_uploader"],
            frozenIDs: [],
            now: t2
        )
        #expect(trustedResult.snapshot.alertCount == 0)
        #expect(trustedResult.alerts.isEmpty)
    }
}
