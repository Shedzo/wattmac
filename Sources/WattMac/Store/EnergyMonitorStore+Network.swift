import AppKit
import Foundation
import WattMacCore

extension EnergyMonitorStore {
    // MARK: - Network Flow Actions & On-Demand Remote Connection Inspector

    func toggleInspectNetworkItem(_ item: AppNetworkFlowItem) {
        if expandedNetworkItemID == item.id {
            expandedNetworkItemID = nil
            return
        }

        expandedNetworkItemID = item.id
        isLoadingEndpoints = true
        let scanner = networkScanner
        let intel = endpointIntelligence
        let tabInspector = browserTabInspector
        let pids = item.allPIDs
        let itemID = item.id
        let appName = item.displayName
        let bundleID = item.bundleIdentifier
        let kind = item.kind
        let isBrowser = BrowserTabInspector.isBrowser(appName: appName, bundleIdentifier: bundleID)

        Task { [weak self] in
            let (endpoints, tabSnap) = await Task.detached(priority: .userInitiated) { () -> ([NetworkEndpoint], BrowserTabSnapshot?) in
                let raw = scanner.captureRemoteEndpoints(forPIDs: pids)
                let enriched = intel.enrich(endpoints: raw, appName: appName, bundleIdentifier: bundleID, kind: kind)
                let tabs: BrowserTabSnapshot?
                if isBrowser {
                    tabs = tabInspector.inspect(
                        browserName: appName,
                        bundleIdentifier: bundleID,
                        endpoints: enriched,
                        promptIfNeeded: false
                    )
                } else {
                    tabs = nil
                }
                return (enriched, tabs)
            }.value
            guard let self, self.expandedNetworkItemID == itemID else { return }
            self.inspectedEndpointsByID[itemID] = endpoints
            if let tabSnap {
                self.browserTabsByID[itemID] = tabSnap
            }
            self.isLoadingEndpoints = false
        }
    }

    /// Explicitly prompts macOS Automation permission for this browser (user-initiated click)
    /// and immediately reloads open tabs (YouTube, Twitch, etc.) correlated with live traffic.
    func authorizeAndInspectBrowserTabs(for item: AppNetworkFlowItem) {
        Haptics.tick()
        isLoadingEndpoints = true
        let scanner = networkScanner
        let intel = endpointIntelligence
        let tabInspector = browserTabInspector
        let pids = item.allPIDs
        let itemID = item.id
        let appName = item.displayName
        let bundleID = item.bundleIdentifier
        let kind = item.kind

        Task { [weak self] in
            let (endpoints, tabSnap) = await Task.detached(priority: .userInitiated) { () -> ([NetworkEndpoint], BrowserTabSnapshot) in
                let raw = scanner.captureRemoteEndpoints(forPIDs: pids)
                let enriched = intel.enrich(endpoints: raw, appName: appName, bundleIdentifier: bundleID, kind: kind)
                let tabs = tabInspector.inspect(
                    browserName: appName,
                    bundleIdentifier: bundleID,
                    endpoints: enriched,
                    promptIfNeeded: true
                )
                return (enriched, tabs)
            }.value
            guard let self else { return }
            self.inspectedEndpointsByID[itemID] = endpoints
            self.browserTabsByID[itemID] = tabSnap
            self.isLoadingEndpoints = false
            if tabSnap.permissionState == .granted {
                let count = tabSnap.tabs.count
                self.showAdviceFeedback("\(appName) : \(count) onglet\(count > 1 ? "s" : "") identifié\(count > 1 ? "s" : "")")
            } else if tabSnap.permissionState == .denied {
                self.showAdviceFeedback("Autorisation refusée — activable dans Réglages > Automatisation")
            }
        }
    }

    func openAutomationPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Silently refreshes already-authorized browsers while viewing the `Flux` tab (at most every 8s, zero popups)
    /// so inline site pills (e.g. `▶ YouTube`, `▶ Twitch`) stay live without clicking each browser row.
    func passiveRefreshAuthorizedBrowserTabs(for items: [AppNetworkFlowItem]) {
        guard isPopoverVisible, selectedTab == .network else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPassiveBrowserTabScanDate) >= 8.0 else { return }

        let browserItems = items.filter { BrowserTabInspector.supportsTabInspection(bundleIdentifier: $0.bundleIdentifier) }
        guard !browserItems.isEmpty else { return }
        lastPassiveBrowserTabScanDate = now

        let tabInspector = browserTabInspector
        let existingEndpoints = inspectedEndpointsByID
        let scanner = networkScanner
        let intel = endpointIntelligence

