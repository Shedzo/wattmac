import ApplicationServices
import Foundation

public enum BrowserSiteCategory: String, Sendable, Equatable {
    case video   // YouTube, Twitch, Netflix, Disney+, Prime Video, Canal+, Kick, TikTok…
    case audio   // Spotify, Deezer, SoundCloud, Apple Music
    case social  // X, Instagram, Reddit, Discord, LinkedIn, WhatsApp
    case ai      // Claude, ChatGPT, Gemini, Perplexity
    case dev     // GitHub, GitLab, Vercel, Localhost, Stack Overflow
    case web     // Any other website

    public var symbolName: String {
        switch self {
        case .video: return "play.rectangle.fill"
        case .audio: return "music.note"
        case .social: return "bubble.left.and.bubble.right.fill"
        case .ai: return "sparkles"
        case .dev: return "chevron.left.forwardslash.chevron.right"
        case .web: return "globe"
        }
    }
}

public enum BrowserTabPermissionState: Sendable, Equatable {
    case granted
    case needsPermission
    case denied
    case unsupported
}

public struct BrowserTabInfo: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let url: String
    public let domain: String
    public let siteName: String
    public let category: BrowserSiteCategory
    public let windowIndex: Int
    public let isActive: Bool
    public let isMatchingLiveFlow: Bool
    public let matchHint: String?

    public init(
        id: String,
        title: String,
        url: String,
        domain: String,
        siteName: String,
        category: BrowserSiteCategory,
        windowIndex: Int,
        isActive: Bool,
        isMatchingLiveFlow: Bool = false,
        matchHint: String? = nil
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.domain = domain
        self.siteName = siteName
        self.category = category
        self.windowIndex = windowIndex
        self.isActive = isActive
        self.isMatchingLiveFlow = isMatchingLiveFlow
        self.matchHint = matchHint
    }

    public func withLiveMatch(_ matched: Bool, hint: String?) -> BrowserTabInfo {
        BrowserTabInfo(
            id: id,
            title: title,
            url: url,
            domain: domain,
            siteName: siteName,
            category: category,
            windowIndex: windowIndex,
            isActive: isActive,
            isMatchingLiveFlow: matched,
            matchHint: hint
        )
    }
}

public struct BrowserTabSnapshot: Sendable, Equatable {
    public let browserName: String
    public let bundleIdentifier: String
    public let permissionState: BrowserTabPermissionState
    public let tabs: [BrowserTabInfo]
    public let capturedAt: Date

    public init(
        browserName: String,
        bundleIdentifier: String,
        permissionState: BrowserTabPermissionState,
        tabs: [BrowserTabInfo] = [],
        capturedAt: Date = Date()
    ) {
        self.browserName = browserName
        self.bundleIdentifier = bundleIdentifier
        self.permissionState = permissionState
        self.tabs = tabs
        self.capturedAt = capturedAt
    }

    /// Best single tab summarizing what this browser is currently streaming or viewing (for inline row badge).
    public var primaryTab: BrowserTabInfo? {
        tabs.first(where: \.isMatchingLiveFlow)
            ?? tabs.first(where: { $0.isActive && $0.windowIndex == 1 })
            ?? tabs.first(where: { $0.category == .video || $0.category == .audio })
            ?? tabs.first(where: \.isActive)
            ?? tabs.first
    }
}

/// On-demand, privacy-respecting macOS browser tab inspector.
/// Uses `AEDeterminePermissionToAutomateTarget` to probe Automation permission silently (zero surprise popups),
/// reads open tabs from Safari / Chrome / Arc / Brave / Edge / Vivaldi / Opera when authorized,
/// and cross-matches open pages (YouTube, Twitch, Netflix, GitHub, etc.) with live network flows.
public final class BrowserTabInspector: @unchecked Sendable {
    private enum BrowserKind {
        case safari
        case chromium
        case arc
    }

    private static let supportedBrowsers: [String: BrowserKind] = [
        "com.apple.Safari": .safari,
        "com.apple.SafariTechnologyPreview": .safari,
        "com.google.Chrome": .chromium,
        "com.google.Chrome.canary": .chromium,
        "com.brave.Browser": .chromium,
        "com.microsoft.edgemac": .chromium,
        "com.vivaldi.Vivaldi": .chromium,
        "com.operasoftware.Opera": .chromium,
        "company.thebrowser.Browser": .arc
    ]

