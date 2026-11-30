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

    @Test("Identifies server organizations and assigns contextual Normal / Cloud / Check verdicts")
    func classifiesEndpointsWithAppContext() {
        // 1. Claude -> Anthropic official CIDR on 443 -> Normal
        let claudeAnthropic = EndpointIntelligence.classify(
            host: "160.79.104.10",
            port: "443",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "Claude",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            kind: .application
        )
        #expect(claudeAnthropic.organization == "Anthropic")
        #expect(claudeAnthropic.verdict == .expected)

        // 2. Claude -> Cloudflare edge on 443 -> Normal
        let claudeCF = EndpointIntelligence.classify(
            host: "104.18.10.2",
            port: "443",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "Claude",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            kind: .application
        )
        #expect(claudeCF.organization == "Cloudflare")
        #expect(claudeCF.verdict == .expected)

        // 3. Claude -> Known AWS IP on weird non-standard port 4444 -> À vérifier
        let claudeWeirdPort = EndpointIntelligence.classify(
            host: "52.10.20.30",
            port: "4444",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "Claude",
            bundleIdentifier: "com.anthropic.claudefordesktop",
            kind: .application
        )
        #expect(claudeWeirdPort.organization == "Amazon AWS")
        #expect(claudeWeirdPort.verdict == .unusual)

        // 4. Google Drive -> Google PTR -> Normal
        let driveGoogle = EndpointIntelligence.classify(
            host: "142.250.74.206",
            port: "443",
            transport: "TCP",
            resolvedHostname: "par10s42-in-f14.1e100.net.",
            appName: "Google Drive",
            bundleIdentifier: "com.google.drivefs",
            kind: .application
        )
        #expect(driveGoogle.organization == "Google")
        #expect(driveGoogle.verdict == .expected)

        // 5. Proton Mail -> Proton CIDR -> Normal
        let proton = EndpointIntelligence.classify(
            host: "185.70.40.10",
            port: "443",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "Proton Mail",
            bundleIdentifier: "ch.protonmail.desktop",
            kind: .application
        )
        #expect(proton.organization == "Proton")
        #expect(proton.verdict == .expected)

        // 6. Local LAN & Tailscale VPN -> Normal
        let lan = EndpointIntelligence.classify(
            host: "192.168.1.50",
            port: "8080",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "node",
            bundleIdentifier: nil,
            kind: .background
        )
        #expect(lan.organization == "Réseau local (LAN)")
        #expect(lan.verdict == .expected)

        let tailscale = EndpointIntelligence.classify(
            host: "100.80.12.4",
            port: "443",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "ssh",
            bundleIdentifier: nil,
            kind: .background
        )
        #expect(tailscale.organization == "Tailscale VPN")
        #expect(tailscale.verdict == .expected)

        // 7. Generic app -> AWS on 443 -> Cloud
        let genericAWS = EndpointIntelligence.classify(
            host: "52.10.20.30",
            port: "443",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "MyRandomApp",
            bundleIdentifier: "com.example.random",
            kind: .application
        )
        #expect(genericAWS.organization == "Amazon AWS")
        #expect(genericAWS.verdict == .cloud)

        // 8. Background CLI -> Raw unknown IP on port 4444 -> À vérifier
        let suspicious = EndpointIntelligence.classify(
            host: "203.0.113.42",
            port: "4444",
            transport: "TCP",
            resolvedHostname: nil,
            appName: "unknown_script",
            bundleIdentifier: nil,
            kind: .background
        )
        #expect(suspicious.organization == nil)
        #expect(suspicious.verdict == .unusual)

        // 9. Safari streaming YouTube / Twitch / Netflix via CDN PTR -> dedicated streaming labels
        let yt = EndpointIntelligence.classify(
            host: "173.194.20.10",
            port: "443",
            transport: "UDP",
            resolvedHostname: "rr3---sn-4gxx-25ge.googlevideo.com",
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            kind: .application
        )
        #expect(yt.organization == "YouTube")
        #expect(yt.verdict == .expected)
        #expect(yt.reason == "Streaming YouTube")

        let twitch = EndpointIntelligence.classify(
            host: "52.223.200.10",
            port: "443",
            transport: "TCP",
            resolvedHostname: "video-edge-c2c440.cdg01.abs.hls.ttvnw.net",
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            kind: .application
        )
        #expect(twitch.organization == "Twitch")
        #expect(twitch.verdict == .expected)
        #expect(twitch.reason == "Streaming Twitch")
    }

    @Test("Groups macOS Safari WebKit.Networking under Safari while ignoring iOS CoreSimulator WebKit")
    func groupsSafariWebKitUnderSafari() {
        let detector = OutboundAnomalyDetector(safetyGuard: SafetyGuard(currentPID: 99999, currentBundleID: "com.wattmac.app"))
        let t0 = Date(timeIntervalSince1970: 50_000)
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

        let procs = [
            RawProcessSample(
                pid: 6517, ppid: 1, uid: 501, name: "com.apple.WebKit.Networking",
                executablePath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking",
                cpuTimeNs: 0, idleWakeups: 0, diskIOBytes: 0, memoryBytes: 90_000_000, timestamp: t1
            ),
            RawProcessSample(
                pid: 11212, ppid: 10247, uid: 501, name: "com.apple.WebKit.Networking",
                executablePath: "/private/var/run/com.apple.security.cryptexd/mnt/CoreSimulator/RuntimeRoot/System/Library/ExtensionKit/com.apple.WebKit.Networking",
                cpuTimeNs: 0, idleWakeups: 0, diskIOBytes: 0, memoryBytes: 50_000_000, timestamp: t1
            )
        ]

        _ = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 6517, processName: "com.apple.WebKi", bytesIn: 100_000, bytesOut: 20_000, timestamp: t0),
                RawNetworkSample(pid: 11212, processName: "com.apple.WebKi", bytesIn: 50_000, bytesOut: 10_000, timestamp: t0)
            ],
            processSamples: procs,
            runningApps: [safariApp],
            trustedIDs: [],
            frozenIDs: [],
            now: t0
        )

        let res = detector.analyze(
            networkSamples: [
                RawNetworkSample(pid: 6517, processName: "com.apple.WebKi", bytesIn: 2_100_000, bytesOut: 120_000, timestamp: t1),
                RawNetworkSample(pid: 11212, processName: "com.apple.WebKi", bytesIn: 250_000, bytesOut: 20_000, timestamp: t1)
            ],
            processSamples: procs,
            runningApps: [safariApp],
            trustedIDs: [],
            frozenIDs: [],
            now: t1
        )

        let safariItem = res.snapshot.items.first { $0.bundleIdentifier == "com.apple.Safari" }
        #expect(safariItem != nil)
        #expect(safariItem?.allPIDs.contains(6517) == true)
        #expect(safariItem?.allPIDs.contains(11212) == false)
        #expect((safariItem?.bytesInPerSec ?? 0) > 900_000)
    }

    @Test("Parses nettop per-socket IPv4/IPv6 endpoints with byte volumes and filters target PIDs")
    func parsesNettopSocketEndpoints() {
        let raw = """
        ,bytes_in,bytes_out,
        com.apple.WebKi.6517,2500000,150000,
        tcp4 10.0.0.2:62162<->142.251.39.106:443,1000000,30000,
        udp4 10.0.0.2:62163<->142.251.39.106:443,1400000,40000,
        udp6 fe80::1.55555<->2606:4700:4700::1111.443,80000,12000,
        tcp4 127.0.0.1:50000<->127.0.0.1:8080,5000,5000,
        OtherApp.9999,500000,500000,
        tcp4 10.0.0.2:55000<->160.79.104.10:443,500000,500000,
        """

        let endpoints = NetworkFlowScanner.parseNettopSocketEndpoints(raw, matchingPIDs: [6517])
        #expect(endpoints.count == 3)
        // Highest byte volume sorted first (UDP 1.44 MB > TCP 1.03 MB > IPv6 92 KB)
        #expect(endpoints.first?.transport == "UDP")
        #expect(endpoints.first?.remoteHost == "142.251.39.106")
        #expect(endpoints.first?.bytesIn == 1_400_000)

        let ipv6 = endpoints.first { $0.remoteHost == "2606:4700:4700::1111" }
        #expect(ipv6?.remotePort == "443")
        #expect(ipv6?.transport == "UDP")
        #expect(ipv6?.bytesIn == 80_000)
    }

    @Test("Parses browser tabs and correlates YouTube/Twitch streams with live remote endpoints")
    func parsesAndCorrelatesBrowserTabs() {
        let us = "\u{1F}"
        let rs = "\u{1E}"
        let raw = [
            "1\(us)1\(us)Shedzo/wattmac - GitHub\(us)https://github.com/Shedzo/wattmac",
            "1\(us)0\(us)Comment marche Apple Silicon - YouTube\(us)https://www.youtube.com/watch?v=abc123",
            "1\(us)0\(us)Squeezie - Twitch\(us)https://www.twitch.tv/squeezie"
        ].joined(separator: rs) + rs

        let tabs = BrowserTabInspector.parseTabsOutput(raw)
        #expect(tabs.count == 3)
        #expect(tabs[1].siteName == "YouTube")
        #expect(tabs[1].title == "Comment marche Apple Silicon")
        #expect(tabs[1].category == .video)
        #expect(tabs[2].siteName == "Twitch")
        #expect(tabs[2].title == "Squeezie")

        // Simulate live Twitch video CDN endpoint -> Twitch tab must jump to #1 with live match!
        let twitchEndpoint = NetworkEndpoint(
            transport: "TCP",
            remoteHost: "52.223.200.10",
            remotePort: "443",
            state: "ACTIVE",
            connectionCount: 2,
            bytesIn: 14_500_000,
            bytesOut: 120_000,
            resolvedHostname: "video-edge.cdg01.ttvnw.net",
            organization: "Twitch",
            verdict: .expected,
            verdictReason: "Streaming Twitch"
        )

        let correlated = BrowserTabInspector.correlate(tabs: tabs, endpoints: [twitchEndpoint])
        #expect(correlated.first?.siteName == "Twitch")
        #expect(correlated.first?.isMatchingLiveFlow == true)
        #expect(correlated.first?.matchHint == "Flux détecté")

        let snap = BrowserTabSnapshot(
            browserName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            permissionState: .granted,
            tabs: correlated
        )
        #expect(snap.primaryTab?.siteName == "Twitch")
    }
}
