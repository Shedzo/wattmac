import Foundation

public enum NetworkAnomalyLevel: Int, Sendable, Comparable, Equatable {
    case normal = 0
    case watch = 1
    case alert = 2

    public static func < (lhs: NetworkAnomalyLevel, rhs: NetworkAnomalyLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Raw cumulative byte counters for a single PID parsed from macOS `nettop`.
public struct RawNetworkSample: Sendable, Equatable {
    public let pid: Int32
    public let processName: String
    public let bytesIn: UInt64
    public let bytesOut: UInt64
    public let timestamp: Date

    public init(
        pid: Int32,
        processName: String,
        bytesIn: UInt64,
        bytesOut: UInt64,
        timestamp: Date = Date()
    ) {
        self.pid = pid
        self.processName = processName
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.timestamp = timestamp
    }
}

/// Grouped application or background process with live network throughput and outbound anomaly scoring.
public struct AppNetworkFlowItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let bundleIdentifier: String?
    public let bundlePath: String?
    public let primaryPID: Int32
    public let allPIDs: [Int32]
    public let kind: ProcessKind
    public let bytesInPerSec: Double
    public let bytesOutPerSec: Double
    public let sessionBytesIn: UInt64
    public let sessionBytesOut: UInt64
    public let isFrontmost: Bool
    public let isProtected: Bool
    public let isTrusted: Bool
    public let anomalyLevel: NetworkAnomalyLevel
    public let anomalyReason: String?

    public init(
        id: String,
        displayName: String,
        bundleIdentifier: String?,
        bundlePath: String?,
        primaryPID: Int32,
        allPIDs: [Int32],
        kind: ProcessKind,
        bytesInPerSec: Double,
        bytesOutPerSec: Double,
        sessionBytesIn: UInt64,
        sessionBytesOut: UInt64,
        isFrontmost: Bool,
        isProtected: Bool,
        isTrusted: Bool,
        anomalyLevel: NetworkAnomalyLevel,
        anomalyReason: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.primaryPID = primaryPID
        self.allPIDs = allPIDs
        self.kind = kind
        self.bytesInPerSec = bytesInPerSec
        self.bytesOutPerSec = bytesOutPerSec
        self.sessionBytesIn = sessionBytesIn
        self.sessionBytesOut = sessionBytesOut
        self.isFrontmost = isFrontmost
        self.isProtected = isProtected
        self.isTrusted = isTrusted
        self.anomalyLevel = anomalyLevel
        self.anomalyReason = anomalyReason
    }

    public var processCount: Int { allPIDs.count }

    public var formattedOutRate: String { Self.formatRate(bytesOutPerSec) }
    public var formattedInRate: String { Self.formatRate(bytesInPerSec) }
    public var formattedSessionOut: String { Self.formatBytes(sessionBytesOut) }
    public var formattedSessionIn: String { Self.formatBytes(sessionBytesIn) }

    public static func formatRate(_ bytesPerSec: Double) -> String {
        if bytesPerSec < 512 {
            return "0 Ko/s"
        }
        let kb = bytesPerSec / 1024.0
        if kb < 1024.0 {
            return String(format: "%.0f Ko/s", kb)
        }
        let mb = kb / 1024.0
        if mb < 10.0 {
            return String(format: "%.1f Mo/s", mb)
        }
        return String(format: "%.0f Mo/s", mb)
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let d = Double(bytes)
        if d < 1024 {
            return "\(bytes) o"
        }
        let kb = d / 1024.0
        if kb < 1024 {
            return String(format: "%.0f Ko", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024 {
            return String(format: "%.1f Mo", mb)
        }
        return String(format: "%.2f Go", mb / 1024.0)
    }
}

public struct NetworkFlowSnapshot: Sendable, Equatable {
    public let items: [AppNetworkFlowItem]
    public let totalInPerSec: Double
    public let totalOutPerSec: Double
    public let totalSessionIn: UInt64
    public let totalSessionOut: UInt64
    public let alertCount: Int
    public let watchCount: Int
    public let timestamp: Date

    public init(
        items: [AppNetworkFlowItem] = [],
        totalInPerSec: Double = 0,
        totalOutPerSec: Double = 0,
        totalSessionIn: UInt64 = 0,
        totalSessionOut: UInt64 = 0,
        alertCount: Int = 0,
        watchCount: Int = 0,
        timestamp: Date = Date()
    ) {
        self.items = items
        self.totalInPerSec = totalInPerSec
        self.totalOutPerSec = totalOutPerSec
        self.totalSessionIn = totalSessionIn
        self.totalSessionOut = totalSessionOut
        self.alertCount = alertCount
        self.watchCount = watchCount
        self.timestamp = timestamp
    }

    public static let empty = NetworkFlowSnapshot()
}

/// High-priority notification payload when an abnormal outbound upload is detected.
public struct OutboundFlowAlert: Sendable, Equatable {
    public let itemID: String
    public let displayName: String
    public let bytesOutPerSec: Double
    public let sessionBytesOut: UInt64
    public let reason: String

    public init(
        itemID: String,
        displayName: String,
        bytesOutPerSec: Double,
        sessionBytesOut: UInt64,
        reason: String
    ) {
        self.itemID = itemID
        self.displayName = displayName
        self.bytesOutPerSec = bytesOutPerSec
        self.sessionBytesOut = sessionBytesOut
        self.reason = reason
    }
}

public enum EndpointVerdict: String, Sendable, Equatable {
    case expected // Expected server for this app (e.g. Claude -> Anthropic/Cloudflare, Safari -> HTTPS)
    case cloud    // Identified major cloud / known domain
    case unusual  // Unknown direct IP or non-standard port -> worth checking

    public var label: String {
        switch self {
        case .expected: return "Normal"
        case .cloud: return "Cloud"
        case .unusual: return "À vérifier"
        }
    }

    public var sortPriority: Int {
        switch self {
        case .unusual: return 2
        case .cloud: return 1
        case .expected: return 0
        }
    }
}

/// Active remote network destination observed for a process (via `nettop -n` / `lsof`, zero sudo),
/// enriched with local reverse DNS, organization/site identification, byte counters, and contextual verdict.
public struct NetworkEndpoint: Identifiable, Sendable, Equatable {
    public let id: String
    public let transport: String     // TCP / UDP
    public let remoteHost: String    // IP or hostname
    public let remotePort: String    // e.g. "443"
    public let state: String         // e.g. "ESTABLISHED", "CLOSE_WAIT", ""
    public let connectionCount: Int
    public let bytesIn: UInt64
    public let bytesOut: UInt64
    public let resolvedHostname: String?
    public let organization: String?
    public let verdict: EndpointVerdict
    public let verdictReason: String

    public init(
        transport: String,
        remoteHost: String,
        remotePort: String,
        state: String,
        connectionCount: Int = 1,
        bytesIn: UInt64 = 0,
        bytesOut: UInt64 = 0,
        resolvedHostname: String? = nil,
        organization: String? = nil,
        verdict: EndpointVerdict = .cloud,
        verdictReason: String = ""
    ) {
        self.id = "\(transport):\(remoteHost):\(remotePort)"
        self.transport = transport
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.state = state
        self.connectionCount = connectionCount
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.resolvedHostname = resolvedHostname
        self.organization = organization
        self.verdict = verdict
        self.verdictReason = verdictReason
    }

    public var totalBytes: UInt64 { bytesIn &+ bytesOut }

    public var primaryTitle: String {
        if let org = organization, !org.isEmpty {
            return org
        }
        if let host = resolvedHostname, !host.isEmpty {
            return host
        }
        return "Serveur inconnu"
    }

    public var serviceHint: String? {
        switch remotePort {
        case "443": return transport == "UDP" ? "QUIC" : "HTTPS"
        case "80": return "HTTP"
        case "53": return "DNS"
        case "22": return "SSH"
        case "5223", "5228": return "Push"
        case "993", "587", "465": return "Mail"
        default: return nil
        }
    }

    public var displayAddress: String {
        if remoteHost.contains(":") {
            return "[\(remoteHost)]:\(remotePort)"
        }
        return "\(remoteHost):\(remotePort)"
    }
}