        Task { [weak self] in
            let updates = await Task.detached(priority: .utility) { () -> [String: (BrowserTabSnapshot, [NetworkEndpoint]?)] in
                var results: [String: (BrowserTabSnapshot, [NetworkEndpoint]?)] = [:]
                for item in browserItems {
                    guard let bundleID = item.bundleIdentifier else { continue }
                    guard tabInspector.checkPermission(forBundleID: bundleID, promptIfNeeded: false) == .granted else {
                        continue
                    }
                    // If this browser is actively moving data, grab a quick socket sample to correlate the streaming tab.
                    var endpoints = existingEndpoints[item.id] ?? []
                    var freshEndpoints: [NetworkEndpoint]? = nil
                    if item.bytesInPerSec >= 20 * 1024 || item.bytesOutPerSec >= 20 * 1024 {
                        let raw = scanner.captureRemoteEndpoints(forPIDs: item.allPIDs)
                        endpoints = intel.enrich(endpoints: raw, appName: item.displayName, bundleIdentifier: bundleID, kind: item.kind)
                        freshEndpoints = endpoints
                    }
                    let snap = tabInspector.inspect(
                        browserName: item.displayName,
                        bundleIdentifier: bundleID,
                        endpoints: endpoints,
                        promptIfNeeded: false
                    )
                    results[item.id] = (snap, freshEndpoints)
                }
                return results
            }.value
            guard let self, self.isPopoverVisible else { return }
            for (id, payload) in updates {
                self.browserTabsByID[id] = payload.0
                if let eps = payload.1 {
                    self.inspectedEndpointsByID[id] = eps
                }
            }
        }
    }

    func toggleTrustNetworkItem(_ item: AppNetworkFlowItem) {
        Haptics.tick()
        trustedNetworkIDs = networkTrustStore.toggle(item.id)
        let trusted = trustedNetworkIDs.contains(item.id)
        showAdviceFeedback(trusted ? "\(item.displayName) approuvé pour les envois" : "\(item.displayName) retiré des apps approuvées")
        refreshNow()
    }

    func trustNetworkItemByID(_ itemID: String) {
        trustedNetworkIDs = networkTrustStore.toggle(itemID)
        refreshNow()
    }

    func toggleFreezeNetworkItem(_ item: AppNetworkFlowItem) {
        let energyProxy = AppEnergyItem(
            id: item.id, displayName: item.displayName, bundleIdentifier: item.bundleIdentifier,
            bundlePath: item.bundlePath, primaryPID: item.primaryPID, allPIDs: item.allPIDs,
            kind: item.kind, cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0, memoryBytes: 0,
            energyScore: 0, energyShare: 0, percentOfTotalDraw: 0, estimatedWatts: 0,
            impactLevel: .low, preventsSleep: false, isFrontmost: item.isFrontmost, isProtected: item.isProtected
        )
        toggleFreeze(energyProxy)
    }

    func quitNetworkItem(_ item: AppNetworkFlowItem, mode: TerminationMode) {
        let energyProxy = AppEnergyItem(
            id: item.id, displayName: item.displayName, bundleIdentifier: item.bundleIdentifier,
            bundlePath: item.bundlePath, primaryPID: item.primaryPID, allPIDs: item.allPIDs,
            kind: item.kind, cpuPercent: 0, wakeupsPerSec: 0, diskBytesPerSec: 0, memoryBytes: 0,
            energyScore: 0, energyShare: 0, percentOfTotalDraw: 0, estimatedWatts: 0,
            impactLevel: .low, preventsSleep: false, isFrontmost: item.isFrontmost, isProtected: item.isProtected
        )
        quitSingle(energyProxy, mode: mode)
    }

    func freezeAllAlertingNetworkItems() {
        let targets = networkSnapshot.items.filter { $0.anomalyLevel == .alert && !$0.isProtected && !frozenIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        Haptics.success()
        for item in targets {
            toggleFreezeNetworkItem(item)
        }
    }

    func resetNetworkSession() {
        Haptics.tick()
        outboundDetector.resetSession()
        networkSnapshot = .empty
        expandedNetworkItemID = nil
        inspectedEndpointsByID.removeAll()
        browserTabsByID.removeAll()
        refreshNow()
    }

    func copyEndpointAddress(_ endpoint: NetworkEndpoint) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(endpoint.displayAddress, forType: .string)
        Haptics.tick()
        showAdviceFeedback("Copié : \(endpoint.displayAddress)")
    }

    func icon(forNetworkItem item: AppNetworkFlowItem) -> NSImage? {
        cachedIcon(id: item.id, kind: item.kind, bundleIdentifier: item.bundleIdentifier, primaryPID: item.primaryPID, bundlePath: item.bundlePath)
    }
}
