import Foundation

/// Reads per-process cumulative network bytes (in/out) natively via macOS `/usr/bin/nettop` (zero sudo).
public struct NetworkFlowScanner: Sendable {
    public init() {}

    public func captureNetworkSamples() -> [RawNetworkSample] {
        let now = Date()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-P", "-L", "1", "-J", "bytes_in,bytes_out", "-x"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }

        return Self.parseNettopOutput(text, timestamp: now)
    }

    /// Parses CSV lines of the form `<processName>.<pid>,<bytes_in>,<bytes_out>,`
    /// handling process names that themselves contain dots (e.g. `io.tailscale.ip.2514`).
    public static func parseNettopOutput(_ output: String, timestamp: Date = Date()) -> [RawNetworkSample] {
        var results: [RawNetworkSample] = []
        let lines = output.split(whereSeparator: \.isNewline)
        results.reserveCapacity(lines.count)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix(",") else { continue }

            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 3 else { continue }

            let procCol = String(cols[0])
            guard let lastDot = procCol.lastIndex(of: ".") else { continue }
            let pidStr = procCol[procCol.index(after: lastDot)...]
            guard let pid = Int32(pidStr), pid > 0 else { continue }

            let name = String(procCol[..<lastDot])
            guard !name.isEmpty else { continue }

            let bytesIn = UInt64(cols[1].trimmingCharacters(in: .whitespaces)) ?? 0
            let bytesOut = UInt64(cols[2].trimmingCharacters(in: .whitespaces)) ?? 0

            results.append(
                RawNetworkSample(
                    pid: pid,
                    processName: name,
                    bytesIn: bytesIn,
                    bytesOut: bytesOut,
                    timestamp: timestamp
                )
            )
        }

