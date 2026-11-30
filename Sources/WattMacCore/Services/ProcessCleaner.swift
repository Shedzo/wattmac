import AppKit
import Darwin
import Foundation

/// Terminates, freezes (`SIGSTOP`), or resumes (`SIGCONT`) selected applications and background processes safely.
@MainActor
public final class ProcessCleaner {
    private let safetyGuard: SafetyGuard
    /// Tracks exact PIDs frozen by WattMac per item ID so we can cleanly resume every helper process.
    private var frozenPIDsByItemID: [String: [Int32]] = [:]

    public init(safetyGuard: SafetyGuard = SafetyGuard()) {
        self.safetyGuard = safetyGuard
    }

    public var frozenItemIDs: Set<String> {
        Set(frozenPIDsByItemID.keys)
    }

    public func isFrozen(_ itemID: String) -> Bool {
        frozenPIDsByItemID[itemID] != nil
    }

    // MARK: - Freeze / Resume (SIGSTOP / SIGCONT)

    /// Suspends all non-protected PIDs of an item (0% CPU, 0 wakeups/s) without closing windows or losing state.
    public func freeze(item: AppEnergyItem) -> Result<Void, CleanFailure> {
        guard !item.isProtected else {
            return .failure(CleanFailure(itemName: item.displayName, reason: "Processus système protégé"))
        }

        if item.kind == .application || item.bundleIdentifier != nil {
            guard !safetyGuard.isProtectedApp(
                pid: item.primaryPID,
                bundleIdentifier: item.bundleIdentifier,
                name: item.displayName
            ) else {
                return .failure(CleanFailure(itemName: item.displayName, reason: "Application protégée"))
            }
        }

        let safePIDs = item.allPIDs.filter { pid in
            pid > 1 && pid != safetyGuard.currentPID
                && !safetyGuard.isProtectedBackgroundProcess(pid: pid, name: item.displayName, executablePath: item.bundlePath)
        }
        guard !safePIDs.isEmpty else {
            return .failure(CleanFailure(itemName: item.displayName, reason: "Aucun processus gelable"))
        }

        var stoppedPIDs: [Int32] = []
        for pid in safePIDs {
            if Darwin.kill(pid, SIGSTOP) == 0 {
                stoppedPIDs.append(pid)
            }
        }

        guard !stoppedPIDs.isEmpty else {
            return .failure(CleanFailure(itemName: item.displayName, reason: "Permissions insuffisantes"))
        }

        frozenPIDsByItemID[item.id] = stoppedPIDs
        return .success(())
    }

    /// Resumes a previously frozen item (`SIGCONT`).
    @discardableResult
    public func resume(itemID: String, fallbackPIDs: [Int32] = []) -> Bool {
        let pids = frozenPIDsByItemID.removeValue(forKey: itemID) ?? fallbackPIDs
        guard !pids.isEmpty else { return false }
        var anyResumed = false
        for pid in pids where pid > 1 && pid != safetyGuard.currentPID {
            if Darwin.kill(pid, SIGCONT) == 0 {
                anyResumed = true
            }
        }
        return anyResumed
    }

    /// Safety net called on app termination so no user app is ever left frozen.
    public func resumeAllFrozen() {
        let all = frozenPIDsByItemID
        frozenPIDsByItemID.removeAll()
        for (_, pids) in all {
            for pid in pids where pid > 1 && pid != safetyGuard.currentPID {
                _ = Darwin.kill(pid, SIGCONT)
            }
        }
    }

    // MARK: - Termination