    public init() {}

    public static func isBrowser(appName: String, bundleIdentifier: String?) -> Bool {
        if let bundle = bundleIdentifier, supportedBrowsers[bundle] != nil {
            return true
        }
        let lower = appName.lowercased()
        let bundleLower = (bundleIdentifier ?? "").lowercased()
        return lower.contains("safari") || lower.contains("chrome") || lower.contains("firefox")
            || lower.contains("arc") || lower.contains("brave") || lower.contains("edge")
            || lower.contains("zen") || lower.contains("vivaldi") || lower.contains("opera")
            || bundleLower.contains("firefox") || bundleLower.contains("zen-browser")
    }

    public static func supportsTabInspection(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return supportedBrowsers[bundleIdentifier] != nil
    }

    /// Checks macOS Automation TCC permission for a browser.
    /// When `promptIfNeeded == false`, this is a fast local lookup (< 0.2ms) with ZERO user popups.
    public func checkPermission(forBundleID bundleID: String, promptIfNeeded: Bool = false) -> BrowserTabPermissionState {
        guard Self.supportedBrowsers[bundleID] != nil else {
            return .unsupported
        }
        var targetDesc = AEDesc()
        let bytes = Array(bundleID.utf8)
        let createStatus = bytes.withUnsafeBytes { rawBuf -> OSErr in
            AECreateDesc(DescType(typeApplicationBundleID), rawBuf.baseAddress, rawBuf.count, &targetDesc)
        }
        guard createStatus == noErr else { return .needsPermission }
        defer { AEDisposeDesc(&targetDesc) }

        let status = AEDeterminePermissionToAutomateTarget(
            &targetDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            promptIfNeeded
        )
        switch status {
        case OSStatus(noErr):
            return .granted
        case OSStatus(errAEEventWouldRequireUserConsent):
            return .needsPermission
        case OSStatus(errAEEventNotPermitted):
            return .denied
        default:
            return promptIfNeeded ? .denied : .needsPermission
        }
    }

    /// Captures open tabs for a supported browser and correlates them against live `endpoints`.
    /// Never triggers a macOS permission dialog unless `promptIfNeeded == true`.
    public func inspect(
        browserName: String,
        bundleIdentifier: String?,
        endpoints: [NetworkEndpoint],
        promptIfNeeded: Bool = false
    ) -> BrowserTabSnapshot {
        guard let bundleID = bundleIdentifier, let kind = Self.supportedBrowsers[bundleID] else {
            return BrowserTabSnapshot(
                browserName: browserName,
                bundleIdentifier: bundleIdentifier ?? "",
                permissionState: .unsupported
            )
        }

        let perm = checkPermission(forBundleID: bundleID, promptIfNeeded: promptIfNeeded)
        guard perm == .granted else {
            return BrowserTabSnapshot(
                browserName: browserName,
                bundleIdentifier: bundleID,
                permissionState: perm
            )
        }

        let script = Self.appleScript(for: kind, bundleID: bundleID)
        guard let raw = runAppleScript(script, timeoutSeconds: 1.4) else {
            return BrowserTabSnapshot(
                browserName: browserName,
                bundleIdentifier: bundleID,
                permissionState: .granted,
                tabs: []
            )
        }

        let parsed = Self.parseTabsOutput(raw)
        let correlated = Self.correlate(tabs: parsed, endpoints: endpoints)
        return BrowserTabSnapshot(
            browserName: browserName,
            bundleIdentifier: bundleID,
            permissionState: .granted,
            tabs: correlated
        )
    }

    // MARK: - Pure Parsing, Site Recognition & Flow Correlation (100% Unit-Testable)

