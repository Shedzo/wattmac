import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt

/// Scans user processes via libproc, running GUI apps via NSWorkspace,
/// and prevent-sleep assertions via IOKit Power Management (zero sudo required).
public struct ProcessScanner: Sendable {
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64
    private let currentUID: UInt32

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.timebaseNumer = UInt64(info.numer == 0 ? 1 : info.numer)
        self.timebaseDenom = UInt64(info.denom == 0 ? 1 : info.denom)
        self.currentUID = getuid()
    }

    /// Captures running GUI applications from NSWorkspace.
    @MainActor
    public func captureRunningApps() -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            let pid = app.processIdentifier
            guard pid > 0 else { return nil }
            let name = app.localizedName ?? app.bundleIdentifier ?? "App (\(pid))"
            return RunningAppInfo(
                pid: pid,
                name: name,
                bundleIdentifier: app.bundleIdentifier,
                bundlePath: app.bundleURL?.path,
                isActive: app.isActive,
                isHidden: app.isHidden,
                isRegularApp: app.activationPolicy == .regular
            )
        }
    }

    /// Samples all processes belonging to the current user via libproc.
    public func captureUserProcessSamples() -> [RawProcessSample] {
        let now = Date()
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }

        let capacity = Int(estimatedCount) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferSize = Int32(capacity * MemoryLayout<pid_t>.stride)
        let actualBytes = proc_listallpids(&pids, bufferSize)
        guard actualBytes > 0 else { return [] }

        let count = Int(actualBytes) / MemoryLayout<pid_t>.stride
        var samples: [RawProcessSample] = []
        samples.reserveCapacity(min(count, 256))

        for index in 0..<count {
            let pid = pids[index]
            guard pid > 1 else { continue }

            var bsdInfo = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
            let bsdResult = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, bsdSize)
            guard bsdResult == bsdSize else { continue }

            // Only scan processes owned by the current user for safety & speed.
            guard bsdInfo.pbi_uid == currentUID else { continue }

            var rusage = rusage_info_v4()
            let rusageResult: Int32 = withUnsafeMutablePointer(to: &rusage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { reboundPtr in
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, reboundPtr)
                }
            }
            guard rusageResult == 0 else { continue }

            let name = extractProcessName(from: bsdInfo)
            let path = extractProcessPath(pid: pid)

            let rawTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let cpuTimeNs = machTicksToNanoseconds(rawTicks)
            let wakeups = rusage.ri_pkg_idle_wkups &+ rusage.ri_interrupt_wkups
            let diskIO = rusage.ri_diskio_bytesread &+ rusage.ri_diskio_byteswritten
            let memoryBytes = rusage.ri_phys_footprint

            samples.append(
                RawProcessSample(
                    pid: pid,
                    ppid: Int32(bsdInfo.pbi_ppid),
                    uid: bsdInfo.pbi_uid,
                    name: name,
                    executablePath: path,
                    cpuTimeNs: cpuTimeNs,
                    idleWakeups: wakeups,
                    diskIOBytes: diskIO,
                    memoryBytes: memoryBytes,
                    timestamp: now
                )
            )
        }

        return samples
    }

    /// Returns PIDs currently holding macOS prevent-sleep assertions.
    public func captureSleepAssertionPIDs() -> Set<Int32> {
        var assertionsRef: Unmanaged<CFDictionary>?
        let result = IOPMCopyAssertionsByProcess(&assertionsRef)
        guard result == kIOReturnSuccess,
              let dict = assertionsRef?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return []
        }

        let sleepTypes: Set<String> = [
            "PreventUserIdleSystemSleep",
            "PreventUserIdleDisplaySleep",
            "NoIdleSleepAssertion",
            "NoDisplaySleepAssertion",
            "PreventSystemSleep"
        ]

        var pids: Set<Int32> = []
        for (pidNum, assertions) in dict {
            for assertion in assertions {
                if let type = assertion["AssertType"] as? String, sleepTypes.contains(type) {
                    pids.insert(pidNum.int32Value)
                    break
                }
            }
        }
        return pids
    }

    // MARK: - Helpers

    private func machTicksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let (high, low) = ticks.multipliedFullWidth(by: timebaseNumer)
        if high == 0 {
            return low / timebaseDenom
        }
        return (ticks / timebaseDenom) &* timebaseNumer
    }

    private func extractProcessName(from bsdInfo: proc_bsdinfo) -> String {
        let pbiName = withUnsafeBytes(of: bsdInfo.pbi_name) { raw -> String in
            let ptr = raw.bindMemory(to: CChar.self)
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        if !pbiName.isEmpty {
            return pbiName
        }
        return withUnsafeBytes(of: bsdInfo.pbi_comm) { raw -> String in
            let ptr = raw.bindMemory(to: CChar.self)
            guard let base = ptr.baseAddress else { return "unknown" }
            return String(cString: base)
        }
    }

    private func extractProcessPath(pid: pid_t) -> String? {
        // MAXPATHLEN * 4 = PROC_PIDPATHINFO_MAXSIZE (4096)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }
}
