import Darwin
import Foundation

/// Local, privacy-preserving intelligence engine that identifies who owns a remote IP/hostname
/// (via cached native reverse DNS + curated CIDR/domain tables) and evaluates whether the connection
/// is expected for the owning macOS application.
public final class EndpointIntelligence: @unchecked Sendable {
    public struct Classification: Sendable, Equatable {
        public let organization: String?
        public let hostname: String?
        public let verdict: EndpointVerdict
        public let reason: String

        public init(organization: String?, hostname: String?, verdict: EndpointVerdict, reason: String) {
            self.organization = organization
            self.hostname = hostname
            self.verdict = verdict
            self.reason = reason
        }
    }

    private final class LockedHostMap: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String?] = [:]

        func set(_ host: String, value: String?) {
            lock.lock()
            map[host] = value
            lock.unlock()
        }

        func snapshot() -> [String: String?] {
            lock.lock()
            defer { lock.unlock() }
            return map
        }
    }

    private let cacheLock = NSLock()
    /// Caches IP -> resolved PTR hostname (empty string means no PTR record).
    private var rdnsCache: [String: String] = [:]

    public init() {}

    /// Enriches a list of raw `lsof` endpoints in parallel using cached reverse DNS + CIDR + app-context rules.
    public func enrich(
        endpoints: [NetworkEndpoint],
        appName: String,
        bundleIdentifier: String?,
        kind: ProcessKind
    ) -> [NetworkEndpoint] {
        // Resolve unique IPs concurrently (bounded to first 12 endpoints so UI stays instant < 150ms).
        let uniqueHosts = Array(Set(endpoints.prefix(12).map(\.remoteHost)))
        let resolvedBox = LockedHostMap()
        let group = DispatchGroup()

        for host in uniqueHosts {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let ptr = self?.reverseDNS(ip: host)
                resolvedBox.set(host, value: ptr)
                group.leave()
            }
        }
        // Never stall UI longer than 450ms waiting for slow DNS PTR servers.
        _ = group.wait(timeout: .now() + .milliseconds(450))
        let resolvedHostnames = resolvedBox.snapshot()

        return endpoints.map { ep in
            let ptr = resolvedHostnames[ep.remoteHost] ?? nil
            let info = Self.classify(
                host: ep.remoteHost,
                port: ep.remotePort,
                transport: ep.transport,
                resolvedHostname: ptr,
                appName: appName,
                bundleIdentifier: bundleIdentifier,
                kind: kind
            )
            return NetworkEndpoint(
                transport: ep.transport,
                remoteHost: ep.remoteHost,
                remotePort: ep.remotePort,
                state: ep.state,
                connectionCount: ep.connectionCount,
                bytesIn: ep.bytesIn,
                bytesOut: ep.bytesOut,
                resolvedHostname: info.hostname,
                organization: info.organization,
                verdict: info.verdict,
                verdictReason: info.reason
            )
        }
        .sorted { lhs, rhs in
            // Surface unusual endpoints first, then heaviest live traffic volumes!
            if lhs.verdict.sortPriority != rhs.verdict.sortPriority {
                return lhs.verdict.sortPriority > rhs.verdict.sortPriority
            }
            if lhs.totalBytes != rhs.totalBytes {
                return lhs.totalBytes > rhs.totalBytes
            }
            if lhs.connectionCount != rhs.connectionCount {
                return lhs.connectionCount > rhs.connectionCount
            }
            return lhs.displayAddress < rhs.displayAddress
        }
    }

    // MARK: - Pure Classification Logic (100% Unit-Testable)

    public static func classify(
        host: String,
        port: String,
        transport: String,
        resolvedHostname: String?,
        appName: String,
        bundleIdentifier: String?,
        kind: ProcessKind
    ) -> Classification {
        let cleanPTR = resolvedHostname?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let orgFromPTR = cleanPTR.flatMap { organizationFromHostname($0) }
        let orgFromIP = organizationFromIP(host)
        let organization = orgFromPTR ?? orgFromIP

        let isStandardWebPort = (port == "443" || port == "80")
        let isStandardServicePort = isStandardWebPort
            || port == "53" || port == "22" || port == "993" || port == "587"
            || port == "465" || port == "5223" || port == "5228" || port == "3478"
            || port == "8801" || port == "41641"

        // 1. Local LAN / Tailscale
        if organization == "Réseau local (LAN)" {
            return Classification(
                organization: organization,
                hostname: cleanPTR,
                verdict: .expected,
                reason: "Réseau local"
            )
        }
        if organization == "Tailscale VPN" {
            return Classification(
                organization: organization,
                hostname: cleanPTR,
                verdict: .expected,
                reason: "Tunnel VPN privé"
            )
        }

        let appLower = appName.lowercased()
        let bundleLower = (bundleIdentifier ?? "").lowercased()

        // 2. Web browsers -> standard web ports are always normal; exotic ports on unknown IPs are flagged.
        let isBrowser = appLower.contains("chrome") || appLower.contains("safari")
            || appLower.contains("firefox") || appLower.contains("arc")
            || appLower.contains("brave") || appLower.contains("edge") || appLower.contains("zen")
        if isBrowser {
            if isStandardWebPort || port == "53" {
                let reason: String
                if let org = organization {
                    if Self.streamingServices.contains(org) {
                        reason = "Streaming \(org)"
                    } else {
                        reason = "Navigation (\(org))"
                    }
                } else {
                    reason = "Navigation web"
                }
                return Classification(
                    organization: organization ?? shortDomain(from: cleanPTR),
                    hostname: cleanPTR,
                    verdict: .expected,
                    reason: reason
                )
            }
            if organization == nil {
                return Classification(
                    organization: nil,
                    hostname: cleanPTR,
                    verdict: .unusual,
                    reason: "Port non-web (:\(port)) vers IP inconnue"
                )
            }
        }

        // 3. App-to-Provider affinity checks (e.g. Claude -> Anthropic/Cloudflare, Proton -> Proton, Apple -> Apple)
        if let org = organization {
            if isStandardServicePort && isExpectedAffinity(appLower: appLower, bundleLower: bundleLower, org: org) {
                return Classification(
                    organization: org,
                    hostname: cleanPTR,
                    verdict: .expected,
                    reason: "Normal pour \(appName)"
                )
            }

            // Well-known CDN / Cloud hosting on encrypted standard port
            let isMajorCloud = Self.majorCloudProviders.contains(org)
            if isMajorCloud && isStandardServicePort {
                if port == "80" {
                    return Classification(
                        organization: org,
                        hostname: cleanPTR,
                        verdict: .cloud,
                        reason: "Cloud connu (HTTP non chiffré)"
                    )
                }
                return Classification(
                    organization: org,
                    hostname: cleanPTR,
                    verdict: .cloud,
                    reason: "Hébergeur cloud connu"
                )
            }

            if isStandardServicePort {
                return Classification(
                    organization: org,
                    hostname: cleanPTR,
                    verdict: .cloud,
                    reason: "Serveur identifié (\(org))"
                )
            }

            return Classification(
                organization: org,
                hostname: cleanPTR,
                verdict: .unusual,
                reason: "Port inhabituel (:\(port)) vers \(org)"
            )
        }

        // 4. Unidentified IP (no known CIDR and no known PTR org)
        if let domain = shortDomain(from: cleanPTR) {
            if isStandardServicePort {
                return Classification(
                    organization: domain,
                    hostname: cleanPTR,
                    verdict: .cloud,
                    reason: "Serveur \(domain)"
                )
            }
            return Classification(
                organization: domain,
                hostname: cleanPTR,
                verdict: .unusual,
                reason: "Port non standard (:\(port)) vers \(domain)"
            )
        }

        // Raw IP with zero PTR and zero known org
        if kind == .background || !isStandardServicePort {
            return Classification(
                organization: nil,
                hostname: nil,
                verdict: .unusual,
                reason: isStandardServicePort ? "IP directe inconnue (processus de fond)" : "IP inconnue sur port :\(port)"
            )
        }

        return Classification(
            organization: nil,
            hostname: nil,
            verdict: .unusual,
            reason: "IP directe sans domaine identifié"
        )
    }

    // MARK: - App <-> Organization Affinity Rules

    private static let majorCloudProviders: Set<String> = [
        "Cloudflare", "Amazon AWS", "Google Cloud", "Google", "Microsoft Azure", "Fastly", "Akamai"
    ]

    public static let streamingServices: Set<String> = [
        "YouTube", "Twitch", "Netflix", "Disney+", "Prime Video",
        "Canal+", "France TV", "Molotov", "Kick", "Vimeo", "TikTok",
        "Spotify", "Deezer", "SoundCloud"
    ]

    private static func isExpectedAffinity(appLower: String, bundleLower: String, org: String) -> Bool {
        // Anthropic / Claude
        if appLower.contains("claude") || bundleLower.contains("anthropic") {
            return org == "Anthropic" || org == "Cloudflare" || org == "Google Cloud" || org == "Amazon AWS"
        }
        // OpenAI / ChatGPT
        if appLower.contains("chatgpt") || bundleLower.contains("openai") {
            return org == "OpenAI" || org == "Cloudflare" || org == "Microsoft Azure"
        }
        // Google / Gemini / Antigravity / Drive
        if appLower.contains("google") || appLower.contains("antigravity") || appLower.contains("gemini") || bundleLower.contains("google") {
            return org == "Google" || org == "Google Cloud" || org == "Cloudflare" || org == "Fastly"
        }
        // Apple native apps
        if bundleLower.hasPrefix("com.apple.") || appLower == "cloudd" || appLower == "mail" || appLower == "notes" {
            return org == "Apple" || org == "Akamai" || org == "Fastly" || org == "Cloudflare"
        }
        // Proton suite
        if appLower.contains("proton") || bundleLower.contains("proton") {
            return org == "Proton"
        }
        // GitHub / Dev editors (Cursor, VS Code, Xcode)
        if appLower.contains("cursor") || appLower.contains("code") || appLower.contains("github") || appLower.contains("xcode") {
            return org == "GitHub" || org == "Microsoft Azure" || org == "Amazon AWS" || org == "Cloudflare" || org == "Anthropic" || org == "Google Cloud" || org == "Apple"
        }
        // Communication & media apps
        if appLower.contains("slack") { return org == "Slack" || org == "Amazon AWS" || org == "Cloudflare" }
        if appLower.contains("discord") { return org == "Discord" || org == "Cloudflare" || org == "Google Cloud" }
        if appLower.contains("spotify") { return org == "Spotify" || org == "Google Cloud" || org == "Fastly" || org == "Amazon AWS" }
        if appLower.contains("zoom") { return org == "Zoom" || org == "Amazon AWS" || org == "Cloudflare" }
        if appLower.contains("whatsapp") || appLower.contains("messenger") { return org == "Meta" }
        if appLower.contains("onedrive") || appLower.contains("teams") || appLower.contains("outlook") { return org == "Microsoft Azure" || org == "Microsoft" }
        if appLower.contains("dropbox") { return org == "Dropbox" || org == "Amazon AWS" }
        if appLower.contains("notion") { return org == "Notion" || org == "Amazon AWS" || org == "Cloudflare" }
        if appLower.contains("tailscale") { return org == "Tailscale" || org == "Tailscale VPN" || org == "Amazon AWS" }
        return false
    }

    // MARK: - Hostname Suffix -> Organization

    private static let domainRules: [(suffix: String, org: String)] = [
        // Streaming & Media platforms (matched before generic Google/AWS rules)
        ("googlevideo.com", "YouTube"),
        ("youtube.com", "YouTube"),
        ("youtube-nocookie.com", "YouTube"),
        ("youtu.be", "YouTube"),
        ("ytimg.com", "YouTube"),
        ("ggpht.com", "YouTube"),
        ("twitch.tv", "Twitch"),
        ("ttvnw.net", "Twitch"),
        ("jtvnw.net", "Twitch"),
        ("twitchcdn.net", "Twitch"),
        ("live-video.net", "Twitch"),
        ("netflix.com", "Netflix"),
        ("nflxvideo.net", "Netflix"),
        ("nflximg.net", "Netflix"),
        ("nflxso.net", "Netflix"),
        ("nflxext.com", "Netflix"),
        ("disneyplus.com", "Disney+"),
        ("bamgrid.com", "Disney+"),
        ("dssott.com", "Disney+"),
        ("primevideo.com", "Prime Video"),
        ("aiv-cdn.net", "Prime Video"),
        ("aiv-delivery.net", "Prime Video"),
        ("canalplus.com", "Canal+"),
        ("canal-plus.com", "Canal+"),
        ("francetv.fr", "France TV"),
        ("ftven.fr", "France TV"),
        ("molotov.tv", "Molotov"),
        ("kick.com", "Kick"),
        ("tiktok.com", "TikTok"),
        ("tiktokcdn.com", "TikTok"),
        ("tiktokv.com", "TikTok"),
        ("byteoversea.com", "TikTok"),
        ("vimeo.com", "Vimeo"),
        ("vimeocdn.com", "Vimeo"),
        ("deezer.com", "Deezer"),
        ("dzcdn.net", "Deezer"),
        ("soundcloud.com", "SoundCloud"),
        ("sndcdn.com", "SoundCloud"),
        ("instagram.com", "Instagram"),
        ("cdninstagram.com", "Instagram"),
        ("x.com", "X (Twitter)"),
        ("twitter.com", "X (Twitter)"),
        ("twimg.com", "X (Twitter)"),
        ("reddit.com", "Reddit"),
        ("redd.it", "Reddit"),
        ("redditmedia.com", "Reddit"),
        ("redditstatic.com", "Reddit"),
        ("linkedin.com", "LinkedIn"),
        ("licdn.com", "LinkedIn"),
        ("wikipedia.org", "Wikipedia"),
        ("wikimedia.org", "Wikipedia"),
        ("amazon.fr", "Amazon"),
        ("amazon.com", "Amazon"),
        ("media-amazon.com", "Amazon"),

        // AI & Cloud platforms
        ("anthropic.com", "Anthropic"),
        ("claude.ai", "Anthropic"),
        ("openai.com", "OpenAI"),
        ("chatgpt.com", "OpenAI"),
        ("1e100.net", "Google"),
        ("google.com", "Google"),
        ("googleapis.com", "Google"),
        ("gstatic.com", "Google"),
        ("googleusercontent.com", "Google Cloud"),
        ("apple.com", "Apple"),
        ("icloud.com", "Apple"),
        ("aaplimg.com", "Apple"),
        ("mzstatic.com", "Apple"),
        ("cdn-apple.com", "Apple"),
        ("cloudflare.com", "Cloudflare"),
        ("cloudflare.net", "Cloudflare"),
        ("cloudflareclient.com", "Cloudflare"),
        ("amazonaws.com", "Amazon AWS"),
        ("cloudfront.net", "Amazon AWS"),
        ("github.com", "GitHub"),
        ("githubusercontent.com", "GitHub"),
        ("proton.me", "Proton"),
        ("protonmail.ch", "Proton"),
        ("protonvpn.net", "Proton"),
        ("microsoft.com", "Microsoft"),
        ("msedge.net", "Microsoft Azure"),
        ("azure.com", "Microsoft Azure"),
        ("office.com", "Microsoft"),
        ("live.com", "Microsoft"),
        ("fastly.net", "Fastly"),
        ("akamaitechnologies.com", "Akamai"),
        ("akamaiedge.net", "Akamai"),
        ("fbcdn.net", "Meta"),
        ("facebook.com", "Meta"),
        ("whatsapp.net", "Meta"),
        ("slack.com", "Slack"),
        ("slack-edge.com", "Slack"),
        ("discord.gg", "Discord"),
        ("discordapp.com", "Discord"),
        ("spotify.com", "Spotify"),
        ("scdn.co", "Spotify"),
        ("zoom.us", "Zoom"),
        ("dropbox.com", "Dropbox"),
        ("notion.so", "Notion"),
        ("tailscale.com", "Tailscale"),
        ("ts.net", "Tailscale VPN"),
        ("vercel.com", "Vercel"),
        ("vercel-dns.com", "Vercel"),
        ("sentry.io", "Sentry"),
        ("datadoghq.com", "Datadog"),
        ("stripe.com", "Stripe"),
        ("linear.app", "Linear"),
        ("figma.com", "Figma"),
        ("ovh.net", "OVHcloud"),
        ("hetzner.com", "Hetzner"),
        ("digitalocean.com", "DigitalOcean")
    ]

    public static func organizationFromHostname(_ hostname: String) -> String? {
        let lower = hostname.lowercased()
        for rule in domainRules {
            if lower == rule.suffix || lower.hasSuffix("." + rule.suffix) {
                return rule.org
            }
        }
        return nil
    }

    private static func shortDomain(from ptr: String?) -> String? {
        guard let ptr, !ptr.isEmpty else { return nil }
        let parts = ptr.split(separator: ".")
        guard parts.count >= 2 else { return ptr }
        let tld = parts[parts.count - 1]
        let sld = parts[parts.count - 2]
        let multiPartSLDs: Set<Substring> = ["co", "com", "org", "net", "gouv", "ac"]
        if parts.count >= 3 && tld.count == 2 && multiPartSLDs.contains(sld) {
            return parts.suffix(3).joined(separator: ".")
        }
        return parts.suffix(2).joined(separator: ".")
    }

    // MARK: - Curated IPv4 / IPv6 CIDR Table (Fallback when no PTR record exists)

    private struct IPv4Range {
        let network: UInt32
        let mask: UInt32
        let org: String

        init(_ ip: String, prefix: Int, org: String) {
            let addr = EndpointIntelligence.parseIPv4(ip) ?? 0
            let mask: UInt32 = prefix == 0 ? 0 : (~UInt32(0) << UInt32(32 - prefix))
            self.network = addr & mask
            self.mask = mask
            self.org = org
        }

        func contains(_ addr: UInt32) -> Bool {
            (addr & mask) == network
        }
    }

    private static let ipv4Ranges: [IPv4Range] = [
        // Private LAN & VPN
        IPv4Range("10.0.0.0", prefix: 8, org: "Réseau local (LAN)"),
        IPv4Range("172.16.0.0", prefix: 12, org: "Réseau local (LAN)"),
        IPv4Range("192.168.0.0", prefix: 16, org: "Réseau local (LAN)"),
        IPv4Range("100.64.0.0", prefix: 10, org: "Tailscale VPN"),

        // Anthropic official ASN (AS399358)
        IPv4Range("160.79.104.0", prefix: 23, org: "Anthropic"),

        // Apple (17.0.0.0/8)
        IPv4Range("17.0.0.0", prefix: 8, org: "Apple"),

        // GitHub
        IPv4Range("140.82.112.0", prefix: 20, org: "GitHub"),
        IPv4Range("185.199.108.0", prefix: 22, org: "GitHub"),
        IPv4Range("192.30.252.0", prefix: 22, org: "GitHub"),

        // Proton
        IPv4Range("185.70.40.0", prefix: 22, org: "Proton"),
        IPv4Range("185.205.70.0", prefix: 24, org: "Proton"),

        // Cloudflare
        IPv4Range("1.1.1.0", prefix: 24, org: "Cloudflare"),
        IPv4Range("104.16.0.0", prefix: 12, org: "Cloudflare"),
        IPv4Range("172.64.0.0", prefix: 13, org: "Cloudflare"),
        IPv4Range("162.158.0.0", prefix: 15, org: "Cloudflare"),
        IPv4Range("188.114.96.0", prefix: 20, org: "Cloudflare"),
        IPv4Range("198.41.128.0", prefix: 17, org: "Cloudflare"),

        // Google & Google Cloud
        IPv4Range("8.8.8.0", prefix: 24, org: "Google"),
        IPv4Range("8.8.4.0", prefix: 24, org: "Google"),
        IPv4Range("142.250.0.0", prefix: 15, org: "Google"),
        IPv4Range("172.217.0.0", prefix: 16, org: "Google"),
        IPv4Range("216.58.192.0", prefix: 19, org: "Google"),
        IPv4Range("74.125.0.0", prefix: 16, org: "Google"),
        IPv4Range("34.0.0.0", prefix: 9, org: "Google Cloud"),
        IPv4Range("35.184.0.0", prefix: 13, org: "Google Cloud"),

        // Fastly CDN
        IPv4Range("151.101.0.0", prefix: 16, org: "Fastly"),
        IPv4Range("199.232.0.0", prefix: 16, org: "Fastly"),

        // Meta
        IPv4Range("157.240.0.0", prefix: 16, org: "Meta"),
        IPv4Range("31.13.24.0", prefix: 21, org: "Meta"),
        IPv4Range("185.60.216.0", prefix: 22, org: "Meta"),

        // Microsoft Azure
        IPv4Range("13.64.0.0", prefix: 11, org: "Microsoft Azure"),
        IPv4Range("20.0.0.0", prefix: 11, org: "Microsoft Azure"),
        IPv4Range("40.64.0.0", prefix: 10, org: "Microsoft Azure"),
        IPv4Range("52.96.0.0", prefix: 12, org: "Microsoft Azure"),
        IPv4Range("52.160.0.0", prefix: 11, org: "Microsoft Azure"),

        // Amazon AWS / CloudFront
        IPv4Range("3.0.0.0", prefix: 9, org: "Amazon AWS"),
        IPv4Range("18.32.0.0", prefix: 11, org: "Amazon AWS"),
        IPv4Range("18.64.0.0", prefix: 10, org: "Amazon AWS"),
        IPv4Range("34.192.0.0", prefix: 10, org: "Amazon AWS"),
        IPv4Range("52.0.0.0", prefix: 11, org: "Amazon AWS"),
        IPv4Range("54.64.0.0", prefix: 10, org: "Amazon AWS"),
        IPv4Range("99.84.0.0", prefix: 16, org: "Amazon AWS"),

        // Akamai
        IPv4Range("23.32.0.0", prefix: 11, org: "Akamai"),
        IPv4Range("23.192.0.0", prefix: 11, org: "Akamai"),
        IPv4Range("104.64.0.0", prefix: 10, org: "Akamai")
    ]

    public static func organizationFromIP(_ ip: String) -> String? {
        if let v4 = parseIPv4(ip) {
            for range in ipv4Ranges where range.contains(v4) {
                return range.org
            }
            return nil
        }

        // Common IPv6 prefixes
        let lower = ip.lowercased()
        if lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            return "Réseau local (LAN)"
        }
        if lower.hasPrefix("2607:f8b0:") || lower.hasPrefix("2a00:1450:") {
            return "Google"
        }
        if lower.hasPrefix("2606:4700:") || lower.hasPrefix("2a06:98c1:") {
            return "Cloudflare"
        }
        if lower.hasPrefix("2620:149:") || lower.hasPrefix("2a01:b740:") {
            return "Apple"
        }
        if lower.hasPrefix("2a04:4e42:") {
            return "Fastly"
        }
        if lower.hasPrefix("2607:6bc0:") {
            return "Anthropic"
        }
        if lower.hasPrefix("2a03:2880:") {
            return "Meta"
        }
        return nil
    }

    private static func parseIPv4(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var result: UInt32 = 0
        for part in parts {
            guard let byte = UInt32(part), byte <= 255 else { return nil }
            result = (result << 8) | byte
        }
        return result
    }

    // MARK: - Native Reverse DNS (getnameinfo with bounded cache)

    private func reverseDNS(ip: String) -> String? {
        cacheLock.lock()
        if let cached = rdnsCache[ip] {
            cacheLock.unlock()
            return cached.isEmpty ? nil : cached
        }
        cacheLock.unlock()

        let resolved = performNativeReverseDNS(ip: ip)

        cacheLock.lock()
        if rdnsCache.count > 256 {
            rdnsCache.removeAll()
        }
        rdnsCache[ip] = resolved ?? ""
        cacheLock.unlock()

        return resolved
    }

    private func performNativeReverseDNS(ip: String) -> String? {
        var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        if inet_pton(AF_INET, ip, &sin.sin_addr) == 1 {
            let status = withUnsafePointer(to: &sin) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    getnameinfo(saPtr, socklen_t(MemoryLayout<sockaddr_in>.size), &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NAMEREQD)
                }
            }
            if status == 0 {
                let bytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let str = String(decoding: bytes, as: UTF8.self)
                return str == ip ? nil : str
            }
            return nil
        }

        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        if inet_pton(AF_INET6, ip, &sin6.sin6_addr) == 1 {
            let status = withUnsafePointer(to: &sin6) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    getnameinfo(saPtr, socklen_t(MemoryLayout<sockaddr_in6>.size), &hostBuffer, socklen_t(hostBuffer.count), nil, 0, NI_NAMEREQD)
                }
            }
            if status == 0 {
                let bytes = hostBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let str = String(decoding: bytes, as: UTF8.self)
                return str == ip ? nil : str
            }
        }

        return nil
    }
}
