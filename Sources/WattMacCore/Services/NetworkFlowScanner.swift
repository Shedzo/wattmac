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
}