    public static func parseTabsOutput(_ output: String) -> [BrowserTabInfo] {
        let records = output.split(separator: "\u{1E}", omittingEmptySubsequences: true)
        var results: [BrowserTabInfo] = []
        var seenIDs: Set<String> = []

        for (idx, record) in records.enumerated() {
            let fields = record.split(separator: "\u{1F}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 4 else { continue }

            let winIdx = Int(fields[0].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
            let isActive = fields[1].trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            let rawTitle = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            let rawURL = fields[3].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawURL.isEmpty, !rawURL.hasPrefix("favorites://"), !rawURL.hasPrefix("about:") else { continue }

            let (domain, siteName, category) = classifySite(urlString: rawURL, title: rawTitle)
            let cleanTitle = cleanPageTitle(rawTitle, siteName: siteName, domain: domain)

            let baseID = "\(winIdx):\(rawURL)"
            let uniqueID = seenIDs.contains(baseID) ? "\(baseID)#\(idx)" : baseID
            seenIDs.insert(uniqueID)

            results.append(
                BrowserTabInfo(
                    id: uniqueID,
                    title: cleanTitle,
                    url: rawURL,
                    domain: domain,
                    siteName: siteName,
                    category: category,
                    windowIndex: winIdx,
                    isActive: isActive
                )
            )
        }

        return results
    }

    /// Correlates open browser tabs with active remote endpoints to surface which page is pulling bandwidth.
    public static func correlate(tabs: [BrowserTabInfo], endpoints: [NetworkEndpoint]) -> [BrowserTabInfo] {
        let endpointOrgs = Set(endpoints.compactMap { $0.organization?.lowercased() })
        let endpointHosts = endpoints.compactMap { $0.resolvedHostname?.lowercased() }
        let hasHeavyTraffic = endpoints.contains { $0.totalBytes >= 32 * 1024 }

        let enriched: [BrowserTabInfo] = tabs.map { tab in
            let siteLower = tab.siteName.lowercased()
            let domainLower = tab.domain.lowercased()

            // 1. Exact organization match (e.g. YouTube <-> googlevideo.com, Twitch <-> ttvnw.net, GitHub <-> GitHub)
            if endpointOrgs.contains(siteLower) {
                return tab.withLiveMatch(true, hint: "Flux détecté")
            }

            // 2. Exact PTR hostname domain match (e.g. tab domain "reddit.com" matches PTR ending in ".reddit.com")
            if !domainLower.isEmpty && endpointHosts.contains(where: { $0 == domainLower || $0.hasSuffix("." + domainLower) }) {
                return tab.withLiveMatch(true, hint: "Flux détecté")
            }

            // 3. Known site <-> CDN affinities (e.g. YouTube -> Google, Twitch -> AWS/Fastly, Claude -> Anthropic/Cloudflare)
            if let cdnMatches = Self.siteCDNAffinities[siteLower],
               !endpointOrgs.isDisjoint(with: cdnMatches) {
                // Only flag as active match if this tab is active OR is a video/audio streaming tab with real traffic.
                if tab.isActive || ((tab.category == .video || tab.category == .audio) && (hasHeavyTraffic || endpoints.count <= 4)) {
                    return tab.withLiveMatch(true, hint: tab.category == .video ? "Stream probable" : "Flux probable")
                }
            }

            return tab
        }

        return enriched.sorted { lhs, rhs in
            let lScore = tabRankScore(lhs)
            let rScore = tabRankScore(rhs)
            if lScore != rScore {
                return lScore > rScore
            }
            if lhs.windowIndex != rhs.windowIndex {
                return lhs.windowIndex < rhs.windowIndex
            }
            return false
        }
    }

    private static func tabRankScore(_ tab: BrowserTabInfo) -> Int {
        var score = 0
        if tab.isMatchingLiveFlow { score += 100 }
        if tab.isActive && tab.windowIndex == 1 { score += 45 }
        else if tab.isActive { score += 25 }
        if tab.category == .video { score += 20 }
        else if tab.category == .audio { score += 15 }
        return score
    }

    private static let siteCDNAffinities: [String: Set<String>] = [
        "youtube": ["youtube", "google"],
        "twitch": ["twitch", "amazon aws", "fastly", "cloudfront"],
        "netflix": ["netflix", "amazon aws"],
        "disney+": ["disney+", "fastly", "akamai", "amazon aws"],
        "prime video": ["prime video", "amazon aws", "akamai"],
        "canal+": ["canal+", "akamai", "fastly", "amazon aws"],
        "kick": ["kick", "amazon aws", "cloudflare"],
        "claude": ["anthropic", "cloudflare"],
        "chatgpt": ["openai", "cloudflare", "microsoft azure"],
        "gemini": ["google", "google cloud"],
        "spotify": ["spotify", "google cloud", "fastly"],
        "discord": ["discord", "cloudflare", "google cloud"],
        "github": ["github", "fastly"],
        "x (twitter)": ["x (twitter)", "fastly", "cloudflare"],
        "instagram": ["instagram", "meta"],
        "facebook": ["meta"],
        "whatsapp": ["meta"]
    ]

    public static func classifySite(urlString: String, title: String) -> (domain: String, siteName: String, category: BrowserSiteCategory) {
        guard let url = URL(string: urlString), let rawHost = url.host?.lowercased() else {
            return ("", title.isEmpty ? "Page locale" : title, .web)
        }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let domain = registrableDomain(from: host)

        if host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".local") {
            return (host, "Localhost", .dev)
        }

        // Known popular sites with clean French/brand labels and categories
        for rule in knownSites {
            if host == rule.suffix || host.hasSuffix("." + rule.suffix) {
                return (domain, rule.name, rule.category)
            }
        }

        // Fallback to EndpointIntelligence's known domain table
        if let org = EndpointIntelligence.organizationFromHostname(host) {
            let cat: BrowserSiteCategory = EndpointIntelligence.streamingServices.contains(org) ? .video : .web
            return (domain, org, cat)
        }

        // Clean capitalized brand from registrable domain (e.g. "lemonde.fr" -> "Lemonde.fr")
        let label = domain.isEmpty ? host : domain
        let pretty = label.prefix(1).uppercased() + label.dropFirst()
        return (domain, pretty, .web)
    }

    private static let knownSites: [(suffix: String, name: String, category: BrowserSiteCategory)] = [
        // Video & Streaming
        ("youtube.com", "YouTube", .video),
        ("youtu.be", "YouTube", .video),
        ("twitch.tv", "Twitch", .video),
        ("netflix.com", "Netflix", .video),
        ("disneyplus.com", "Disney+", .video),
        ("primevideo.com", "Prime Video", .video),
        ("canalplus.com", "Canal+", .video),
        ("france.tv", "France TV", .video),
        ("molotov.tv", "Molotov", .video),
        ("kick.com", "Kick", .video),
        ("tiktok.com", "TikTok", .video),
        ("vimeo.com", "Vimeo", .video),
        ("dailymotion.com", "Dailymotion", .video),
        ("arte.tv", "Arte", .video),
        ("tf1.fr", "TF1+", .video),
        ("6play.fr", "M6+", .video),
        ("tv.apple.com", "Apple TV+", .video),
        ("crunchyroll.com", "Crunchyroll", .video),

        // Audio / Music
        ("open.spotify.com", "Spotify", .audio),
        ("spotify.com", "Spotify", .audio),
        ("music.youtube.com", "YouTube Music", .audio),
        ("music.apple.com", "Apple Music", .audio),
        ("deezer.com", "Deezer", .audio),
        ("soundcloud.com", "SoundCloud", .audio),

        // AI
        ("claude.ai", "Claude", .ai),
        ("anthropic.com", "Anthropic", .ai),
        ("chatgpt.com", "ChatGPT", .ai),
        ("openai.com", "OpenAI", .ai),
        ("gemini.google.com", "Gemini", .ai),
        ("perplexity.ai", "Perplexity", .ai),
        ("mistral.ai", "Mistral", .ai),

        // Social & Messaging
        ("x.com", "X (Twitter)", .social),
        ("twitter.com", "X (Twitter)", .social),
        ("instagram.com", "Instagram", .social),
        ("reddit.com", "Reddit", .social),
        ("discord.com", "Discord", .social),
        ("linkedin.com", "LinkedIn", .social),
        ("web.whatsapp.com", "WhatsApp", .social),
        ("facebook.com", "Facebook", .social),
        ("messenger.com", "Messenger", .social),
        ("bsky.app", "Bluesky", .social),

        // Dev & Work
        ("github.com", "GitHub", .dev),
        ("gitlab.com", "GitLab", .dev),
        ("stackoverflow.com", "Stack Overflow", .dev),
        ("vercel.com", "Vercel", .dev),
        ("figma.com", "Figma", .dev),
        ("linear.app", "Linear", .dev),
        ("notion.so", "Notion", .dev),

        // Major web apps
        ("mail.google.com", "Gmail", .web),
        ("drive.google.com", "Google Drive", .web),
        ("docs.google.com", "Google Docs", .web),
        ("meet.google.com", "Google Meet", .video),
        ("mail.proton.me", "Proton Mail", .web),
        ("amazon.fr", "Amazon", .web),
        ("amazon.com", "Amazon", .web),
        ("wikipedia.org", "Wikipedia", .web),
        ("leboncoin.fr", "Leboncoin", .web)
    ]

    private static func registrableDomain(from host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count >= 2 else { return host }
        let tld = parts[parts.count - 1]
        let sld = parts[parts.count - 2]
        let multiSLD: Set<Substring> = ["co", "com", "org", "net", "gouv", "ac"]
        if parts.count >= 3 && tld.count == 2 && multiSLD.contains(sld) {
            return parts.suffix(3).joined(separator: ".")
        }
        return parts.suffix(2).joined(separator: ".")
    }

    private static func cleanPageTitle(_ rawTitle: String, siteName: String, domain: String) -> String {
        var title = rawTitle
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip redundant trailing " - YouTube" / " - Twitch" when site badge already says YouTube/Twitch
        let suffixes = [" - \(siteName)", " — \(siteName)", " | \(siteName)", " · \(siteName)"]
        for suffix in suffixes {
            if title.count > suffix.count + 2 && title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return title.isEmpty ? (domain.isEmpty ? siteName : domain) : title
    }

    // MARK: - AppleScript Execution (Hard Timeout Protected)

    private static func appleScript(for kind: BrowserKind, bundleID: String) -> String {
        switch kind {
        case .safari:
            return """
            set us to character id 31
            set rs to character id 30
            set out to ""
            tell application id "\(bundleID)"
                set wIdx to 0
                repeat with w in windows
                    set wIdx to wIdx + 1
                    try
                        set curIdx to -1
                        try
                            set curIdx to index of (current tab of w)
                        end try
                        repeat with t in tabs of w
                            try
                                set tURL to URL of t
                                if tURL is not missing value then
                                    set tName to ""
                                    try
                                        set tName to (name of t) as text
                                    end try
                                    set isCur to "0"
                                    try
                                        if (index of t) is curIdx then set isCur to "1"
                                    end try
                                    set out to out & wIdx & us & isCur & us & tName & us & (tURL as text) & rs
                                end if
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return out
            """

        case .chromium:
            return """
            set us to character id 31
            set rs to character id 30
            set out to ""
            tell application id "\(bundleID)"
                set wIdx to 0
                repeat with w in windows
                    set wIdx to wIdx + 1
                    try
                        set activeIdx to active tab index of w
                        set tIdx to 0
                        repeat with t in tabs of w
                            set tIdx to tIdx + 1
                            try
                                set tURL to URL of t
                                if tURL is not missing value then
                                    set tTitle to ""
                                    try
                                        set tTitle to (title of t) as text
                                    end try
                                    set isCur to "0"
                                    if tIdx is activeIdx then set isCur to "1"
                                    set out to out & wIdx & us & isCur & us & tTitle & us & (tURL as text) & rs
                                end if
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return out
            """

        case .arc:
            return """
            set us to character id 31
            set rs to character id 30
            set out to ""
            tell application id "\(bundleID)"
                set wIdx to 0
                repeat with w in windows
                    set wIdx to wIdx + 1
                    try
                        set curID to ""
                        try
                            set curID to (id of active tab of w) as text
                        end try
                        repeat with t in tabs of w
                            try
                                set tURL to URL of t
                                if tURL is not missing value then
                                    set tTitle to ""
                                    try
                                        set tTitle to (title of t) as text
                                    end try
                                    set isCur to "0"
                                    try
                                        if ((id of t) as text) is curID then set isCur to "1"
                                    end try
                                    set out to out & wIdx & us & isCur & us & tTitle & us & (tURL as text) & rs
                                end if
                            end try
                        end repeat
                    end try
                end repeat
            end tell
            return out
            """
        }
    }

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

    private func runAppleScript(_ script: String, timeoutSeconds: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        // Drain stdout concurrently so large tab lists (> 64 KB) can never deadlock the pipe buffer.
        let outputBox = LockedDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            outputBox.set(data)
            group.leave()
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        let timeout = DispatchTime.now() + timeoutSeconds
        if exitSemaphore.wait(timeout: timeout) == .timedOut {
            process.terminate()
            return nil
        }

        _ = group.wait(timeout: .now() + .milliseconds(250))
        guard process.terminationStatus == 0 else { return nil }
        return String(data: outputBox.get(), encoding: .utf8)
    }
}
