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

    @Test("seedBaseline preserves sustained-upload timer across 60s background gaps without orphan keys")
    func seedBaselinePreservesSustainedTimer() {
        var thresholds = OutboundAnomalyDetector.Thresholds()
        thresholds.sustainedOutBytesPerSec = 100 * 1024
        thresholds.sustainedDurationSeconds = 30
        let detector = OutboundAnomalyDetector(
            safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"),
            thresholds: thresholds
        )

        let t0 = Date(timeIntervalSince1970: 30_000)
        let proc = RawProcessSample(
            pid: 7777, ppid: 1, uid: 501, name: "backup_daemon",
            executablePath: "/opt/homebrew/bin/backup_daemon",
            cpuTimeNs: 0, idleWakeups: 0, diskIOBytes: 0, memoryBytes: 30_000_000, timestamp: t0
        )

        // Cycle 1 (0s -> 2s): 200 KB/s outbound -> starts sustained timer (watch)
        detector.seedBaseline(networkSamples: [
            RawNetworkSample(pid: 7777, processName: "backup_daemon", bytesIn: 0, bytesOut: 0, timestamp: t0)
        ])
        let r1 = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 7777, processName: "backup_daemon", bytesIn: 10_000, bytesOut: 400_000, timestamp: t0.addingTimeInterval(2))
            ],
            processSamples: [proc],
            runningApps: [],
            trustedIDs: [],
            frozenIDs: [],
            now: t0.addingTimeInterval(2)
        )
        #expect(r1.snapshot.watchCount == 1)
        #expect(r1.alerts.isEmpty)

        // Cycle 2 (60s -> 62s): seedBaseline MUST NOT reset sustainedUploadStart!
        detector.seedBaseline(networkSamples: [
            RawNetworkSample(pid: 7777, processName: "backup_daemon", bytesIn: 20_000, bytesOut: 12_000_000, timestamp: t0.addingTimeInterval(60))
        ])
        let r2 = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 7777, processName: "backup_daemon", bytesIn: 22_000, bytesOut: 12_450_000, timestamp: t0.addingTimeInterval(62))
            ],
            processSamples: [proc],
            runningApps: [],
            trustedIDs: [],
            frozenIDs: [],
            now: t0.addingTimeInterval(62)
        )
        #expect(r2.snapshot.alertCount == 1)
        #expect(r2.alerts.count == 1)
    }

    @Test("Parses lsof remote IPv4/IPv6 TCP and UDP endpoints, skips localhost and deduplicates")
    func parsesLsofRemoteEndpoints() {
        let sampleOutput = """
        COMMAND   PID  USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        Chrome   1234 timeo   42u  IPv4 0x1234567890abcdef      0t0  TCP 192.168.1.12:51234->142.250.74.206:443 (ESTABLISHED)
        Chrome   1234 timeo   43u  IPv4 0x1234567890abcde0      0t0  TCP 192.168.1.12:51235->142.250.74.206:443 (ESTABLISHED)
        Chrome   1234 timeo   44u  IPv6 0x1234567890abcde1      0t0  UDP [fe80::1]:55555->[2606:4700:4700::1111]:443
        Chrome   1234 timeo   45u  IPv4 0x1234567890abcde2      0t0  TCP 127.0.0.1:50000->127.0.0.1:8080 (ESTABLISHED)
        Chrome   1234 timeo   46u  IPv4 0x1234567890abcde3      0t0  TCP *:8080 (LISTEN)
        """

        let endpoints = NetworkFlowScanner.parseLsofEndpoints(sampleOutput)
        #expect(endpoints.count == 2)

        let httpsEp = endpoints.first { $0.remoteHost == "142.250.74.206" }
        #expect(httpsEp?.connectionCount == 2)
        #expect(httpsEp?.serviceHint == "HTTPS")
        #expect(httpsEp?.state == "ESTABLISHED")

        let quicEp = endpoints.first { $0.remoteHost == "2606:4700:4700::1111" }
        #expect(quicEp?.transport == "UDP")
        #expect(quicEp?.serviceHint == "QUIC")
    }
}
