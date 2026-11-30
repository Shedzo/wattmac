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

    // MARK: - On-Demand Remote Connection Inspector (`lsof -n -P -i -a -p`, zero sudo)

    public func captureRemoteEndpoints(forPIDs pids: [Int32]) -> [NetworkEndpoint] {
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