    /// Attempts to close a single grouped item (gracefully by default, or force-quit).
    public func terminate(item: AppEnergyItem, mode: TerminationMode = .graceful) -> Result<Void, CleanFailure> {
        guard !item.isProtected else {
            return .failure(CleanFailure(itemName: item.displayName, reason: "Processus système protégé"))
        }

        // If the item was frozen, wake it first so graceful termination can run cleanly.
        if isFrozen(item.id) {
            _ = resume(itemID: item.id, fallbackPIDs: item.allPIDs)
        }

        if item.kind == .application || item.bundleIdentifier != nil {
            guard !safetyGuard.isProtectedApp(
                pid: item.primaryPID,
                bundleIdentifier: item.bundleIdentifier,
                name: item.displayName
            ) else {
                return .failure(CleanFailure(itemName: item.displayName, reason: "Application protégée"))
            }

            if let runningApp = findRunningApplication(for: item) {
                let ok: Bool
                switch mode {
                case .graceful:
                    ok = runningApp.terminate()
                case .force:
                    ok = runningApp.forceTerminate()
                }

                if ok {
                    if mode == .force {
                        killRemainingPIDs(item.allPIDs, signal: SIGKILL, excluding: item.primaryPID)
                    }
                    return .success(())
                }

                let sig: Int32 = (mode == .graceful) ? SIGTERM : SIGKILL
                let signalOK = killPIDs(item.allPIDs, signal: sig)
                return signalOK
                    ? .success(())
                    : .failure(CleanFailure(itemName: item.displayName, reason: "Impossible de fermer l’application"))
            } else {
                let sig: Int32 = (mode == .graceful) ? SIGTERM : SIGKILL
                let signalOK = killPIDs(item.allPIDs, signal: sig)
                return signalOK
                    ? .success(())
                    : .failure(CleanFailure(itemName: item.displayName, reason: "Application introuvable"))
            }
        }

        let safePIDs = item.allPIDs.filter { pid in
            !safetyGuard.isProtectedBackgroundProcess(
                pid: pid,
                name: item.displayName,
                executablePath: item.bundlePath
            )
        }
        guard !safePIDs.isEmpty else {
            return .failure(CleanFailure(itemName: item.displayName, reason: "Processus protégé"))
        }
        let sig: Int32 = (mode == .graceful) ? SIGTERM : SIGKILL
        let ok = killPIDs(safePIDs, signal: sig)
        return ok
            ? .success(())
            : .failure(CleanFailure(itemName: item.displayName, reason: "Permissions insuffisantes"))
    }

    /// Cleans a batch of items, skipping any pinned (whitelisted) or protected items.
    public func clean(
        items: [AppEnergyItem],
        pinnedIDs: Set<String>,
        mode: TerminationMode = .graceful,
        currentWatts: Double
    ) -> CleanResult {
        var closed: [String] = []
        var skipped: [String] = []
        var failures: [CleanFailure] = []
        var estimatedSaved: Double = 0

        for item in items {
            if item.isProtected || pinnedIDs.contains(item.id) {
                skipped.append(item.displayName)
                continue
            }

            switch terminate(item: item, mode: mode) {
            case .success:
                closed.append(item.displayName)
                estimatedSaved += item.estimatedWatts
            case .failure(let err):
                failures.append(err)
            }
        }

        return CleanResult(
            closedNames: closed,
            skippedNames: skipped,
            failures: failures,
            wattsBefore: currentWatts,
            estimatedWattsSaved: estimatedSaved
        )
    }

    // MARK: - Private

    private func findRunningApplication(for item: AppEnergyItem) -> NSRunningApplication? {
        if let app = NSRunningApplication(processIdentifier: item.primaryPID), !app.isTerminated {
            return app
        }
        if let bundleID = item.bundleIdentifier {
            return NSWorkspace.shared.runningApplications.first {
                $0.bundleIdentifier == bundleID && !$0.isTerminated
            }
        }
        return nil
    }

    private func killRemainingPIDs(_ pids: [Int32], signal: Int32, excluding primary: Int32) {
        let rest = pids.filter { $0 != primary }
        _ = killPIDs(rest, signal: signal)
    }

    private func killPIDs(_ pids: [Int32], signal: Int32) -> Bool {
        var anySucceeded = false
        for pid in pids where pid > 1 && pid != safetyGuard.currentPID {
            if Darwin.kill(pid, signal) == 0 {
                anySucceeded = true
            }
        }
        return anySucceeded
    }
}