        return results
    }

    // MARK: - On-Demand Remote Connection Inspector (`nettop -n` primary + `lsof` fallback, zero sudo)

    /// Captures active remote TCP/UDP/QUIC endpoints for the given PIDs.
    /// Uses `nettop -L 1 -n` first because it sees Safari's `com.apple.WebKit.Networking` & Network.framework
    /// sockets (which `lsof` misses) AND reports per-socket `bytes_in`/`bytes_out` in ~15ms.
    public func captureRemoteEndpoints(forPIDs pids: [Int32]) -> [NetworkEndpoint] {
        let validPIDs = Set(pids.filter { $0 > 1 })
        guard !validPIDs.isEmpty else { return [] }

        let nettopEndpoints = captureNettopSocketEndpoints(forPIDs: validPIDs)
        if !nettopEndpoints.isEmpty {
            return nettopEndpoints
        }

        // Fallback to `lsof` for processes whose sockets aren't listed by `nettop`.
        return captureLsofRemoteEndpoints(forPIDs: Array(validPIDs))
    }

    private func captureNettopSocketEndpoints(forPIDs pidSet: Set<Int32>) -> [NetworkEndpoint] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-L", "1", "-n", "-J", "bytes_in,bytes_out", "-x"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return Self.parseNettopSocketEndpoints(text, matchingPIDs: pidSet)
    }

    /// Parses full per-socket `nettop -L 1 -n -J bytes_in,bytes_out -x` output for the target PIDs.
    /// Process header lines look like `Claude Helper.9617,688902,462876,` and child socket lines look like:
    /// - IPv4: `tcp4 10.0.0.2:55987<->160.79.104.10:443,11418,62571,`
    /// - IPv6: `udp6 fe80::1.55555<->2606:4700:4700::1111.443,2048,1024,`
    public static func parseNettopSocketEndpoints(_ output: String, matchingPIDs pidSet: Set<Int32>) -> [NetworkEndpoint] {
        struct Key: Hashable {
            let transport: String
            let host: String
            let port: String
        }
        struct Agg {
            var count: Int = 0
            var bytesIn: UInt64 = 0
            var bytesOut: UInt64 = 0
        }

        var aggregated: [Key: Agg] = [:]
        var currentPIDMatches = false

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix(",") else { continue }

            // Socket child lines begin with tcp4/tcp6/udp4/udp6 (or quic)
            let isIPv4Socket = line.hasPrefix("tcp4 ") || line.hasPrefix("udp4 ")
            let isIPv6Socket = line.hasPrefix("tcp6 ") || line.hasPrefix("udp6 ")
            if isIPv4Socket || isIPv6Socket {
                guard currentPIDMatches else { continue }
                let cols = line.split(separator: ",", omittingEmptySubsequences: false)
                guard cols.count >= 3 else { continue }

                let sockCol = String(cols[0])
                guard let arrowRange = sockCol.range(of: "<->") else { continue }

                let transport = sockCol.hasPrefix("udp") ? "UDP" : "TCP"
                let remoteRaw = String(sockCol[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                guard !remoteRaw.isEmpty, !remoteRaw.hasPrefix("*") else { continue }

                let (host, port) = isIPv6Socket
                    ? splitNettopIPv6HostPort(remoteRaw)
                    : splitHostPort(remoteRaw)
                guard !host.isEmpty, !port.isEmpty,
                      host != "127.0.0.1", host != "::1", host != "0.0.0.0", host != "*" else {
                    continue
                }

                let bytesIn = UInt64(cols[1].trimmingCharacters(in: .whitespaces)) ?? 0
                let bytesOut = UInt64(cols[2].trimmingCharacters(in: .whitespaces)) ?? 0

                let key = Key(transport: transport, host: host, port: port)
                var agg = aggregated[key] ?? Agg()
                agg.count += 1
                agg.bytesIn &+= bytesIn
                agg.bytesOut &+= bytesOut
                aggregated[key] = agg
            } else {
                // Process header line: `<name>.<pid>,<bytes_in>,<bytes_out>,`
                let firstCol = line.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                if let lastDot = firstCol.lastIndex(of: "."),
                   let pid = Int32(firstCol[firstCol.index(after: lastDot)...]) {
                    currentPIDMatches = pidSet.contains(pid)
                } else {
                    currentPIDMatches = false
                }
            }
        }

        return aggregated
            .map { key, agg in
                NetworkEndpoint(
                    transport: key.transport,
                    remoteHost: key.host,
                    remotePort: key.port,
                    state: "ACTIVE",
                    connectionCount: agg.count,
                    bytesIn: agg.bytesIn,
                    bytesOut: agg.bytesOut
                )
            }
            .sorted { lhs, rhs in
                if lhs.totalBytes != rhs.totalBytes {
                    return lhs.totalBytes > rhs.totalBytes
                }
                if lhs.connectionCount != rhs.connectionCount {
                    return lhs.connectionCount > rhs.connectionCount
                }
                return lhs.displayAddress < rhs.displayAddress
            }
    }

    private static func splitNettopIPv6HostPort(_ raw: String) -> (String, String) {
        // nettop formats IPv6 addresses as `2606:4700:4700::1111.443` (dot before port).
        if raw.hasPrefix("[") {
            return splitHostPort(raw)
        }
        guard let lastDot = raw.lastIndex(of: ".") else { return (raw, "") }
        let host = String(raw[..<lastDot])
        let port = String(raw[raw.index(after: lastDot)...])
        return (host, port)
    }

    private func captureLsofRemoteEndpoints(forPIDs pids: [Int32]) -> [NetworkEndpoint] {
        let validPIDs = Array(Set(pids.filter { $0 > 1 })).prefix(25)
        guard !validPIDs.isEmpty else { return [] }

        let pidList = validPIDs.map(String.init).joined(separator: ",")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-n", "-P", "-i", "-a", "-p", pidList]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return Self.parseLsofEndpoints(text)
    }

    /// Parses `lsof -n -P -i` output into deduplicated remote endpoints (e.g. `192.168.1.10:52310->142.250.74.206:443 (ESTABLISHED)`).
    public static func parseLsofEndpoints(_ output: String) -> [NetworkEndpoint] {
        struct Key: Hashable {
            let transport: String
            let host: String
            let port: String
        }

        var counts: [Key: (state: String, count: Int)] = [:]
        let lines = output.split(whereSeparator: \.isNewline)

        for rawLine in lines.dropFirst() {
            let line = String(rawLine)
            guard let arrowRange = line.range(of: "->") else { continue }

            let transport: String
            if line.contains(" TCP ") {
                transport = "TCP"
            } else if line.contains(" UDP ") {
                transport = "UDP"
            } else {
                continue
            }

            let afterArrow = String(line[arrowRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let parts = afterArrow.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let rawDest = parts.first.map(String.init) else { continue }

            var state = ""
            if parts.count > 1 {
                state = parts[1]
                    .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            }

            let (host, port) = splitHostPort(rawDest)
            guard !host.isEmpty, !port.isEmpty, host != "127.0.0.1", host != "::1" else { continue }

            let key = Key(transport: transport, host: host, port: port)
            if var existing = counts[key] {
                existing.count += 1
                if existing.state.isEmpty && !state.isEmpty { existing.state = state }
                counts[key] = existing
            } else {
                counts[key] = (state: state, count: 1)
            }
        }

        return counts
            .map { key, value in
                NetworkEndpoint(
                    transport: key.transport,
                    remoteHost: key.host,
                    remotePort: key.port,
                    state: value.state,
                    connectionCount: value.count
                )
            }
            .sorted { lhs, rhs in
                if lhs.connectionCount != rhs.connectionCount {
                    return lhs.connectionCount > rhs.connectionCount
                }
                return lhs.displayAddress < rhs.displayAddress
            }
    }

    private static func splitHostPort(_ raw: String) -> (String, String) {
        // IPv6 bracketed form: [2606:4700::1]:443
        if raw.hasPrefix("["), let close = raw.firstIndex(of: "]") {
            let host = String(raw[raw.index(after: raw.startIndex)..<close])
            let after = raw[raw.index(after: close)...]
            if after.hasPrefix(":") {
                return (host, String(after.dropFirst()))
            }
            return (host, "")
        }
        guard let lastColon = raw.lastIndex(of: ":") else { return (raw, "") }
        let host = String(raw[..<lastColon])
        let port = String(raw[raw.index(after: lastColon)...])
        return (host, port)
    }
}
